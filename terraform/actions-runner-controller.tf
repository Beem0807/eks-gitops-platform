# GitHub App credentials for Actions Runner Controller.
#
# The ARC controller itself never talks to GitHub - the per-runner-scale-set
# listener does. Each consuming project (for example the separate
# mlops-platform repository) deploys its own AutoScalingRunnerSet into the
# arc-runners namespace and points it at the Kubernetes Secret that
# gitops/ci/actions-runner-controller/arc-github-app-secret.yaml materialises
# from this Secrets Manager entry.
#
# A GitHub App is used instead of a PAT: it is scoped to the organisation or
# repositories the app is installed on, its installation token is short-lived
# and refreshed by the listener, and it is not tied to a human account.
#
# All three values default to empty so an EKS-only deployment still applies
# cleanly. The secret exists only when all three are supplied: an empty one
# would be a credential-shaped entry that authenticates nothing. bootstrap.sh
# and upgrade.sh write the arc-github-app=enabled|disabled label on the ArgoCD
# cluster Secret from arc_github_app_configured, and the ExternalSecret that
# reads this entry (gitops/ci/actions-runner-controller/arc-runner-identity.yaml)
# is gated on it.

locals {
  # nonsensitive() on the boolean only, so it can drive count and an output;
  # the key itself stays sensitive.
  arc_github_app_configured = (
    var.github_app_id != "" &&
    var.github_app_installation_id != "" &&
    nonsensitive(var.github_app_private_key != "")
  )
}

# Earlier versions created these without count, so state holds them at the
# bare address. Moving them keeps a configured secret in place; an unconfigured
# one is then planned for destruction, which is the point.
moved {
  from = aws_secretsmanager_secret.arc_github_app
  to   = aws_secretsmanager_secret.arc_github_app[0]
}

moved {
  from = aws_secretsmanager_secret_version.arc_github_app
  to   = aws_secretsmanager_secret_version.arc_github_app[0]
}

resource "aws_secretsmanager_secret" "arc_github_app" {
  count = local.arc_github_app_configured ? 1 : 0

  name                    = "arc-github-app"
  description             = "GitHub App credentials used by Actions Runner Controller runner scale sets"
  recovery_window_in_days = 0

  tags = merge(local.common_tags, {
    ExternalSecret = "true"
  })
}

resource "aws_secretsmanager_secret_version" "arc_github_app" {
  count = local.arc_github_app_configured ? 1 : 0

  secret_id = aws_secretsmanager_secret.arc_github_app[0].id

  # The three key names the ExternalSecret reads.
  secret_string = jsonencode({
    githubAppId             = var.github_app_id
    githubAppInstallationId = var.github_app_installation_id
    githubAppPrivateKey     = var.github_app_private_key
  })
}

output "arc_github_app_configured" {
  description = "Whether the ARC GitHub App credentials were supplied, and so whether the arc-github-app secret exists"
  value       = local.arc_github_app_configured
}
