aws_region = "ap-south-1"

vpc_name = "eks-vpc"

cluster_name = "simple-eks"

vpc_cidr = "10.0.0.0/16"

public_subnets = [
  "10.0.0.0/20",
  "10.0.16.0/20"
]

private_subnets = [
  "10.0.32.0/20",
  "10.0.48.0/20"
]

instance_type = "m6a.large"

node_desired_size = 2
node_min_size     = 2
node_max_size     = 4

environment = "prod"

domain_name = "nabeem.com"

add_cluster_autoscaler_tags     = true
enable_karpenter_discovery_tags = true