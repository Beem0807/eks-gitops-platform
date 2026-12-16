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

The LLM repository owns its model bucket and creates it with Crossplane
(`provider-aws-s3`). The serving pods stream the weights from it straight to
GPU memory. This repository provides only what a consumer should not own:

| Piece | Where | Why here |
|---|---|---|
| `<cluster>-llm-model-reader` role (S3 read-only, one ServiceAccount: `llm-serving/model-reader`) | `terraform/llm-workload-irsa.tf` | IAM roles are platform-owned, like the mlops workload roles |
| S3 gateway endpoint | `terraform/modules/vpc` | Model reads from S3 skip the NAT gateway; benefits every bucket |

The ApplicationSets read the role from the `llm-model-reader-role-arn`
cluster-Secret annotation, which `terraform/scripts/bootstrap.sh` and
`upgrade.sh` write. A cluster created before it existed needs
`terraform apply` followed by `upgrade.sh`.

---

## Before enabling it

0. **Platform pieces applied** - see the table above: `terraform apply`, then
   `terraform/scripts/upgrade.sh` so the cluster Secret carries the new
   annotation.

1. **GPU quota.** New AWS accounts usually have 0 vCPUs of "Running On-Demand
   G and VT instances". The LLM platform serves on 2 × g6.2xlarge (prefill)
   + 2 × g6.xlarge (decode) = 24 vCPUs. A rollout that starts a second TP
   pair in each GPU pool reaches 48. See the LLM repository's
   `docs/deployment.md`.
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

Turn serving off first, so the inference graph is deleted while its operator is
certainly running, then remove the app:

```bash
kubectl label secret -n argocd -l argocd.argoproj.io/secret-type=cluster llm-serving-
kubectl delete -f optional/llm/llm-platform.yaml
```

The root Application carries ArgoCD's resources finalizer, so the delete
cascades to the LLM repository's ApplicationSets and the Applications they
generated. Those with their own finalizer delete their resources:

| Removed | Left in place |
|---------|---------------|
| Inference graph, Mooncake, ALB and its DNS record | GPU Operator, Dynamo operator, Grove, KAI Scheduler (core nodes) and their CRDs |
| GPU and CPU NodePools, and therefore their nodes | The four namespaces |
| S3 bucket (`forceDestroy`, contents too) | |
| Dashboard, alert rules | |

The operators are left on purpose: the Dynamo operator has to be running to
process the graph's deletion, and a cascade has no ordering between
Applications. They cost core-node capacity only. Re-enabling means running the
LLM repository's `scripts/upload-model.sh` again.

Confirm no GPU instance is left before walking away - they are the expensive
part:

```bash
kubectl get nodes -l nvidia.com/gpu.present=true
aws ec2 describe-instances --filters Name=instance-type,Values=g6.* \
  Name=instance-state-name,Values=running --query 'Reservations[].Instances[].InstanceId'
```

Tearing down the whole platform with `terraform/scripts/cleanup.sh` covers the
LLM resources too: it deletes this Application and the LLM ApplicationSets
before Crossplane's resources, and sweeps any bucket Crossplane left behind.
