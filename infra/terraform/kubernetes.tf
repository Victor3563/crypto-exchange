locals {
  service_roles = { cluster = "eks.amazonaws.com", node = "ec2.amazonaws.com" }
  policies = {
    AmazonEKSClusterPolicy                  = "cluster"
    AmazonEKSWorkerNodePolicy               = "node"
    AmazonEKS_CNI_Policy                    = "node"
    AmazonEC2ContainerRegistryReadOnly      = "node"
    "service-role/AmazonEBSCSIDriverPolicy" = "node"
  }
}

resource "aws_iam_role" "service" {
  for_each = local.service_roles
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = each.value }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks" {
  for_each   = local.policies
  role       = aws_iam_role.service[each.value].name
  policy_arn = "arn:aws:iam::aws:policy/${each.key}"
}

resource "aws_eks_cluster" "exchange" {
  for_each = var.regions
  region   = each.key
  name     = "${local.name}-${each.key}"
  role_arn = aws_iam_role.service["cluster"].arn
  version  = var.kubernetes_version
  vpc_config {
    subnet_ids              = concat([for zone in each.value.zones : aws_subnet.private[zone].id], aws_subnet.control[*].id)
    endpoint_private_access = true
    endpoint_public_access  = false
  }
  depends_on = [aws_iam_role_policy_attachment.eks]
}

resource "aws_eks_node_group" "zone" {
  for_each        = local.subnets
  region          = each.value.region
  cluster_name    = aws_eks_cluster.exchange[each.value.region].name
  node_group_name = "workers-${each.key}"
  node_role_arn   = aws_iam_role.service["node"].arn
  subnet_ids      = [aws_subnet.private[each.key].id]
  instance_types  = [var.regions[each.value.region].node_type]
  disk_size       = 100
  scaling_config {
    desired_size = var.regions[each.value.region].nodes_per_zone
    min_size     = var.regions[each.value.region].nodes_per_zone
    max_size     = var.regions[each.value.region].nodes_per_zone
  }
  depends_on = [aws_route.egress, aws_route_table_association.private]
}

resource "aws_eks_addon" "ebs" {
  for_each     = var.regions
  region       = each.key
  cluster_name = aws_eks_cluster.exchange[each.key].name
  addon_name   = "aws-ebs-csi-driver"
  depends_on   = [aws_eks_node_group.zone]
}

resource "aws_eks_addon" "metrics" {
  for_each     = var.environment == "prod" ? var.regions : {}
  region       = each.key
  cluster_name = aws_eks_cluster.exchange[each.key].name
  addon_name   = "metrics-server"
  depends_on   = [aws_eks_node_group.zone]
}

output "cluster_names" {
  value = { for region, cluster in aws_eks_cluster.exchange : region => cluster.name }
}
