# Security

The `gitops/security/` directory deploys the Kyverno admission controller, `ValidatingPolicy` rules, and the Policy Reporter UI into the `security` namespace.

| File | What it deploys | Sync wave |
|------|----------------|-----------|
| `kyverno/kyverno.yaml` | Kyverno admission controller v3.10.0 | 3 |
| `kyverno/kyverno-policies.yaml` | Four `ValidatingPolicy` rules, CEL-based (Audit mode) | 5 |
| `kyverno/policy-reporter.yaml` | Policy Reporter UI v2.24.1 + Kyverno plugin | 6 |

---

## Architecture

```
Every pod admission request
        │
        ▼
Kyverno Admission Controller
  │  evaluates ValidatingPolicy rules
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

The four policies in `kyverno-policies.yaml` were **migrated** from
`kyverno.io/v1 ClusterPolicy` to `policies.kyverno.io/v1 ValidatingPolicy`.
See below — this was the real cost of the bump.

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

Kyverno's admission webhook used to mutate every `ClusterPolicy` by injecting
`skipBackgroundRequests: true` at the rule level — a field absent from the CRD
schema for Server-Side Apply, which left the app permanently `OutOfSync` and
needed an `ignoreDifferences` block to suppress.

`ValidatingPolicy` has no `rules` and no such injection, so that block has been
**removed** rather than retargeted. If new drift appears after the migration,
add an entry for it then; do not pre-emptively suppress a field nothing writes.

### The migration from ClusterPolicy

As of Kyverno **1.20**, `kyverno.io` policy types are no longer executed. The
API still serves them for read, list, export and delete — so `kubectl get
clusterpolicy` would have kept listing four healthy-looking policies that
evaluated nothing, and the Policy Reporter UI would simply have gone empty.
The chart's `check-legacy-policies` pre-install hook refuses to install while
any remain, which is the only reason this surfaced.

Behaviour was preserved deliberately:

| | |
|---|---|
| `validationActions: [Audit]` | matches the old `validationFailureAction: Audit`. These **report, they do not block** — and never did |
| `autogen.podControllers.controllers` | the old `ClusterPolicy` auto-generated rules for Deployments, StatefulSets and the rest from a Pod rule. Without this the policies would only see bare Pods. Takes **lowercase plurals** — `daemonsets`, `deployments`, `jobs`, `statefulsets`, `cronjobs` — matching the legacy default. Note `enabled` belongs to `autogen.validatingAdmissionPolicy`, not here; putting it under `podControllers` fails server-side apply with `field not declared in schema` |
| Kyverno's pattern syntax → CEL | `object` is the admission object |

The AppProject needed `policies.kyverno.io/ValidatingPolicy` adding to its
`clusterResourceWhitelist`; the legacy `kyverno.io/ClusterPolicy` entry stays so
ArgoCD can prune the old objects.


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
