# Optional: LLM inference platform

An opt-in ArgoCD Application that points this cluster at the separate
[llm-inference-platform](https://github.com/Beem0807/llm-inference-platform)
repository: NVIDIA Dynamo + SGLang serving a model with disaggregated prefill
and decode on dedicated GPU node pools.

Nothing in this directory is deployed by default. It lives outside `gitops/`
for the same reason as [optional/mlops](../mlops/README.md#why-this-lives-outside-gitops).

---

## What an EKS-only deployment gets

Nothing from here: no `llm` AppProject, no GPU node pools, no operators. The GPU
`EC2NodeClass` and `NodePool`s are defined in the LLM repository, so a cluster
that never applies this directory cannot launch a GPU instance.

---

## What this repository provides for it

The LLM repository owns its AWS resources - an S3 bucket for the model and an
EFS file system the GPU workers mount - and creates them with Crossplane. This
repository provides only what a consumer cannot or should not own:

| Piece | Where | Why here |
|---|---|---|
| `provider-aws-efs` + `<cluster>-crossplane-efs` role | `gitops/infrastructure/crossplane/`, `terraform/crossplane.tf` | Crossplane providers and their IAM are platform-owned |
| `<cluster>-efs-mount-targets` security group (NFS from nodes) | `terraform/efs-mount-target-sg.tf` | No Crossplane role may open a port on the cluster network |
| `<cluster>-llm-model-loader` role (S3 read-only, one ServiceAccount) | `terraform/llm-workload-irsa.tf` | IAM roles are platform-owned, like the mlops workload roles |
| S3 gateway endpoint | `terraform/modules/vpc` | Model copies from S3 skip the NAT gateway; benefits every bucket |
| EFS CSI driver (node plugin only) | `gitops/storage/efs-csi-driver/` | A per-node storage driver, like the EBS one; any consumer can mount EFS through it |

The ApplicationSets read these from cluster-Secret annotations that
`terraform/scripts/bootstrap.sh` and `upgrade.sh` write:
`llm-model-loader-role-arn`, `private-subnet-ids` and
`efs-mount-target-security-group-id`. A cluster created before these existed
needs `terraform apply` followed by `upgrade.sh`.

The LLM repository's own prerequisite script later adds one more annotation,
`llm-efs-file-system-id`, and the `llm-model=available` label: the file system
ID only exists once Crossplane has created it.

---

## Before enabling it

0. **Platform pieces applied** - see the table above: `terraform apply`, then
   `terraform/scripts/upgrade.sh` so the cluster Secret carries the new
   annotations.

1. **GPU quota.** New AWS accounts usually have 0 vCPUs of "Running On-Demand
   G and VT instances". The LLM platform serves on 4 × g6.xlarge = 16 vCPUs and
   needs 32: a rollout with no downtime briefly runs a second TP pair in each
   GPU pool. With 16 it still serves, but model switches fall back to a
   recreate. See the LLM repository's `docs/deployment.md`.
2. **Who may reach the endpoint.** The inference endpoint is a public ALB
   restricted by `inbound-cidrs`, read from the cluster Secret, never
   committed:

   ```bash
   kubectl annotate secret -n argocd -l argocd.argoproj.io/secret-type=cluster \
     llm-demo-inbound-cidrs="$(curl -s https://checkip.amazonaws.com)/32" --overwrite
   ```

---

## Enabling it

AppProject first, then the Application - see the mlops README for why the
order matters with `kubectl apply -f <dir>`.

```bash
kubectl apply -f optional/llm/llm-project.yaml
kubectl apply -f optional/llm/llm-platform.yaml

kubectl get applications -n argocd -l app.kubernetes.io/component=llm
```

## Disabling it

```bash
kubectl delete -f optional/llm/llm-platform.yaml
```

`prune: true` removes the workloads, the GPU NodePools and therefore the GPU
nodes, and Crossplane deletes the EFS file system, its mount targets and the S3
bucket (`forceDestroy`, so its contents too). Re-enabling means running the LLM
repository's `scripts/upload-model.sh` again. Confirm none are left running before walking away - they are the
expensive part:

```bash
kubectl get nodes -l nvidia.com/gpu.present=true
aws ec2 describe-instances --filters Name=instance-type,Values=g6.* \
  Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId'
```
