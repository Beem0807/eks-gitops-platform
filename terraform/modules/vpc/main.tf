terraform {
  required_version = "~> 1.14"
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.vpc_name
  cidr = var.vpc_cidr

  azs             = var.azs
  public_subnets  = var.public_subnets
  private_subnets = var.private_subnets

  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  private_subnet_tags = merge(
    {
      "kubernetes.io/role/internal-elb" = "1"
    },
    var.enable_karpenter_discovery_tags ? {
      "karpenter.sh/discovery" = var.cluster_name
      "subnet-type"            = "private"
    } : {}
  )

  tags = var.tags
}
data "aws_region" "current" {}

# S3 gateway endpoint.
#
# Without it, every S3 request from a private subnet leaves through the single
# NAT gateway and pays NAT data processing on every byte: Thanos, Loki, Tempo
# and Velero writes, the MLOps buckets, and model weights for llm-serving. A
# gateway endpoint is a route-table entry, not an ENI: it has no hourly or
# per-GB charge, and same-region S3 transfer is free, so this only removes cost.
#
# Same-region buckets only. A bucket in another region still routes through the
# NAT gateway. No bucket in this platform uses an aws:SourceIp condition, which
# an endpoint would break (traffic arrives from the VPC endpoint, not the NAT
# gateway's public IP).
#
# Public route tables are included so anything in a public subnet takes the
# same path; it costs nothing.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"

  route_table_ids = concat(
    module.vpc.private_route_table_ids,
    module.vpc.public_route_table_ids
  )

  tags = merge(var.tags, {
    Name = "${var.vpc_name}-s3"
  })
}
