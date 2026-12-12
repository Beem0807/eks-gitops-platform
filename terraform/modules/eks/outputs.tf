output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "cluster_certificate_authority_data" {
  value = module.eks.cluster_certificate_authority_data
}

output "oidc_provider_arn" {
  description = "OIDC provider ARN for IRSA"
  value       = module.eks.oidc_provider_arn
}
output "node_security_group_id" {
  description = "Security group shared by the managed node group and Karpenter nodes (selected by the karpenter.sh/discovery tag)"
  value       = module.eks.node_security_group_id
}
