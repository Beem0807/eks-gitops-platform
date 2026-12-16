#!/usr/bin/env bash
set -uo pipefail

# The AWS CLI pipes output through a pager when stdout is a terminal, so any
# `aws` call whose output is neither captured nor redirected opens `less` and
# blocks until someone quits it. In a script that reads as a hang: the run
# stops partway through, and Ctrl+C both quits the pager AND lets the script
# continue - which makes it look intermittent rather than deterministic.
#
# Empty disables it. Set here rather than on individual calls so a future
# `aws` line cannot reintroduce the hang by forgetting --no-cli-pager.
export AWS_PAGER=""


ROOT_DIR="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
TF_DIR="${ROOT_DIR}/terraform"

ARGOCD_NS="argocd"

echo "Running cleanup preflight checks..."

REQUIRED_COMMANDS=(
  terraform
  aws
  kubectl
  helm
  git
  seq
  # Required, not optional. The Route53 sweep has to echo each record back to
  # the delete call exactly as Route53 returned it - TTL and values for a plain
  # record, the whole AliasTarget for an alias - and rebuilding that from
  # `--query ... --output text` means re-quoting TXT values that already contain
  # quotes and commas. That is how a teardown script deletes the wrong record.
  jq
)

for cmd in "${REQUIRED_COMMANDS[@]}"; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required command not found: $cmd"
    exit 1
  fi
done

if [[ ! -d "$TF_DIR" ]]; then
  echo "ERROR: Terraform directory not found: $TF_DIR"
  exit 1
fi

echo "Preflight checks passed."

cd "$TF_DIR"

echo "Reading Terraform outputs..."

CLUSTER_NAME="$(terraform output -raw cluster_name 2>/dev/null || true)"
AWS_REGION="$(terraform output -raw region 2>/dev/null || true)"
VPC_ID="$(terraform output -raw vpc_id 2>/dev/null || true)"
DOMAIN_NAME="$(terraform output -raw domain_name 2>/dev/null || true)"

# EBS volume IDs behind this cluster's PersistentVolumes, recorded while the
# API server is still reachable (cleanup_kubernetes_resources) and deleted after
# terraform destroy (cleanup_ebs_volumes_and_snapshots).
#
# The tag sweep alone misses them. The EBS CSI driver writes
# kubernetes.io/cluster/<name>=owned only when controller.k8sTagClusterId is
# set; volumes created before it was set carry only ebs.csi.aws.com/cluster=true,
# which names no cluster and so cannot be swept by tag. And the gp3
# StorageClass is reclaimPolicy: Retain, so deleting a PV never deletes its
# volume. The PV's volumeHandle is the one record that ties a volume to this
# cluster.
PV_EBS_VOLUME_IDS=""

_record_pv_ebs_volume_ids() {
  PV_EBS_VOLUME_IDS="$(kubectl get pv \
    -o jsonpath='{range .items[?(@.spec.csi.driver=="ebs.csi.aws.com")]}{.spec.csi.volumeHandle}{"\n"}{end}' \
    2>/dev/null | grep '^vol-' | sort -u | tr '\n' ' ' || true)"
  if [[ -n "$PV_EBS_VOLUME_IDS" ]]; then
    echo "EBS volumes behind PersistentVolumes (deleted after terraform destroy): $PV_EBS_VOLUME_IDS"
  else
    echo "No EBS-backed PersistentVolumes found."
  fi
}

# Shared helper: terminate all EC2 instances tagged by Karpenter for this cluster.
# Called both as a fallback inside cleanup_kubernetes_resources and from
# cleanup_karpenter_ec2_instances for the direct AWS-level pass.
_force_terminate_karpenter_instances() {
  local instance_ids=""

  for filter_tag in "karpenter.sh/managed-by" "karpenter.k8s.aws/cluster"; do
    local ids
    ids="$(aws ec2 describe-instances \
      --region "$AWS_REGION" \
      --filters \
        "Name=tag:${filter_tag},Values=${CLUSTER_NAME}" \
        "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query "Reservations[].Instances[].InstanceId" \
      --output text 2>/dev/null || true)"
    instance_ids="$(printf '%s\n%s' "$instance_ids" "$ids")"
  done

  # Also catch instances tagged with the nodepool label (belt-and-suspenders)
  local nodepool_ids
  nodepool_ids="$(aws ec2 describe-instances \
    --region "$AWS_REGION" \
    --filters \
      "Name=tag-key,Values=karpenter.sh/nodepool" \
      "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query "Reservations[].Instances[].InstanceId" \
    --output text 2>/dev/null || true)"
  instance_ids="$(printf '%s\n%s' "$instance_ids" "$nodepool_ids")"

  # Deduplicate and strip blanks
  local unique_ids
  unique_ids="$(echo "$instance_ids" | tr ' ' '\n' | sort -u | grep -v '^$' | xargs)"

  if [[ -z "$unique_ids" ]]; then
    echo "No Karpenter EC2 instances found to terminate."
    return 0
  fi

  echo "Terminating Karpenter EC2 instances: $unique_ids"
  # shellcheck disable=SC2086
  aws ec2 terminate-instances \
    --region "$AWS_REGION" \
    --instance-ids $unique_ids || true

  echo "Waiting for Karpenter EC2 instances to reach terminated state..."
  for i in $(seq 1 24); do
    local remaining
    # shellcheck disable=SC2086
    remaining="$(aws ec2 describe-instances \
      --region "$AWS_REGION" \
      --instance-ids $unique_ids \
      --filters "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down" \
      --query "Reservations[].Instances[].InstanceId" \
      --output text 2>/dev/null | wc -w | tr -d ' ')"

    if [[ "$remaining" == "0" ]]; then
      echo "All Karpenter EC2 instances terminated."
      return 0
    fi

    echo "  $remaining instance(s) still terminating... ($i/24)"
    sleep 15
  done

  echo "WARNING: Some Karpenter EC2 instances may not have terminated. Continuing..."
}

# AWS-level Karpenter EC2 cleanup pass (runs after Kubernetes cleanup in case
# any instances escaped controller-driven termination).
cleanup_karpenter_ec2_instances() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs cluster_name/region not available. Skipping Karpenter EC2 cleanup."
    return 0
  fi

  echo "Running direct AWS cleanup of any remaining Karpenter EC2 instances..."
  _force_terminate_karpenter_instances
}

cleanup_leftover_vpc() {
  if [[ -z "$AWS_REGION" ]]; then
    echo "AWS_REGION not available. Skipping VPC cleanup."
    return 0
  fi

  # Resolve VPC ID: prefer Terraform output, fall back to cluster tag.
  local vpc_id="$VPC_ID"
  if [[ -z "$vpc_id" && -n "$CLUSTER_NAME" ]]; then
    vpc_id="$(aws ec2 describe-vpcs \
      --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned,shared" \
      --query "Vpcs[0].VpcId" \
      --output text 2>/dev/null || true)"
    [[ "$vpc_id" == "None" ]] && vpc_id=""
  fi

  if [[ -z "$vpc_id" ]]; then
    echo "VPC ID not found. Skipping VPC cleanup."
    return 0
  fi

  echo "Cleaning up leftover VPC: $vpc_id"

  # 1. Terminate every non-terminated EC2 instance still in the VPC.
  #    This is the primary reason terraform destroy fails to delete the VPC.
  echo "  Terminating remaining EC2 instances in VPC $vpc_id..."
  local instance_ids
  instance_ids="$(aws ec2 describe-instances \
    --region "$AWS_REGION" \
    --filters \
      "Name=vpc-id,Values=${vpc_id}" \
      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query "Reservations[].Instances[].InstanceId" \
    --output text 2>/dev/null || true)"

  if [[ -n "$instance_ids" ]]; then
    echo "  Terminating: $instance_ids"
    # shellcheck disable=SC2086
    aws ec2 terminate-instances \
      --region "$AWS_REGION" \
      --instance-ids $instance_ids || true

    echo "  Waiting for instances to terminate..."
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated \
      --region "$AWS_REGION" \
      --instance-ids $instance_ids 2>/dev/null || true
  fi

  # 2. Delete NAT Gateways (must be deleted before subnets; they take time).
  echo "  Deleting NAT Gateways in VPC $vpc_id..."
  local nat_ids
  nat_ids="$(aws ec2 describe-nat-gateways \
    --region "$AWS_REGION" \
    --filter "Name=vpc-id,Values=${vpc_id}" \
    --query "NatGateways[?State!='deleted'].NatGatewayId" \
    --output text 2>/dev/null || true)"

  for nat_id in $nat_ids; do
    echo "  Deleting NAT Gateway: $nat_id"
    aws ec2 delete-nat-gateway \
      --region "$AWS_REGION" \
      --nat-gateway-id "$nat_id" || true
  done

  if [[ -n "$nat_ids" ]]; then
    echo "  Waiting for NAT Gateways to delete..."
    for i in $(seq 1 20); do
      local pending
      # shellcheck disable=SC2086
      pending="$(aws ec2 describe-nat-gateways \
        --region "$AWS_REGION" \
        --nat-gateway-ids $nat_ids \
        --query "NatGateways[?State!='deleted'].NatGatewayId" \
        --output text 2>/dev/null | wc -w | tr -d ' ')"
      [[ "$pending" == "0" ]] && break
      echo "  $pending NAT Gateway(s) still deleting... ($i/20)"
      sleep 15
    done
  fi

  # 3. Detach and delete the Internet Gateway.
  echo "  Detaching Internet Gateway from VPC $vpc_id..."
  local igw_id
  igw_id="$(aws ec2 describe-internet-gateways \
    --region "$AWS_REGION" \
    --filters "Name=attachment.vpc-id,Values=${vpc_id}" \
    --query "InternetGateways[0].InternetGatewayId" \
    --output text 2>/dev/null || true)"
  [[ "$igw_id" == "None" ]] && igw_id=""

  if [[ -n "$igw_id" ]]; then
    aws ec2 detach-internet-gateway \
      --region "$AWS_REGION" \
      --internet-gateway-id "$igw_id" \
      --vpc-id "$vpc_id" || true
    aws ec2 delete-internet-gateway \
      --region "$AWS_REGION" \
      --internet-gateway-id "$igw_id" || true
    echo "  Deleted Internet Gateway: $igw_id"
  fi

  # 4. Delete VPC Endpoints.
  echo "  Deleting VPC Endpoints in VPC $vpc_id..."
  local endpoint_ids
  endpoint_ids="$(aws ec2 describe-vpc-endpoints \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query "VpcEndpoints[?State!='deleted'].VpcEndpointId" \
    --output text 2>/dev/null || true)"

  if [[ -n "$endpoint_ids" ]]; then
    # shellcheck disable=SC2086
    aws ec2 delete-vpc-endpoints \
      --region "$AWS_REGION" \
      --vpc-endpoint-ids $endpoint_ids || true
    echo "  Deleted endpoints: $endpoint_ids"
  fi

  # 5. Release leftover Elastic Network Interfaces.
  echo "  Deleting leftover ENIs in VPC $vpc_id..."
  local eni_ids
  eni_ids="$(aws ec2 describe-network-interfaces \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query "NetworkInterfaces[].NetworkInterfaceId" \
    --output text 2>/dev/null || true)"

  for eni_id in $eni_ids; do
    local attachment_id
    attachment_id="$(aws ec2 describe-network-interfaces \
      --region "$AWS_REGION" \
      --network-interface-ids "$eni_id" \
      --query "NetworkInterfaces[0].Attachment.AttachmentId" \
      --output text 2>/dev/null || true)"
    [[ "$attachment_id" != "None" && -n "$attachment_id" ]] && \
      aws ec2 detach-network-interface \
        --region "$AWS_REGION" \
        --attachment-id "$attachment_id" \
        --force || true
    aws ec2 delete-network-interface \
      --region "$AWS_REGION" \
      --network-interface-id "$eni_id" || true
  done

  # 6. Delete all non-main route tables.
  echo "  Deleting route tables in VPC $vpc_id..."
  local rt_ids
  rt_ids="$(aws ec2 describe-route-tables \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query "RouteTables[?Associations[?Main!=\`true\`] || !Associations].RouteTableId" \
    --output text 2>/dev/null || true)"

  for rt_id in $rt_ids; do
    aws ec2 delete-route-table \
      --region "$AWS_REGION" \
      --route-table-id "$rt_id" 2>/dev/null || true
  done

  # 7. Delete all subnets.
  echo "  Deleting subnets in VPC $vpc_id..."
  local subnet_ids
  subnet_ids="$(aws ec2 describe-subnets \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query "Subnets[].SubnetId" \
    --output text 2>/dev/null || true)"

  for subnet_id in $subnet_ids; do
    aws ec2 delete-subnet \
      --region "$AWS_REGION" \
      --subnet-id "$subnet_id" || true
  done

  # 8. Delete non-default security groups.
  echo "  Deleting security groups in VPC $vpc_id..."
  local sg_ids
  sg_ids="$(aws ec2 describe-security-groups \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" \
    --query "SecurityGroups[?GroupName!='default'].GroupId" \
    --output text 2>/dev/null || true)"

  for sg_id in $sg_ids; do
    aws ec2 delete-security-group \
      --region "$AWS_REGION" \
      --group-id "$sg_id" 2>/dev/null || true
  done

  # 9. Delete the VPC itself.
  echo "  Deleting VPC: $vpc_id"
  if aws ec2 delete-vpc \
    --region "$AWS_REGION" \
    --vpc-id "$vpc_id" 2>/dev/null; then
    echo "  VPC $vpc_id deleted."
  else
    echo "  WARNING: Could not delete VPC $vpc_id. There may be remaining dependencies."
    echo "  Run: aws ec2 describe-vpc-attribute --vpc-id $vpc_id --region $AWS_REGION"
  fi
}

verify_cleanup() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Skipping verification (cluster_name/region not available)."
    return 0
  fi

  echo ""
  echo "=== Post-destroy verification ==="
  local issues=0

  echo "Checking for remaining Karpenter EC2 instances..."
  local karpenter_instances=""
  for filter_tag in "karpenter.sh/managed-by" "karpenter.k8s.aws/cluster"; do
    local ids
    ids="$(aws ec2 describe-instances \
      --region "$AWS_REGION" \
      --filters \
        "Name=tag:${filter_tag},Values=${CLUSTER_NAME}" \
        "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query "Reservations[].Instances[].InstanceId" \
      --output text 2>/dev/null || true)"
    karpenter_instances="$(printf '%s %s' "$karpenter_instances" "$ids")"
  done
  karpenter_instances="$(echo "$karpenter_instances" | tr ' ' '\n' | sort -u | grep -v '^$' | xargs)"
  if [[ -n "$karpenter_instances" ]]; then
    echo "  WARNING: Karpenter EC2 instances still present: $karpenter_instances"
    issues=$((issues + 1))
  else
    echo "  OK: No Karpenter EC2 instances."
  fi

  echo "Checking for remaining ALB/NLB load balancers..."
  local lb_arns
  lb_arns="$(aws elbv2 describe-load-balancers \
    --region "$AWS_REGION" \
    --query "LoadBalancers[?contains(LoadBalancerName, '${CLUSTER_NAME}')].LoadBalancerArn" \
    --output text 2>/dev/null || true)"
  if [[ -n "$lb_arns" ]]; then
    echo "  WARNING: Load balancer(s) still present: $lb_arns"
    issues=$((issues + 1))
  else
    echo "  OK: No cluster load balancers found."
  fi

  echo "Checking for remaining EBS volumes..."
  local ebs_ids
  ebs_ids="$(aws ec2 describe-volumes \
    --region "$AWS_REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    --query "Volumes[].VolumeId" \
    --output text 2>/dev/null || true)"
  local pv_id pv_state
  for pv_id in $PV_EBS_VOLUME_IDS; do
    pv_state="$(aws ec2 describe-volumes \
      --region "$AWS_REGION" \
      --volume-ids "$pv_id" \
      --query "Volumes[0].State" \
      --output text 2>/dev/null || true)"
    if [[ -n "$pv_state" && "$pv_state" != "None" && "$pv_state" != "deleted" ]]; then
      ebs_ids="${ebs_ids:+$ebs_ids }$pv_id"
    fi
  done
  ebs_ids="$(printf '%s\n' $ebs_ids | sort -u | tr '\n' ' ')"
  ebs_ids="${ebs_ids% }"
  if [[ -n "$ebs_ids" ]]; then
    echo "  WARNING: EBS volumes still present: $ebs_ids"
    issues=$((issues + 1))
  else
    echo "  OK: No cluster EBS volumes found."
  fi

  echo "Checking for remaining cluster security groups..."
  local sg_ids
  sg_ids="$(aws ec2 describe-security-groups \
    --region "$AWS_REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    --query "SecurityGroups[].GroupId" \
    --output text 2>/dev/null || true)"
  if [[ -n "$sg_ids" ]]; then
    echo "  WARNING: Security group(s) still present: $sg_ids"
    issues=$((issues + 1))
  else
    echo "  OK: No cluster security groups found."
  fi

  echo "Checking for remaining VPC..."
  local check_vpc="${VPC_ID}"
  if [[ -z "$check_vpc" && -n "$CLUSTER_NAME" ]]; then
    check_vpc="$(aws ec2 describe-vpcs \
      --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned,shared" \
      --query "Vpcs[0].VpcId" \
      --output text 2>/dev/null || true)"
    [[ "$check_vpc" == "None" ]] && check_vpc=""
  fi
  if [[ -n "$check_vpc" ]]; then
    echo "  WARNING: VPC $check_vpc still exists."
    issues=$((issues + 1))
  else
    echo "  OK: VPC deleted."
  fi

  echo "Checking for remaining Terraform-managed resources..."
  local tf_resources
  tf_resources="$(terraform show -json 2>/dev/null \
    | python3 -c "
import sys, json
try:
    state = json.load(sys.stdin)
    resources = state.get('values', {}).get('root_module', {}).get('resources', [])
    print(len(resources))
except Exception:
    print('unknown')
" 2>/dev/null || echo "unknown")"
  if [[ "$tf_resources" == "0" ]]; then
    echo "  OK: Terraform state is empty."
  elif [[ "$tf_resources" == "unknown" ]]; then
    echo "  INFO: Could not parse Terraform state. Verify manually with: terraform show"
  else
    echo "  WARNING: $tf_resources Terraform resource(s) still in state. Run 'terraform show' to review."
    issues=$((issues + 1))
  fi

  # Crossplane-managed leftovers. These are the dangerous orphans: nothing in
  # Terraform state refers to them, so the check above cannot see them, and an
  # S3 bucket name that is still taken breaks the next bootstrap outright.
  echo "Checking for orphaned Crossplane-managed resources..."
  local orphan_buckets orphan_queues orphan_repos crossplane_orphans=0

  orphan_buckets="$(aws resourcegroupstaggingapi get-resources \
    --region "$AWS_REGION" \
    --tag-filters "Key=ManagedBy,Values=crossplane" \
    --resource-type-filters "s3" \
    --query "ResourceTagMappingList[].ResourceARN" \
    --output text 2>/dev/null || true)"
  orphan_queues="$(aws resourcegroupstaggingapi get-resources \
    --region "$AWS_REGION" \
    --tag-filters "Key=ManagedBy,Values=crossplane" \
    --resource-type-filters "sqs" \
    --query "ResourceTagMappingList[].ResourceARN" \
    --output text 2>/dev/null || true)"
  orphan_repos="$(aws resourcegroupstaggingapi get-resources \
    --region "$AWS_REGION" \
    --tag-filters "Key=ManagedBy,Values=crossplane" \
    --resource-type-filters "ecr" \
    --query "ResourceTagMappingList[].ResourceARN" \
    --output text 2>/dev/null || true)"

  for arn in $orphan_buckets $orphan_queues $orphan_repos; do
    [[ -z "$arn" || "$arn" == "None" ]] && continue
    echo "  WARNING: orphaned Crossplane resource: $arn"
    crossplane_orphans=$((crossplane_orphans + 1))
  done

  if [[ "$crossplane_orphans" -eq 0 ]]; then
    echo "  OK: no resources tagged ManagedBy=crossplane remain."
  else
    echo "  $crossplane_orphans orphan(s). These still bill, and a leftover S3"
    echo "  bucket name will make the next bootstrap fail - bucket names are"
    echo "  globally unique. Delete them by hand."
    issues=$((issues + crossplane_orphans))
  fi

  # The GitHub App secrets are Terraform-managed with recovery_window 0, so
  # destroy removes them immediately rather than scheduling them. Confirmed
  # here because a secret left *scheduled* for deletion keeps its name
  # reserved, and the next bootstrap then fails to create it.
  echo "Checking GitHub App secrets were removed..."
  for secret_name in arc-github-app mlops-ingestion-github-app; do
    if aws secretsmanager describe-secret \
        --secret-id "$secret_name" \
        --region "$AWS_REGION" >/dev/null 2>&1; then
      echo "  WARNING: Secrets Manager entry $secret_name still exists."
      issues=$((issues + 1))
    else
      echo "  OK: $secret_name removed."
    fi
  done

  # The Route53 sweep runs before `terraform destroy` and its failure path only
  # prints a warning, so without this a zone left full of dead aliases would be
  # reported once, 200 lines up, and then overwritten by the destroy output.
  # Nothing recreates these after the cluster is gone, so anything still owned
  # by this cluster here was missed rather than re-added.
  if [[ -n "$DOMAIN_NAME" ]]; then
    echo "Checking ExternalDNS Route53 records were removed..."
    local vz_id vz_left
    vz_id="$(aws route53 list-hosted-zones-by-name \
      --dns-name "${DOMAIN_NAME}." \
      --query "HostedZones[?Name=='${DOMAIN_NAME}.' && Config.PrivateZone==\`false\`].Id | [0]" \
      --output text 2>/dev/null || true)"
    vz_id="${vz_id##*/}"
    if [[ -z "$vz_id" || "$vz_id" == "None" ]]; then
      echo "  OK: no public hosted zone for $DOMAIN_NAME."
    else
      vz_left="$(aws route53 list-resource-record-sets \
        --hosted-zone-id "$vz_id" --output json 2>/dev/null \
        | jq -r --arg owner "external-dns/owner=${CLUSTER_NAME}" '
            [ .ResourceRecordSets[]
              | select(.Type == "TXT")
              | select([.ResourceRecords[].Value] | join(" ") | contains($owner)) ]
            | length' 2>/dev/null || echo 0)"
      if [[ "$vz_left" != "0" ]]; then
        echo "  WARNING: $vz_left ExternalDNS record(s) for $CLUSTER_NAME remain in $DOMAIN_NAME."
        echo "    aws route53 list-resource-record-sets --hosted-zone-id $vz_id"
        issues=$((issues + 1))
      else
        echo "  OK: no ExternalDNS records for $CLUSTER_NAME in $DOMAIN_NAME."
      fi
    fi
  fi

  echo ""
  if [[ "$issues" -eq 0 ]]; then
    echo "Verification passed: all resources cleaned up successfully."
  else
    echo "Verification found $issues issue(s). Review the warnings above before considering cleanup complete."
  fi
}

_force_remove_namespaced_finalizers() {
  local resource_type="$1"

  kubectl get "$resource_type" --all-namespaces \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns name; do
        [[ -z "${ns:-}" || -z "${name:-}" ]] && continue
        echo "  Removing finalizers from ${resource_type}/${name} in namespace ${ns}"
        kubectl patch "$resource_type" "$name" \
          -n "$ns" \
          --type=merge \
          -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
      done
}

# Best-effort helper: force-delete a namespaced resource type.
_force_delete_namespaced_resources() {
  local resource_type="$1"

  kubectl get "$resource_type" --all-namespaces \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns name; do
        [[ -z "${ns:-}" || -z "${name:-}" ]] && continue
        echo "  Force deleting ${resource_type}/${name} in namespace ${ns}"
        kubectl delete "$resource_type" "$name" \
          -n "$ns" \
          --ignore-not-found=true \
          --grace-period=0 \
          --force \
          --wait=false >/dev/null 2>&1 || true
      done
}

# Best-effort helper: remove Kubernetes finalizers from a cluster-scoped resource type.
_force_remove_cluster_finalizers() {
  local resource_type="$1"

  kubectl get "$resource_type" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r name; do
        [[ -z "${name:-}" ]] && continue
        echo "  Removing finalizers from ${resource_type}/${name}"
        kubectl patch "$resource_type" "$name" \
          --type=merge \
          -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
      done
}

# Best-effort helper: force-delete a cluster-scoped resource type.
_force_delete_cluster_resources() {
  local resource_type="$1"

  kubectl get "$resource_type" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r name; do
        [[ -z "${name:-}" ]] && continue
        echo "  Force deleting ${resource_type}/${name}"
        kubectl delete "$resource_type" "$name" \
          --ignore-not-found=true \
          --grace-period=0 \
          --force \
          --wait=false >/dev/null 2>&1 || true
      done
}

# Best-effort helper: remove namespace finalizers.
_force_remove_namespace_finalizers() {
  kubectl get ns \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns; do
        [[ -z "${ns:-}" ]] && continue
        case "$ns" in
          kube-system|kube-public|kube-node-lease|default)
            continue
            ;;
        esac

        echo "  Removing finalizers from namespace/${ns}"
        kubectl patch namespace "$ns" \
          --type=merge \
          -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
      done
}

# ---------------------------------------------------------------------------
# Crossplane-managed AWS resources
#
# These are NOT in Terraform state. Terraform created the cluster; Crossplane
# running inside that cluster created the S3 buckets, ECR repositories, SQS
# queues and EventBridge rules that consuming projects declared. So
# `terraform destroy` does not touch them, and destroying the cluster first
# removes the only thing that knows they exist.
#
# The result of getting this wrong is not a tidy-up problem. S3 bucket names
# are globally unique, so an orphaned bucket means the next bootstrap of this
# platform FAILS to create it - and the orphan keeps billing in the meantime.
#
# Hence: this runs FIRST, before any controller is scaled down, and it waits
# for Crossplane to confirm deletion rather than assuming it.
#
# Nothing here hardcodes a consuming project's resource names. Crossplane gives
# every managed resource CRD the `managed` category, so the set is discovered
# from the cluster. That keeps this platform repository free of knowledge about
# what any particular consumer declared.
# ---------------------------------------------------------------------------

MLOPS_WAIT_SECONDS="${MLOPS_WAIT_SECONDS:-300}"

_crossplane_present() {
  kubectl get crd providerconfigs.aws.upbound.io >/dev/null 2>&1 \
    || kubectl get crd managedresourceactivationpolicies.apiextensions.crossplane.io >/dev/null 2>&1
}

# Bucket names, read from the Bucket managed resources themselves. The AWS name
# is the external-name annotation when set, otherwise metadata.name.
_crossplane_bucket_names() {
  kubectl get buckets.s3.aws.m.upbound.io,buckets.s3.aws.upbound.io \
    -A -o json 2>/dev/null \
    | python3 -c '
import sys, json
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in doc.get("items", []):
    ann = (item.get("metadata") or {}).get("annotations") or {}
    name = ann.get("crossplane.io/external-name") or item["metadata"]["name"]
    print(name)
' 2>/dev/null || true
}

_empty_bucket_completely() {
  local bucket="$1"

  if ! aws s3api head-bucket --bucket "$bucket" --region "$AWS_REGION" >/dev/null 2>&1; then
    return 0
  fi

  echo "    Emptying $bucket (versions and delete markers)..."
  # Versioning is on for these buckets, so plain `aws s3 rm --recursive` leaves
  # every noncurrent version behind and the bucket still refuses to delete.
  for selector in "Versions" "DeleteMarkers"; do
    while true; do
      local payload count
      payload="$(aws s3api list-object-versions \
        --bucket "$bucket" \
        --region "$AWS_REGION" \
        --query "{Objects: ${selector}[].{Key:Key,VersionId:VersionId}}" \
        --max-items 1000 \
        --output json 2>/dev/null || true)"

      count="$(echo "$payload" \
        | python3 -c "import sys,json; d=json.load(sys.stdin); print(len(d.get('Objects') or []))" 2>/dev/null || echo 0)"

      [[ "$count" == "0" ]] && break

      echo "$payload" | aws s3api delete-objects \
        --bucket "$bucket" \
        --region "$AWS_REGION" \
        --delete file:///dev/stdin \
        --output text >/dev/null 2>&1 || break
    done
  done
}

cleanup_crossplane_managed_resources() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs not available. Skipping Crossplane resource cleanup."
    return 0
  fi

  aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER_NAME" >/dev/null 2>&1 || true

  if ! kubectl cluster-info --request-timeout=15s >/dev/null 2>&1; then
    echo "WARNING: cluster unreachable - cannot delete Crossplane-managed AWS resources."
    echo "         If this platform ever ran a project that declared S3 buckets,"
    echo "         ECR repositories, SQS queues or EventBridge rules through"
    echo "         Crossplane, THEY ARE NOW ORPHANED and still billing."
    echo "         Check for resources tagged ManagedBy=crossplane."
    return 0
  fi

  if ! _crossplane_present; then
    echo "Crossplane is not installed. Nothing to clean up."
    return 0
  fi

  local count
  count="$(kubectl get managed -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "$count" == "0" ]]; then
    echo "No Crossplane managed resources present."
    return 0
  fi

  echo "Found $count Crossplane-managed AWS resource(s). Deleting before cluster teardown."
  kubectl get managed -A --no-headers 2>/dev/null | awk '{print "    " $0}' | head -40 || true

  # Stop ArgoCD re-creating what is about to be deleted. Only the consuming
  # projects' Applications are removed, selected by their AppProject rather
  # than by name - the platform's own Applications are left alone because this
  # function runs before the platform teardown.
  echo "  Removing ArgoCD Applications that would re-sync these resources..."
  # project:part-of label pairs. The llm repository's ApplicationSets carry
  # part-of=llm-inference-platform, not llm-platform, so the label is listed
  # rather than derived. Its Crossplane resource is the model S3 bucket.
  local entry project part_of apps
  for entry in mlops:mlops-platform llm:llm-inference-platform; do
    project="${entry%%:*}"
    part_of="${entry#*:}"
    # Every Application in the project, selected with jq. Two things this
    # must not rely on:
    #   - `--field-selector spec.project=...`: Argo CD's CRDs declare no
    #     selectableFields, so the API server rejects it and nothing is
    #     deleted.
    #   - the argocd.argoproj.io/instance label: the projects' root
    #     app-of-apps (optional/<project>/*-platform.yaml) is applied with
    #     kubectl and doesn't carry it.
    # The root matters most. It runs with selfHeal, so while it exists it
    # re-creates the ApplicationSets deleted below, they regenerate the
    # Applications, and Crossplane re-creates the buckets this function is
    # about to wait for.
    apps="$(kubectl get applications.argoproj.io -n "$ARGOCD_NS" -o json 2>/dev/null \
      | jq -r --arg p "$project" '.items[] | select(.spec.project == $p) | .metadata.name' 2>/dev/null || true)"
    if [[ -n "$apps" ]]; then
      echo "    $project: $(echo "$apps" | wc -l | tr -d ' ') Application(s)"
      # Word-splitting is intended: one name per argument.
      # shellcheck disable=SC2086
      kubectl delete applications.argoproj.io -n "$ARGOCD_NS" $apps \
        --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
    fi
    # ApplicationSets regenerate Applications, so they go first in practice;
    # field-selector on spec.project is not supported for ApplicationSets, so
    # these are matched on the label the templates set.
    kubectl delete applicationsets.argoproj.io -n "$ARGOCD_NS" \
      -l "app.kubernetes.io/part-of=${part_of}" \
      --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
  done

  # S3 buckets must be empty before AWS will delete them, and Crossplane does
  # not empty them for you - the Bucket resource just stays Deleting forever
  # with a BucketNotEmpty error in its conditions.
  local buckets
  buckets="$(_crossplane_bucket_names)"
  if [[ -n "$buckets" ]]; then
    echo "  Emptying Crossplane-managed buckets first..."
    while IFS= read -r bucket; do
      [[ -z "$bucket" ]] && continue
      _empty_bucket_completely "$bucket"
    done <<< "$buckets"
  fi

  echo "  Deleting managed resources..."
  kubectl delete managed -A --all --wait=false >/dev/null 2>&1 || true

  echo "  Waiting up to ${MLOPS_WAIT_SECONDS}s for Crossplane to delete them in AWS..."
  local deadline=$((SECONDS + MLOPS_WAIT_SECONDS))
  local remaining
  while (( SECONDS < deadline )); do
    remaining="$(kubectl get managed -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "$remaining" == "0" ]]; then
      echo "  All Crossplane-managed AWS resources deleted."
      return 0
    fi
    sleep 10
  done

  # Timed out. Strip finalizers so the namespace teardown is not blocked, but
  # be explicit that this ORPHANS whatever is left - removing the finalizer
  # tells Kubernetes the resource is gone, not AWS.
  echo
  echo "  WARNING: $remaining managed resource(s) did not finish deleting."
  kubectl get managed -A --no-headers 2>/dev/null | awk '{print "    " $0}' || true
  echo
  echo "  Removing their finalizers so the cluster teardown can proceed."
  echo "  THIS DOES NOT DELETE THEM IN AWS. Check manually for resources"
  echo "  tagged ManagedBy=crossplane, in particular S3 buckets - a leftover"
  echo "  bucket name will make the next bootstrap fail."
  echo

  local kinds
  kinds="$(kubectl api-resources --categories=managed -o name 2>/dev/null | tr '\n' ' ')"
  for kind in $kinds; do
    kubectl get "$kind" -A --no-headers -o custom-columns=NS:.metadata.namespace,N:.metadata.name 2>/dev/null \
      | while read -r ns name; do
          [[ -z "$name" ]] && continue
          if [[ "$ns" == "<none>" || -z "$ns" ]]; then
            kubectl patch "$kind" "$name" --type=merge \
              -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
          else
            kubectl patch "$kind" "$name" -n "$ns" --type=merge \
              -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
          fi
        done
  done
}

cleanup_kubernetes_resources() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs cluster_name/region not available. Skipping Kubernetes cleanup."
    return 0
  fi

  echo "Updating kubeconfig for cluster: $CLUSTER_NAME"
  aws eks update-kubeconfig \
    --region "$AWS_REGION" \
    --name "$CLUSTER_NAME" || true

  echo "Checking Kubernetes API server connectivity..."
  if ! kubectl cluster-info --request-timeout=15s >/dev/null 2>&1; then
    echo "WARNING: Kubernetes API server unreachable (cluster may already be deleted). Skipping Kubernetes resource cleanup."
    return 0
  fi

  # Before anything deletes a PV: afterwards nothing records which volumes
  # were this cluster's.
  _record_pv_ebs_volume_ids

  echo "NUKE MODE: stopping GitOps/controllers..."

  kubectl scale statefulset argocd-application-controller \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  kubectl scale deployment argocd-applicationset-controller \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  kubectl scale deployment argocd-repo-server \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  kubectl scale deployment argocd-server \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  kubectl scale deployment argocd-dex-server \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  kubectl scale deployment argocd-redis \
    -n "$ARGOCD_NS" \
    --replicas=0 >/dev/null 2>&1 || true

  echo "Deleting Argo CD controller workloads and pods..."
  kubectl delete statefulset argocd-application-controller \
    -n "$ARGOCD_NS" \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  kubectl delete deployment \
    -n "$ARGOCD_NS" \
    -l app.kubernetes.io/part-of=argocd \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  kubectl delete pod \
    -n "$ARGOCD_NS" \
    -l app.kubernetes.io/part-of=argocd \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  # Also stop common reconcilers that may keep cloud resources alive or recreate resources.
  echo "Stopping common platform controllers..."
  kubectl delete deployment \
    -n kube-system \
    aws-load-balancer-controller \
    external-dns \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  kubectl delete deployment \
    -n karpenter \
    karpenter \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  kubectl delete deployment \
    -n external-secrets \
    external-secrets \
    external-secrets-cert-controller \
    external-secrets-webhook \
    --ignore-not-found=true \
    --grace-period=0 \
    --force \
    --wait=false >/dev/null 2>&1 || true

  echo "Removing finalizers from Argo CD custom resources..."
  _force_remove_namespaced_finalizers applications.argoproj.io
  _force_remove_namespaced_finalizers applicationsets.argoproj.io
  _force_remove_namespaced_finalizers appprojects.argoproj.io

  echo "Force deleting Argo CD custom resources..."
  _force_delete_namespaced_resources applicationsets.argoproj.io
  _force_delete_namespaced_resources applications.argoproj.io
  _force_delete_namespaced_resources appprojects.argoproj.io

  echo "Force deleting ALL Kubernetes Ingresses..."
  _force_remove_namespaced_finalizers ingress
  _force_delete_namespaced_resources ingress

  echo "Force deleting ALL Kubernetes LoadBalancer Services..."
  kubectl get service --all-namespaces \
    --field-selector spec.type=LoadBalancer \
    -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns name; do
        [[ -z "${ns:-}" || -z "${name:-}" ]] && continue
        echo "  Force deleting service/${name} in namespace ${ns}"
        kubectl patch service "$name" \
          -n "$ns" \
          --type=merge \
          -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
        kubectl delete service "$name" \
          -n "$ns" \
          --ignore-not-found=true \
          --grace-period=0 \
          --force \
          --wait=false >/dev/null 2>&1 || true
      done

  echo "Verifying Ingress and LoadBalancer Service removal..."
  for i in $(seq 1 8); do
    local lb_service_count
    local ingress_count

    lb_service_count="$(kubectl get service --all-namespaces \
      --field-selector spec.type=LoadBalancer \
      --no-headers 2>/dev/null | wc -l | tr -d ' ')"

    ingress_count="$(kubectl get ingress --all-namespaces \
      --no-headers 2>/dev/null | wc -l | tr -d ' ')"

    if [[ "$lb_service_count" == "0" && "$ingress_count" == "0" ]]; then
      echo "Kubernetes Ingresses and LoadBalancer Services removed from API."
      break
    fi

    echo "  Still present - LoadBalancer Services: $lb_service_count, Ingresses: $ingress_count ($i/8)"
    _force_remove_namespaced_finalizers ingress
    _force_delete_namespaced_resources ingress
    sleep 5
  done

  echo "Force deleting Karpenter resources..."
  _force_remove_cluster_finalizers nodepool.karpenter.sh
  _force_remove_cluster_finalizers nodeclaim.karpenter.sh
  _force_remove_cluster_finalizers ec2nodeclass.karpenter.k8s.aws
  _force_delete_cluster_resources nodeclaim.karpenter.sh
  _force_delete_cluster_resources nodepool.karpenter.sh
  _force_delete_cluster_resources ec2nodeclass.karpenter.k8s.aws

  echo "Force terminating Karpenter EC2 instances at AWS level..."
  _force_terminate_karpenter_instances

  echo "Force deleting PersistentVolumeClaims and PersistentVolumes..."
  _force_remove_namespaced_finalizers pvc
  _force_delete_namespaced_resources pvc
  _force_remove_cluster_finalizers pv
  _force_delete_cluster_resources pv

  echo "Force deleting platform namespaces..."
  kubectl get ns \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while read -r ns; do
        [[ -z "${ns:-}" ]] && continue
        case "$ns" in
          kube-system|kube-public|kube-node-lease|default)
            continue
            ;;
        esac

        echo "  Force deleting namespace/${ns}"
        kubectl patch namespace "$ns" \
          --type=merge \
          -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
        kubectl delete namespace "$ns" \
          --ignore-not-found=true \
          --grace-period=0 \
          --force \
          --wait=false >/dev/null 2>&1 || true
      done

  echo "Removing namespace finalizers again..."
  _force_remove_namespace_finalizers

  echo "Force deleting known CRDs..."
  kubectl delete crd applications.argoproj.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd applicationsets.argoproj.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd appprojects.argoproj.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true

  kubectl delete crd externalsecrets.external-secrets.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd secretstores.external-secrets.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd clustersecretstores.external-secrets.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd clusterexternalsecrets.external-secrets.io --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true

  kubectl delete crd nodepools.karpenter.sh --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd nodeclaims.karpenter.sh --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true
  kubectl delete crd ec2nodeclasses.karpenter.k8s.aws --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true

  kubectl get crd -o name 2>/dev/null \
    | grep -E '\.(kyverno\.io|wgpolicyk8s\.io)$' \
    | xargs -r kubectl delete --ignore-not-found=true --grace-period=0 --force --wait=false >/dev/null 2>&1 || true

  echo "Kubernetes nuke pass completed. AWS cleanup will remove leftover ALBs/NLBs/SGs/EBS/S3."
}

_wait_for_load_balancers_gone() {
  # `aws elbv2 delete-load-balancer` returns immediately; the ALB and - more
  # importantly - its ENIs in the subnets take a minute or two to disappear.
  # Running terraform destroy before then puts us back where we started, so
  # this blocks until AWS reports them gone.
  [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]] && return 0
  echo "Waiting for load balancers to finish deleting..."
  for i in $(seq 1 30); do
    local remaining
    remaining="$(aws elbv2 describe-load-balancers \
      --region "$AWS_REGION" \
      --query "LoadBalancers[].LoadBalancerArn" \
      --output text 2>/dev/null || true)"
    local still=0
    for lb_arn in $remaining; do
      local tag
      tag="$(aws elbv2 describe-tags --region "$AWS_REGION" --resource-arns "$lb_arn" \
        --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster'||Key=='kubernetes.io/cluster/${CLUSTER_NAME}'] | [0].Value" \
        --output text 2>/dev/null || true)"
      [[ -n "$tag" && "$tag" != "None" ]] && still=$((still + 1))
    done
    if [[ "$still" -eq 0 ]]; then
      echo "  All cluster load balancers are gone."
      return 0
    fi
    echo "  $still load balancer(s) still deleting ($i/30)..."
    sleep 10
  done
  echo "  WARNING: load balancers still present after 5 minutes." >&2
  echo "  terraform destroy may fail on DependencyViolation detaching the IGW." >&2
}

cleanup_leftover_aws_load_balancers() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs cluster_name/region not available. Skipping AWS Load Balancer cleanup."
    return 0
  fi

  echo "Deleting leftover AWS ALB/NLB resources tagged for cluster..."

  LB_ARNS="$(aws elbv2 describe-load-balancers \
    --region "$AWS_REGION" \
    --query "LoadBalancers[].LoadBalancerArn" \
    --output text 2>/dev/null || true)"

  for lb_arn in $LB_ARNS; do
    TAG_VALUE_K8S="$(aws elbv2 describe-tags \
      --region "$AWS_REGION" \
      --resource-arns "$lb_arn" \
      --query "TagDescriptions[0].Tags[?Key=='elbv2.k8s.aws/cluster'].Value | [0]" \
      --output text 2>/dev/null || true)"

    TAG_VALUE_CLUSTER="$(aws elbv2 describe-tags \
      --region "$AWS_REGION" \
      --resource-arns "$lb_arn" \
      --query "TagDescriptions[0].Tags[?Key=='kubernetes.io/cluster/${CLUSTER_NAME}'].Value | [0]" \
      --output text 2>/dev/null || true)"

    if [[ "$TAG_VALUE_K8S" == "$CLUSTER_NAME" || "$TAG_VALUE_CLUSTER" == "owned" || "$TAG_VALUE_CLUSTER" == "shared" ]]; then
      echo "Deleting leftover ALB/NLB: $lb_arn"

      aws elbv2 delete-load-balancer \
        --region "$AWS_REGION" \
        --load-balancer-arn "$lb_arn" || true
    fi
  done

  echo "Deleting leftover Classic ELBs tagged for cluster..."

  ELB_NAMES="$(aws elb describe-load-balancers \
    --region "$AWS_REGION" \
    --query "LoadBalancerDescriptions[].LoadBalancerName" \
    --output text 2>/dev/null || true)"

  for elb_name in $ELB_NAMES; do
    TAG_VALUE_CLUSTER="$(aws elb describe-tags \
      --region "$AWS_REGION" \
      --load-balancer-names "$elb_name" \
      --query "TagDescriptions[0].Tags[?Key=='kubernetes.io/cluster/${CLUSTER_NAME}'].Value | [0]" \
      --output text 2>/dev/null || true)"

    if [[ "$TAG_VALUE_CLUSTER" == "owned" || "$TAG_VALUE_CLUSTER" == "shared" ]]; then
      echo "Deleting leftover Classic ELB: $elb_name"

      aws elb delete-load-balancer \
        --region "$AWS_REGION" \
        --load-balancer-name "$elb_name" || true
    fi
  done
}

cleanup_leftover_aws_security_groups() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs cluster_name/region not available. Skipping Security Group cleanup."
    return 0
  fi

  echo "Deleting leftover Security Groups created by the ingress controller for cluster: $CLUSTER_NAME..."

  # AWS Load Balancer Controller tags SGs it creates with elbv2.k8s.aws/cluster or ingress.k8s.aws/cluster
  for TAG_KEY in "elbv2.k8s.aws/cluster" "ingress.k8s.aws/cluster"; do
    SG_IDS="$(aws ec2 describe-security-groups \
      --region "$AWS_REGION" \
      --filters "Name=tag:${TAG_KEY},Values=${CLUSTER_NAME}" \
      --query "SecurityGroups[].GroupId" \
      --output text 2>/dev/null || true)"

    for sg_id in $SG_IDS; do
      echo "Deleting ingress-controller Security Group: $sg_id (tag: ${TAG_KEY})"
      # Revoke all ingress/egress rules first to break cross-SG dependencies
      aws ec2 revoke-security-group-ingress \
        --region "$AWS_REGION" \
        --group-id "$sg_id" \
        --ip-permissions \
          "$(aws ec2 describe-security-groups \
            --region "$AWS_REGION" \
            --group-ids "$sg_id" \
            --query "SecurityGroups[0].IpPermissions" \
            --output json 2>/dev/null)" 2>/dev/null || true
      aws ec2 revoke-security-group-egress \
        --region "$AWS_REGION" \
        --group-id "$sg_id" \
        --ip-permissions \
          "$(aws ec2 describe-security-groups \
            --region "$AWS_REGION" \
            --group-ids "$sg_id" \
            --query "SecurityGroups[0].IpPermissionsEgress" \
            --output json 2>/dev/null)" 2>/dev/null || true
      aws ec2 delete-security-group \
        --region "$AWS_REGION" \
        --group-id "$sg_id" || true
    done
  done

  # Also catch any SGs owned by the cluster that look like LBC-managed ones
  # (named k8s-* which is the LBC naming convention)
  SG_IDS_OWNED="$(aws ec2 describe-security-groups \
    --region "$AWS_REGION" \
    --filters \
      "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
      "Name=group-name,Values=k8s-*" \
    --query "SecurityGroups[].GroupId" \
    --output text 2>/dev/null || true)"

  for sg_id in $SG_IDS_OWNED; do
    echo "Deleting cluster-owned LBC Security Group: $sg_id"
    aws ec2 revoke-security-group-ingress \
      --region "$AWS_REGION" \
      --group-id "$sg_id" \
      --ip-permissions \
        "$(aws ec2 describe-security-groups \
          --region "$AWS_REGION" \
          --group-ids "$sg_id" \
          --query "SecurityGroups[0].IpPermissions" \
          --output json 2>/dev/null)" 2>/dev/null || true
    aws ec2 revoke-security-group-egress \
      --region "$AWS_REGION" \
      --group-id "$sg_id" \
      --ip-permissions \
        "$(aws ec2 describe-security-groups \
          --region "$AWS_REGION" \
          --group-ids "$sg_id" \
          --query "SecurityGroups[0].IpPermissionsEgress" \
          --output json 2>/dev/null)" 2>/dev/null || true
    aws ec2 delete-security-group \
      --region "$AWS_REGION" \
      --group-id "$sg_id" || true
  done
}

# ---------------------------------------------------------------------------
# Orphaned ENIs. The reason `terraform destroy` HANGS on the VPC rather than
# failing on it.
#
# A subnet cannot be deleted while any network interface sits in it, and the
# AWS provider does not fail fast on that - it retries DeleteSubnet,
# DetachInternetGateway and DeleteVpc for 20-40 minutes before giving up. So
# the post-destroy sweep that would have fixed it does not run until the hang
# is already over, which is exactly the trap that put the load balancer sweep
# in the wrong place.
#
# Killing a hung destroy is not an option: the backend is S3 with
# `use_lockfile = true`, so a SIGTERM mid-destroy strands a lock file and the
# next run needs `terraform force-unlock`. The fix is to leave nothing for it
# to block on.
#
# Only `available` ENIs are deleted. "available" means detached - nothing is
# using it, by definition - so this cannot take an interface away from a live
# resource. Terraform manages no ENIs in this stack; these are leaked by the
# VPC CNI (descriptions like `aws-K8S-i-<instance>`), by deleted load
# balancers, or by instances that went away mid-allocation.
#
# ENIs still `in-use` are reported rather than deleted, because an in-use ENI
# means something is still alive that should have been cleaned up first - and
# the attachment tells you what.
# ---------------------------------------------------------------------------
cleanup_orphaned_enis() {
  if [[ -z "$AWS_REGION" ]]; then
    echo "AWS_REGION not available. Skipping ENI sweep."
    return 0
  fi

  local vpc_id="$VPC_ID"
  if [[ -z "$vpc_id" && -n "$CLUSTER_NAME" ]]; then
    vpc_id="$(aws ec2 describe-vpcs \
      --region "$AWS_REGION" \
      --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned,shared" \
      --query "Vpcs[0].VpcId" --output text 2>/dev/null || true)"
    [[ "$vpc_id" == "None" ]] && vpc_id=""
  fi

  if [[ -z "$vpc_id" ]]; then
    echo "VPC ID not found. Skipping ENI sweep."
    return 0
  fi

  echo "Sweeping orphaned ENIs in VPC $vpc_id (detached only)..."

  local eni_ids
  eni_ids="$(aws ec2 describe-network-interfaces \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=status,Values=available" \
    --query "NetworkInterfaces[].NetworkInterfaceId" \
    --output text 2>/dev/null || true)"

  if [[ -z "$eni_ids" ]]; then
    echo "  No detached ENIs."
  else
    for eni_id in $eni_ids; do
      local description
      description="$(aws ec2 describe-network-interfaces \
        --region "$AWS_REGION" --network-interface-ids "$eni_id" \
        --query "NetworkInterfaces[0].Description" --output text 2>/dev/null || true)"
      echo "  Deleting detached ENI $eni_id (${description:-no description})"
      aws ec2 delete-network-interface \
        --region "$AWS_REGION" --network-interface-id "$eni_id" || true
    done
  fi

  # Diagnose, do not delete. If destroy still hangs after this, these lines
  # name the resource holding the subnet.
  local in_use
  in_use="$(aws ec2 describe-network-interfaces \
    --region "$AWS_REGION" \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=status,Values=in-use" \
    --query "NetworkInterfaces[].[NetworkInterfaceId,InterfaceType,Description]" \
    --output text 2>/dev/null || true)"

  if [[ -n "$in_use" ]]; then
    echo "  ENIs still IN USE - whatever owns these will block subnet deletion:"
    echo "$in_use" | sed 's/^/    /'
    echo "  (a NAT gateway ENI is expected here; Terraform deletes it with the NAT)"
  fi
}

# ---------------------------------------------------------------------------
# Orphaned ECR repositories.
#
# The primary path is Crossplane: `kubectl delete managed -A --all` deletes the
# Repository resources and the provider deletes the repositories in AWS. That
# now works even for repositories holding images, because the claims set
# `forceDelete: true` - without it AWS answers DeleteRepository with
# RepositoryNotEmptyException and the resource sits in Deleting forever.
#
# This is the backstop for when the primary path cannot run: the cluster is
# already gone, Crossplane was uninstalled, or the provider could not reach
# AWS. verify_cleanup already DETECTS these and warns; it never collected them,
# so a teardown that lost the cluster left three repositories billing for
# storage with nothing left to delete them.
#
# Scoped by BOTH tags. ManagedBy=crossplane alone is what verify_cleanup warns
# on, and it is too broad to delete on - in an account with a second cluster it
# would match that cluster's repositories too. The Cluster tag is what makes
# this specific, and it is why the MLOps claims now set it.
#
# --force is safe for images in a way it would not be for data: every image is
# rebuilt from a commit by build-images.yml, and the digest pins in Git name
# exactly which commit. Nothing unrecoverable is held. S3 buckets are
# deliberately NOT swept here - cleanup_s3_buckets handles them, and data is
# not reconstructible from a commit.
# ---------------------------------------------------------------------------
cleanup_leftover_ecr_repositories() {
  if [[ -z "$AWS_REGION" || -z "$CLUSTER_NAME" ]]; then
    echo "AWS_REGION/CLUSTER_NAME not available. Skipping ECR sweep."
    return 0
  fi

  echo "Sweeping orphaned ECR repositories for cluster $CLUSTER_NAME..."

  local arns
  arns="$(aws resourcegroupstaggingapi get-resources \
    --region "$AWS_REGION" \
    --tag-filters "Key=ManagedBy,Values=crossplane" "Key=Cluster,Values=${CLUSTER_NAME}" \
    --resource-type-filters "ecr" \
    --query "ResourceTagMappingList[].ResourceARN" \
    --output text 2>/dev/null || true)"

  if [[ -z "$arns" || "$arns" == "None" ]]; then
    echo "  No ECR repositories tagged for this cluster."
    return 0
  fi

  for arn in $arns; do
    # arn:aws:ecr:<region>:<account>:repository/<name>
    local repo="${arn##*repository/}"
    [[ -z "$repo" ]] && continue
    echo "  Deleting ECR repository: $repo (--force, discards images)"
    aws ecr delete-repository \
      --region "$AWS_REGION" \
      --repository-name "$repo" \
      --force >/dev/null 2>&1 \
      || echo "    WARNING: could not delete $repo - check it manually"
  done
}

cleanup_ebs_volumes_and_snapshots() {
  if [[ -z "$CLUSTER_NAME" || -z "$AWS_REGION" ]]; then
    echo "Terraform outputs cluster_name/region not available. Skipping EBS cleanup."
    return 0
  fi

  echo "Deleting EBS volumes tagged for cluster: $CLUSTER_NAME..."

  local tagged_ids volume_id state
  tagged_ids="$(aws ec2 describe-volumes \
    --region "$AWS_REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    --query "Volumes[].VolumeId" \
    --output text 2>/dev/null || true)"

  # Tagged volumes plus the ones recorded from PVs; see PV_EBS_VOLUME_IDS.
  VOLUME_IDS="$(printf '%s\n' $tagged_ids $PV_EBS_VOLUME_IDS | grep '^vol-' | sort -u | tr '\n' ' ')"

  for volume_id in $VOLUME_IDS; do
    state="$(aws ec2 describe-volumes \
      --region "$AWS_REGION" \
      --volume-ids "$volume_id" \
      --query "Volumes[0].State" \
      --output text 2>/dev/null || true)"
    case "$state" in
      ""|None|deleting|deleted)
        continue ;;
      in-use)
        # The instance it was attached to is terminating; delete-volume fails
        # until the detach completes.
        echo "Waiting for EBS volume to detach: $volume_id"
        aws ec2 wait volume-available \
          --region "$AWS_REGION" \
          --volume-ids "$volume_id" || true ;;
    esac
    echo "Deleting EBS volume: $volume_id"
    aws ec2 delete-volume \
      --region "$AWS_REGION" \
      --volume-id "$volume_id" || true
  done

  echo "Deleting Velero EBS snapshots for cluster: $CLUSTER_NAME..."

  SNAPSHOT_IDS="$(aws ec2 describe-snapshots \
    --region "$AWS_REGION" \
    --owner-ids self \
    --filters "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
    --query "Snapshots[].SnapshotId" \
    --output text 2>/dev/null || true)"

  for snapshot_id in $SNAPSHOT_IDS; do
    echo "Deleting EBS snapshot: $snapshot_id"
    aws ec2 delete-snapshot \
      --region "$AWS_REGION" \
      --snapshot-id "$snapshot_id" || true
  done

  echo "Deleting any remaining Velero snapshots (velero.io/backup tag)..."

  VELERO_SNAPSHOT_IDS="$(aws ec2 describe-snapshots \
    --region "$AWS_REGION" \
    --owner-ids self \
    --filters "Name=tag-key,Values=velero.io/backup" \
    --query "Snapshots[].SnapshotId" \
    --output text 2>/dev/null || true)"

  for snapshot_id in $VELERO_SNAPSHOT_IDS; do
    echo "Deleting Velero snapshot: $snapshot_id"
    aws ec2 delete-snapshot \
      --region "$AWS_REGION" \
      --snapshot-id "$snapshot_id" || true
  done
}

cleanup_s3_buckets() {
  if [[ -z "$AWS_REGION" ]]; then
    echo "AWS_REGION not available. Skipping S3 bucket cleanup."
    return 0
  fi

  echo "Finding S3 buckets tagged for cluster cleanup..."

  ALL_BUCKETS="$(aws s3api list-buckets \
    --query "Buckets[].Name" \
    --output text 2>/dev/null || true)"

  for bucket in $ALL_BUCKETS; do
    BUCKET_REGION="$(aws s3api get-bucket-location \
      --bucket "$bucket" \
      --query "LocationConstraint" \
      --output text 2>/dev/null || true)"

    # Normalize us-east-1 which returns "None"
    [[ "$BUCKET_REGION" == "None" ]] && BUCKET_REGION="us-east-1"

    [[ "$BUCKET_REGION" != "$AWS_REGION" ]] && continue

    TAGS="$(aws s3api get-bucket-tagging \
      --bucket "$bucket" \
      --region "$AWS_REGION" \
      --output json 2>/dev/null || true)"

    CLUSTER_TAG="$(echo "$TAGS" \
      | python3 -c "
import sys, json
tags = json.load(sys.stdin).get('TagSet', [])
print(next((t['Value'] for t in tags if t['Key'] in ('kubernetes.io/cluster/${CLUSTER_NAME}', 'velero-cluster', 'Cluster')), ''))
" 2>/dev/null || true)"

    VELERO_TAG="$(echo "$TAGS" \
      | python3 -c "
import sys, json
tags = json.load(sys.stdin).get('TagSet', [])
print(next((t['Value'] for t in tags if 'velero' in t['Key'].lower()), ''))
" 2>/dev/null || true)"

    NAME_MATCH=false
    [[ -n "$CLUSTER_NAME" && "$bucket" == *"$CLUSTER_NAME"* ]] && NAME_MATCH=true
    [[ "$bucket" == *"velero"* && -n "$CLUSTER_NAME" ]] && NAME_MATCH=true

    if [[ -n "$CLUSTER_TAG" || -n "$VELERO_TAG" || "$NAME_MATCH" == "true" ]]; then
      echo "Emptying versioned S3 bucket: $bucket"

      # Delete all object versions in batches
      while true; do
        VERSIONS="$(aws s3api list-object-versions \
          --bucket "$bucket" \
          --region "$AWS_REGION" \
          --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}' \
          --max-items 1000 \
          --output json 2>/dev/null || true)"

        OBJECT_COUNT="$(echo "$VERSIONS" \
          | python3 -c "import sys,json; d=json.load(sys.stdin); print(len(d.get('Objects') or []))" 2>/dev/null || echo 0)"

        [[ "$OBJECT_COUNT" == "0" ]] && break

        echo "  Deleting $OBJECT_COUNT versions..."
        echo "$VERSIONS" | aws s3api delete-objects \
          --bucket "$bucket" \
          --region "$AWS_REGION" \
          --delete file:///dev/stdin \
          --output text >/dev/null || true
      done

      # Delete all delete markers in batches
      while true; do
        MARKERS="$(aws s3api list-object-versions \
          --bucket "$bucket" \
          --region "$AWS_REGION" \
          --query '{Objects: DeleteMarkers[].{Key:Key,VersionId:VersionId}}' \
          --max-items 1000 \
          --output json 2>/dev/null || true)"

        MARKER_COUNT="$(echo "$MARKERS" \
          | python3 -c "import sys,json; d=json.load(sys.stdin); print(len(d.get('Objects') or []))" 2>/dev/null || echo 0)"

        [[ "$MARKER_COUNT" == "0" ]] && break

        echo "  Deleting $MARKER_COUNT delete markers..."
        echo "$MARKERS" | aws s3api delete-objects \
          --bucket "$bucket" \
          --region "$AWS_REGION" \
          --delete file:///dev/stdin \
          --output text >/dev/null || true
      done

      echo "  Bucket $bucket is now empty."
    fi
  done
}

# ── ExternalDNS Route53 records ──────────────────────────────────────────────
#
# ExternalDNS runs with `policy: sync`, so it deletes its own records when the
# Ingress that produced them goes away. It never gets the chance here:
# cleanup_kubernetes_resources force-removes Ingress finalizers and kills
# ArgoCD and the workloads in one pass, well inside ExternalDNS's reconcile
# interval, and `terraform destroy` then takes the nodes it was running on.
#
# What is left behind is a public hosted zone full of A records aliased to load
# balancers that no longer exist, plus the TXT ownership records beside them.
# Terraform does not clean them up because it does not own them - the zone
# usually predates the cluster - so they survive every teardown and accumulate
# one set per cluster lifetime.
#
# Worth sweeping for more than tidiness. An alias to a deleted ALB is a
# dangling delegation; and a later cluster that reuses the domain but NOT the
# cluster name inherits records whose ownership TXT names an owner that will
# never return, which ExternalDNS will neither adopt nor delete.
#
# ── What this deletes, and what proves it is ours ────────────────────────────
#
# Only records ExternalDNS itself claims for THIS cluster. It writes an
# ownership TXT beside every record it manages:
#
#   "heritage=external-dns,external-dns/owner=<txtOwnerId>,..."
#
# and gitops/networking/external-dns sets txtOwnerId to the cluster name. That
# owner string is the authorisation: a record is deleted only when an ownership
# TXT for this cluster sits at exactly that name. Nothing is inferred from the
# name, no record is matched by pattern, and NS and SOA are excluded outright -
# so a zone shared with anything else is safe.
#
# ExternalDNS writes TXTs in pairs, one at the bare name and one at
# `cname-<name>`, so the bare-name TXTs give the hostnames to clear and the
# prefixed ones are deleted alongside as the registry entries they are.
#
# ── Why jq ──────────────────────────────────────────────────────────────────
#
# A Route53 DELETE has to echo the record back exactly: TTL and values for a
# plain record, the full AliasTarget for an alias. jq passes the record through
# untouched, which is why it is in REQUIRED_COMMANDS at the top of this script
# rather than checked for here.
cleanup_externaldns_route53_records() {
  if [[ -z "$CLUSTER_NAME" || -z "$DOMAIN_NAME" ]]; then
    echo "cluster_name/domain_name not available. Skipping Route53 sweep."
    return 0
  fi

  echo "Sweeping ExternalDNS Route53 records for cluster $CLUSTER_NAME..."

  local zone_id
  zone_id="$(aws route53 list-hosted-zones-by-name \
    --dns-name "${DOMAIN_NAME}." \
    --query "HostedZones[?Name=='${DOMAIN_NAME}.' && Config.PrivateZone==\`false\`].Id | [0]" \
    --output text 2>/dev/null || true)"
  zone_id="${zone_id##*/}"

  if [[ -z "$zone_id" || "$zone_id" == "None" ]]; then
    echo "  No public hosted zone for $DOMAIN_NAME - nothing to sweep."
    return 0
  fi

  local records batch count
  records="$(mktemp)"
  batch="$(mktemp)"

  if ! aws route53 list-resource-record-sets \
    --hosted-zone-id "$zone_id" --output json > "$records" 2>/dev/null; then
    echo "  WARNING: could not list records in $zone_id - skipping."
    rm -f "$records" "$batch"
    return 0
  fi

  # $txt:  every ownership TXT for this cluster - both the bare-name one and
  #        the `cname-<name>` registry companion.
  # $bare: the hostnames those claim. A name is treated as a companion, and so
  #        excluded, ONLY when it carries a type prefix AND its stripped form
  #        is itself an owned TXT. Excluding every prefixed name instead would
  #        mis-handle a legitimate host like `a-team.platform.<domain>`:
  #        `^a-` matches, so its A record would be left behind while its
  #        ownership TXT was deleted - an orphan with nothing left to identify
  #        it. Verified against a fixture of both shapes.
  #
  # The record is bound to $r before the lookups. `($bare | index(.Name))`
  # reads .Name on the ARRAY, not the record, and jq fails with
  # "Cannot index array with string \"Name\"".
  jq --arg owner "external-dns/owner=${CLUSTER_NAME}" '
    [ .ResourceRecordSets[]
      | select(.Type == "TXT")
      | select([.ResourceRecords[].Value] | join(" ") | contains($owner))
      | .Name ] as $txt
    | [ $txt[]
        | . as $n
        | ($n | test("^(cname|a|aaaa|txt)-")) as $prefixed
        | ($txt | index($n | sub("^(cname|a|aaaa|txt)-"; ""))) as $companion
        | select( ($prefixed and $companion != null) | not ) ] as $bare
    | { Changes: [ .ResourceRecordSets[]
          | . as $r
          | select($r.Type != "NS" and $r.Type != "SOA")
          | select( ($bare | index($r.Name)) != null or ($txt | index($r.Name)) != null )
          | { Action: "DELETE", ResourceRecordSet: $r } ] }
  ' "$records" > "$batch"

  count="$(jq '.Changes | length' "$batch")"
  if [[ "$count" == "0" ]]; then
    echo "  No ExternalDNS records owned by $CLUSTER_NAME in $DOMAIN_NAME."
    rm -f "$records" "$batch"
    return 0
  fi

  echo "  Deleting $count record(s) owned by $CLUSTER_NAME:"
  jq -r '.Changes[] | "    " + .ResourceRecordSet.Type + " " + .ResourceRecordSet.Name' "$batch"

  # A change batch takes at most 1000 changes. One Ingress produces three
  # records, so this needs ~330 Ingresses to overflow, and the API would reject
  # the batch rather than apply part of it.
  if aws route53 change-resource-record-sets \
    --hosted-zone-id "$zone_id" \
    --change-batch "file://$batch" >/dev/null 2>&1; then
    echo "  Deleted $count record(s)."
  else
    echo "  WARNING: the Route53 delete failed. Records remain in $DOMAIN_NAME:"
    echo "    aws route53 list-resource-record-sets --hosted-zone-id $zone_id"
  fi

  rm -f "$records" "$batch"
}

# FIRST, before anything is scaled down. Crossplane has to be alive and
# reconciling to delete the AWS resources it owns, and ArgoCD has to be alive
# to stop re-creating them. cleanup_kubernetes_resources below kills both.
cleanup_crossplane_managed_resources

cleanup_kubernetes_resources
cleanup_karpenter_ec2_instances

cleanup_s3_buckets

# AFTER cleanup_kubernetes_resources, and that ordering is load-bearing in the
# opposite direction from the sweeps below. ExternalDNS runs `policy: sync`: for
# as long as it is alive and its Ingress still exists it RE-CREATES any record
# deleted out from under it, so a sweep that ran earlier would be undone within
# one reconcile interval. It has to run once ExternalDNS is gone.
#
# Before terraform destroy only so nothing resolves to a load balancer that is
# about to be deleted. Unlike the ENI and ALB sweeps, nothing here blocks the
# destroy - DNS records hold no VPC resources - so this is the one sweep that is
# purely about not leaving a mess behind.
cleanup_externaldns_route53_records

# BEFORE terraform destroy, not after.
#
# cleanup_kubernetes_resources force-removes the Ingress finalizer
# (ingress.k8s.aws/resources). That finalizer is the ONLY thing that makes the
# load balancer controller delete the ALB - strip it and the Ingress vanishes
# from Kubernetes while the ALB lives on in AWS. The verification loop then
# reports zero Ingresses and we proceed, which is a false green.
#
# The orphaned ALB keeps ENIs in the subnets, so terraform destroy hangs
# detaching the Internet Gateway:
#
#   DependencyViolation: Network vpc-... has some mapped public address(es)
#
# These two sweeps existed already but ran AFTER terraform destroy, so the
# thing that would have fixed it never got to run. Both target only
# controller-created resources - LBs tagged elbv2.k8s.aws/cluster or
# kubernetes.io/cluster/<name>, and SGs tagged elbv2.k8s.aws/cluster or
# ingress.k8s.aws/cluster - never anything Terraform manages.
cleanup_leftover_aws_load_balancers
_wait_for_load_balancers_gone
cleanup_leftover_aws_security_groups

# After the load balancers are gone, their ENIs are released - so sweep last,
# once there is nothing left to create new ones. See the function comment for
# why this cannot wait until after destroy.
cleanup_orphaned_enis

terraform destroy -auto-approve -input=false

# Second pass. Idempotent, and catches anything the destroy itself stranded.
cleanup_leftover_aws_load_balancers
cleanup_leftover_aws_security_groups
cleanup_orphaned_enis
cleanup_ebs_volumes_and_snapshots

# After the Crossplane path has had its chance and the cluster is gone. Scoped
# to this cluster's tags; see the function comment for why ManagedBy alone is
# not enough to delete on.
cleanup_leftover_ecr_repositories
cleanup_leftover_vpc

verify_cleanup

echo "Cleanup completed."