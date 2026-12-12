# Security group for EFS mount targets that consuming repositories create with
# Crossplane.
#
# The split: a consuming repository owns its EFS file systems and mount targets
# (provider-aws-efs, see crossplane.tf), but not the network rule that lets
# nodes reach them. Creating a security group needs ec2:CreateSecurityGroup and
# ec2:AuthorizeSecurityGroupIngress, and no Crossplane provider role in this
# platform holds any EC2 security group permission. Keeping it that way means
# no manifest can open a port on the cluster's network: the one NFS rule lives
# here, in Terraform, and consumers attach this group to their mount targets by
# ID (the efs-mount-target-security-group-id cluster-secret annotation).
#
# Ingress is from the node security group, which both the managed node group
# and every Karpenter node carry - Karpenter EC2NodeClasses select it by the
# karpenter.sh/discovery tag - so a pod on any node can mount. Pods use the
# node's network path for NFS: the EFS CSI node plugin mounts on the host.
#
# No egress rules: security groups are stateful, so replies to an allowed
# inbound NFS connection are permitted without one, and a mount target never
# opens connections of its own.
resource "aws_security_group" "efs_mount_targets" {
  name        = "${var.cluster_name}-efs-mount-targets"
  description = "NFS from cluster nodes to EFS mount targets created by consuming repositories"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.common_tags, {
    Name = "${var.cluster_name}-efs-mount-targets"
  })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "efs_nfs_from_nodes" {
  security_group_id            = aws_security_group.efs_mount_targets.id
  description                  = "NFS from cluster nodes"
  ip_protocol                  = "tcp"
  from_port                    = 2049
  to_port                      = 2049
  referenced_security_group_id = module.eks.node_security_group_id

  tags = local.common_tags
}
