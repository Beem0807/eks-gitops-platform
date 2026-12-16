# IRSA role for the LLM serving pods (llm-inference-platform repository).
#
# The model's path into the cluster is:
#
#   laptop ── scripts/upload-model.sh ──▶ S3 ──▶ SGLang workers (Run:ai Model Streamer)
#                                          └───▶ frontend (tokenizer and config only)
#
# The upload runs with the operator's own AWS credentials, outside the cluster.
# Inside the cluster the only AWS identity is this role, and it can only READ:
# nothing in the cluster can write, overwrite or delete the stored model. The
# workers stream the weights from S3 straight to GPU memory; the frontend
# copies the small metadata files it needs to tokenize.
#
# ── Why an exact ServiceAccount, unlike the MLOps roles ─────────────────────
#
# The mlops roles trust every ServiceAccount in a namespace (StringLike on
# system:serviceaccount:<ns>:*), so that repository can name its own accounts.
# llm-serving also runs Mooncake, which needs no AWS access, so the trust is
# pinned to the one ServiceAccount the serving graph runs under. A pod in
# llm-serving under any other account cannot assume the role even if it is
# annotated.
#
# ── Why a bucket-name prefix, not an ARN ────────────────────────────────────
#
# Same reason as mlops-workload-irsa.tf: the bucket is created later by
# Crossplane in the consuming repository, and s3:BucketTag conditions are not
# evaluated unless ABAC is enabled per bucket.

locals {
  llm_model_reader_namespace       = "llm-serving"
  llm_model_reader_service_account = "model-reader"
}

data "aws_iam_policy_document" "llm_model_reader_trust" {
  statement {
    sid    = "AllowLlmModelReaderServiceAccount"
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
      values   = ["system:serviceaccount:${local.llm_model_reader_namespace}:${local.llm_model_reader_service_account}"]
    }
  }
}

data "aws_iam_policy_document" "llm_model_reader" {
  #checkov:skip=CKV_AWS_356: scoped to buckets under var.llm_bucket_prefix; the trailing wildcard is the object path within them.

  # The streamer lists the model prefix for its safetensors files and GETs them
  # in ranges; the frontend's `aws s3 sync` lists, then GETs. Read only: no
  # PutObject, no DeleteObject.
  statement {
    sid    = "LlmModelReaderReadObjects"
    effect = "Allow"

    actions = ["s3:GetObject"]

    resources = ["arn:aws:s3:::${var.llm_bucket_prefix}*/*"]
  }

  statement {
    sid    = "LlmModelReaderListBucket"
    effect = "Allow"

    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation"
    ]

    resources = ["arn:aws:s3:::${var.llm_bucket_prefix}*"]
  }
}

resource "aws_iam_policy" "llm_model_reader" {
  name        = "${var.cluster_name}-llm-model-reader"
  description = "Read-only access to LLM model buckets named ${var.llm_bucket_prefix}*"
  policy      = data.aws_iam_policy_document.llm_model_reader.json

  tags = local.common_tags
}

resource "aws_iam_role" "llm_model_reader" {
  name               = "${var.cluster_name}-llm-model-reader"
  description        = "Assumed via IRSA by ${local.llm_model_reader_namespace}/${local.llm_model_reader_service_account} only - read-only"
  assume_role_policy = data.aws_iam_policy_document.llm_model_reader_trust.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "llm_model_reader" {
  role       = aws_iam_role.llm_model_reader.name
  policy_arn = aws_iam_policy.llm_model_reader.arn
}
