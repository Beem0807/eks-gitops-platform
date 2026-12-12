# IRSA role for the LLM model cache Job (llm-inference-platform repository).
#
# The model's path into the cluster is:
#
#   laptop ── scripts/upload-model.sh ──▶ S3 ── model-cache Job ──▶ EFS ──▶ workers
#
# The upload runs with the operator's own AWS credentials, outside the cluster.
# Inside the cluster the only AWS identity is this role, and it can only READ:
# nothing in the cluster can write, overwrite or delete the stored model. The
# inference pods that sit behind the public ingress hold no AWS identity at all;
# they read weights from the EFS volume the Job fills.
#
# ── Why an exact ServiceAccount, unlike the MLOps roles ─────────────────────
#
# The mlops roles trust every ServiceAccount in a namespace (StringLike on
# system:serviceaccount:<ns>:*), so that repository can name its own accounts.
# Here the namespace is llm-serving, which also runs the public-facing
# inference pods, and exactly one workload needs S3: the model-cache Job. So
# the trust is pinned to that one ServiceAccount, and a pod in llm-serving
# under any other account cannot assume the role even if it is annotated.
#
# ── Why a bucket-name prefix, not an ARN ────────────────────────────────────
#
# Same reason as mlops-workload-irsa.tf: the bucket is created later by
# Crossplane in the consuming repository, and s3:BucketTag conditions are not
# evaluated unless ABAC is enabled per bucket.

locals {
  llm_model_loader_namespace       = "llm-serving"
  llm_model_loader_service_account = "model-loader"
}

data "aws_iam_policy_document" "llm_model_loader_trust" {
  statement {
    sid    = "AllowLlmModelLoaderServiceAccount"
    effect = "Allow"

    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_provider_url}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_provider_url}:sub"
      values   = ["system:serviceaccount:${local.llm_model_loader_namespace}:${local.llm_model_loader_service_account}"]
    }
  }
}

data "aws_iam_policy_document" "llm_model_loader" {
  #checkov:skip=CKV_AWS_356: scoped to buckets under var.llm_bucket_prefix; the trailing wildcard is the object path within them.

  # `aws s3 sync` lists the source prefix, then GETs each object. Read only: no
  # PutObject, no DeleteObject.
  statement {
    sid    = "LlmModelLoaderReadObjects"
    effect = "Allow"

    actions = ["s3:GetObject"]

    resources = ["arn:aws:s3:::${var.llm_bucket_prefix}*/*"]
  }

  statement {
    sid    = "LlmModelLoaderListBucket"
    effect = "Allow"

    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation"
    ]

    resources = ["arn:aws:s3:::${var.llm_bucket_prefix}*"]
  }
}

resource "aws_iam_policy" "llm_model_loader" {
  name        = "${var.cluster_name}-llm-model-loader"
  description = "Read-only access to LLM model buckets named ${var.llm_bucket_prefix}*"
  policy      = data.aws_iam_policy_document.llm_model_loader.json

  tags = local.common_tags
}

resource "aws_iam_role" "llm_model_loader" {
  name               = "${var.cluster_name}-llm-model-loader"
  description        = "Assumed via IRSA by ${local.llm_model_loader_namespace}/${local.llm_model_loader_service_account} only - read-only"
  assume_role_policy = data.aws_iam_policy_document.llm_model_loader_trust.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "llm_model_loader" {
  role       = aws_iam_role.llm_model_loader.name
  policy_arn = aws_iam_policy.llm_model_loader.arn
}
