# Security

The `gitops/security/` directory deploys the Kyverno admission controller, ClusterPolicy rules, and the Policy Reporter UI into the `security` namespace.

| File | What it deploys | Sync wave |
|------|----------------|-----------|
| `kyverno/kyverno.yaml` | Kyverno admission controller v3.10.0 | 3 |
| `kyverno/kyverno-policies.yaml` | Four `ClusterPolicy` rules (Audit mode) | 5 |
| `kyverno/policy-reporter.yaml` | Policy Reporter UI v2.24.1 + Kyverno plugin | 6 |

---

## Architecture

```
Every pod admission request
        │
        ▼
Kyverno Admission Controller
  │  evaluates ClusterPolicy rules
  │  writes results to PolicyReport / ClusterPolicyReport objects
  ▼
Policy Reporter UI
  │  reads PolicyReport / ClusterPolicyReport objects via Kubernetes API
  │  displays violations, pass/fail summaries per namespace
  ▼
kubectl port-forward svc/policy-reporter-ui -n security 8080:8080
```

---

## Kyverno

Installs the admission controller, background controller, cleanup controller, and reports controller. All four controllers are pinned to `app=core` nodes.

| Setting | Value |
|---------|-------|
| Chart | `kyverno` v3.10.0 (Kyverno v1.20.0) from `https://kyverno.github.io/kyverno` |
| Admission controller replicas | 1 |
| Namespace | `security` |
| Scheduling | `app=core` via **`global.nodeSelector` and `global.tolerations`** — set globally, never per component. 15 templates fall back to the globals, including the four hooks. Per-component tolerations are how the 3.10.0 bump broke: the new `check-legacy-policies` pre-install hook had no entry and was unschedulable |
| Images | **No overrides.** Chart defaults: `reg.kyverno.io/kyverno/*:v1.20.0` for the four controllers, `ghcr.io/kyverno/readiness-checker:v1.20.0` for webhook cleanup. Public ECR has neither a `kyverno` nor a `bitnami` namespace, so there is nothing there to point at |

### Why there are no image overrides

Chart 3.2.7 defaulted all seven cleanup jobs to `bitnami/kubectl:1.28.5`. This
repo set `image.registry: public.ecr.aws` on them, which asked for
`public.ecr.aws/bitnami/kubectl:1.28.5` — a path that does not exist, because
public ECR has no `bitnami` namespace. Every cleanup job therefore sat in
`ImagePullBackOff` from the first deploy, while the controllers ran fine: they
were never overridden and pulled the chart default.

Chart 3.10.0 removes those jobs entirely. `cleanupJobs` and
`policyReportsCleanup` are gone from the values, `batch/CronJob` drops from four
objects to zero, and `webhooksCleanup` now runs Kyverno's own
`readiness-checker` rather than kubectl. So the override is not replaced — it is
deleted.

Do not reintroduce a `public.ecr.aws` registry override here. That registry has
no `kyverno` namespace either (both `kyverno/kyverno` and `bitnami/kubectl`
return `NAME_UNKNOWN`), so there is no image on it to point at. The chart
defaults — `reg.kyverno.io` and `ghcr.io` — need the same NAT egress the nodes
already use.

### What the 3.2.7 → 3.10.0 bump touched

Kyverno v1.12.6 → v1.20.0. Four value paths changed and two apparent blockers
turned out not to be:

| | |
|---|---|
| `admissionController.resources` | moved under `.container.resources`. A bare `.resources` is now **silently ignored**, leaving chart defaults |
| `cleanupJobs.*`, `policyReportsCleanup` | removed from the chart |
| New `policies.kyverno.io` (11 CRDs) and `openreports.io` (4) groups | arrive as `CustomResourceDefinition`, which the security AppProject already whitelists. The chart creates no instances |
| `wgpolicyk8s.io` PolicyReport/ClusterPolicyReport | **still shipped**, so policy-reporter's `kyvernoPlugin` keeps reading the API it expects. `openreports.io` is additive |

The five `ClusterPolicy` definitions in `kyverno-policies.yaml` use
`kyverno.io/v1`, which is unchanged.

### Components

| Controller | Purpose |
|-----------|---------|
| `admissionController` | Validates/mutates resources on admission - the core webhook |
| `backgroundController` | Re-evaluates existing resources against policies (background scan) |
| `cleanupController` | Runs `ClusterCleanupPolicy` rules on a schedule |
| `reportsController` | Aggregates admission results into `PolicyReport` and `ClusterPolicyReport` objects |

Verify all pods are running:

```bash
kubectl get pods -n security -l app.kubernetes.io/name=kyverno
```

---

## ClusterPolicies

Four policies are deployed, all set to **Audit** mode (`validationFailureAction: Audit`). Audit mode writes results to `PolicyReport` objects without blocking pod admission - safe to enable on existing clusters.

| Policy | Category | Severity | What it checks |
|--------|----------|----------|----------------|
| `require-resource-limits` | Best Practices | Medium | Every container must declare `cpu` and `memory` limits |
| `disallow-privileged-containers` | Pod Security | High | `securityContext.privileged` must not be `true`; excludes `kube-system` and `karpenter` namespaces |
| `disallow-latest-tag` | Best Practices | Medium | Images must have an explicit tag; `:latest` is not allowed |
| `require-run-as-non-root` | Pod Security | Medium | `runAsNonRoot: true` must be set at pod or container level |

### Checking policy results

```bash
# List all ClusterPolicies
kubectl get clusterpolicy

# View policy reports per namespace
kubectl get policyreport -A

# Inspect violations in a specific namespace
kubectl describe policyreport -n <namespace>

# Check background scan results
kubectl get clusterpolicyreport
```

### ignoreDifferences

Kyverno's admission webhook mutates every `ClusterPolicy` it processes by injecting `skipBackgroundRequests: true` at the rule level. This field is not in the CRD schema for Server-Side Apply, so ArgoCD would permanently show the app as `OutOfSync`. The `ignoreDifferences` block on the ApplicationSet suppresses this:

```yaml
ignoreDifferences:
  - group: kyverno.io
    kind: ClusterPolicy
    jqPathExpressions:
      - .spec.rules[].skipBackgroundRequests
```

---

## Policy Reporter

Provides a read-only web UI over the `PolicyReport` and `ClusterPolicyReport` objects written by Kyverno.

| Setting | Value |
|---------|-------|
| Chart | `policy-reporter` v2.24.1 from `https://kyverno.github.io/policy-reporter` |
| Kyverno plugin | enabled - enriches reports with policy metadata |
| Access | `kubectl port-forward` only (no ingress) |
| Namespace | `security` |

### Accessing the UI

```bash
kubectl port-forward svc/policy-reporter-ui -n security 8080:8080
```

Then open `http://localhost:8080`.

### Verify pods are running

```bash
kubectl get pods -n security
```

Expected pods:

| Pod | Purpose |
|-----|---------|
| `policy-reporter-*` | Core reporter - watches PolicyReport objects |
| `policy-reporter-kyverno-plugin-*` | Kyverno plugin - enriches reports with policy details |
| `policy-reporter-ui-*` | Web UI |

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| Kyverno pods pending | Check taint toleration: `kubectl describe pod -n security <pod>`. All components require `app=core:NoSchedule` toleration. |
| ClusterPolicy shows `OutOfSync` in ArgoCD | Kyverno webhooks inject `skipBackgroundRequests` into rule specs. The `ignoreDifferences` block handles this - if still drifting, run `argocd app diff kyverno-policies-in-cluster`. |
| Policy Reporter UI blank / no data | Policies generate reports only after pod admission activity. Restart any pod to trigger report generation: `kubectl rollout restart deploy/<name> -n <namespace>`. |
| `policy-reporter-kyverno-plugin` pending | Check node scheduling: `kubectl describe pod -n security -l app.kubernetes.io/name=policy-reporter-kyverno-plugin`. Toleration for `app=core` must be present. |

For operational incidents see the runbooks:

| Symptom | Runbook |
|---------|---------|
| `kubectl get clusterpolicy` returns nothing / Kyverno pods crash-looping / deployment blocked by admission webhook | [kyverno-policy-violation.md](../../docs/runbooks/kyverno-policy-violation.md) |
