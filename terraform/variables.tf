variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "ap-south-1"
}

variable "cluster_name" {
  description = "Name of the EKS cluster"
  type        = string
  default     = "simple-eks"
}

variable "vpc_name" {
  description = "Name of the VPC"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
  default     = "10.0.0.0/24"
}

variable "azs" {
  description = "List of availability zones"
  type        = list(string)
  default = [
    "ap-south-1a",
    "ap-south-1b"
  ]
}

variable "public_subnets" {
  description = "List of public subnet CIDR blocks"
  type        = list(string)
  default = [
    "10.0.0.0/26",
    "10.0.0.64/26"
  ]
}

variable "private_subnets" {
  description = "List of private subnet CIDR blocks"
  type        = list(string)
  default = [
    "10.0.0.128/26",
    "10.0.0.192/26"
  ]
}

variable "instance_type" {
  description = "EC2 instance type for the node group"
  type        = string
  default     = "m6a.large"
}

variable "tags" {
  description = "Tags to apply to all resources"
  type        = map(string)
  default = {
    Project   = "simple-eks"
    ManagedBy = "Terraform"
  }
}

locals {
  common_tags = merge(var.tags, {
    Environment = var.environment
  })
}

variable "node_desired_size" {
  type        = number
  description = "Desired number of EKS worker nodes"
  default     = 2
}

variable "node_min_size" {
  type        = number
  description = "Minimum number of EKS worker nodes"
  default     = 2
}

variable "node_max_size" {
  type        = number
  description = "Maximum number of EKS worker nodes"
  default     = 2
}


variable "domain_name" {
  description = "Route53 Domain Name"
  type        = string
}

variable "argocd_admin_password_plaintext" {
  description = "Plain Argo CD admin password stored in Secrets Manager for recovery"
  type        = string
  default     = null
  sensitive   = true
}

variable "argocd_admin_password_hash" {
  description = "Bcrypt hash of Argo CD admin password"
  type        = string
  default     = ""
  sensitive   = true
}

variable "grafana_admin_user" {
  description = "Grafana admin username"
  type        = string
  default     = "admin"
}

variable "grafana_admin_password" {
  description = "Grafana admin password"
  type        = string
  default     = ""
  sensitive   = true
}

variable "alertmanager_slack_webhook_url" {
  description = "Slack webhook URL for Alertmanager"
  type        = string
  default     = ""
  sensitive   = true
}

variable "environment" {
  description = "Deployment environment name (e.g. prod, staging)"
  type        = string
  default     = "prod"
}

variable "add_cluster_autoscaler_tags" {
  description = "Whether to add Cluster Autoscaler discovery tags to the node group"
  type        = bool
  default     = false
}

variable "enable_karpenter_discovery_tags" {
  description = "Whether to add Karpenter discovery tags to private subnets and node security group"
  type        = bool
  default     = false
}

variable "github_app_id" {
  description = "GitHub App ID used by Actions Runner Controller runner scale sets. Leave empty for EKS-only deployments."
  type        = string
  default     = ""
}

variable "github_app_installation_id" {
  description = "GitHub App installation ID for the org or repositories the runners serve. Leave empty for EKS-only deployments."
  type        = string
  default     = ""
}

variable "github_app_private_key" {
  description = "PEM-encoded GitHub App private key. Leave empty for EKS-only deployments."
  type        = string
  default     = ""
  sensitive   = true
}

variable "github_config_url" {
  description = <<-EOT
    GitHub organisation or repository the platform runner scale set registers
    with, e.g. "https://github.com/my-org" for org-wide runners or
    "https://github.com/my-org/my-repo" for a single repository. Must match the
    scope the GitHub App is installed on.

    Leave empty to skip deploying the runner scale set entirely - bootstrap.sh
    gates it on this value, so an EKS-only deployment gets the ARC controller
    with no runners and nothing that tries to reach GitHub.
  EOT
  type        = string
  default     = ""
}

variable "mlops_github_app_id" {
  description = <<-DESC
    App ID of the GitHub App the MLOps ingestion worker pushes with.

    Separate from github_app_id, which is for CI runners. This App needs
    Contents: Read and write on the MLOps repository and nothing else.

    Optional. Empty means the Secrets Manager entry is still created with empty
    values, so an EKS-only deployment applies cleanly and the MLOps
    ExternalSecret stays Healthy if that repository is ever pointed at this
    cluster. The ingestion worker fails loudly when it tries to push.
  DESC
  type        = string
  default     = ""
}

variable "mlops_github_app_installation_id" {
  description = "Installation ID of the MLOps ingestion GitHub App. Optional; see mlops_github_app_id."
  type        = string
  default     = ""
}

variable "mlops_github_app_private_key" {
  description = "PEM private key of the MLOps ingestion GitHub App. Optional; see mlops_github_app_id."
  type        = string
  default     = ""
  sensitive   = true
}

variable "mlops_bucket_prefix" {
  description = <<-EOT
    Name prefix of the S3 buckets the MLOps workloads may access.

    The MLOps repository's Crossplane claims fix the bucket names
    (gitops/crossplane/s3-buckets.yaml), so the prefix is knowable here even
    though the buckets themselves are created after this role exists. The IAM
    policies scope to `arn:aws:s3:::<prefix>*`, which keeps a new MLOps bucket
    from needing a Terraform change while still naming real resources.

    This replaced an `s3:BucketTag` condition. That key is only evaluated after
    ABAC is explicitly enabled per bucket - disabled by default - so the
    condition never matched and every object action was implicitly denied.
  EOT
  type        = string
  default     = "nabeem-fraud-detection-"
}

variable "llm_bucket_prefix" {
  description = <<-EOT
    Name prefix of the S3 buckets the LLM model-cache Job may read.

    The llm-inference-platform repository's Crossplane manifests fix the bucket
    name (gitops/model-store/model-store-aws.yaml), so the prefix is knowable
    here although the bucket is created after this role exists. Scoped by name
    prefix for the reason given on mlops_bucket_prefix.
  EOT
  type        = string
  default     = "nabeem-llm-"
}
