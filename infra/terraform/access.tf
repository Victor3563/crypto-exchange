resource "aws_s3_bucket_metric" "requests" {
  for_each = var.regions
  region   = each.key
  bucket   = aws_s3_bucket.archive[each.key].id
  name     = "AllRequests"
}

resource "aws_eks_addon" "identity" {
  for_each     = var.regions
  region       = each.key
  cluster_name = aws_eks_cluster.exchange[each.key].name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.zone]
}

locals {
  clients = merge([for region, config in var.regions : {
    for app, path in { identity = "*/kyc/*", trading = "financial/audit/*", read-api = "read/history/*" } :
    "${region}-${app}" => {
      region  = region
      service = app
      prefix  = path
    } if app != "trading" || contains(config.databases, "finance")
  }]...)
}

resource "aws_iam_role" "archive" {
  for_each = local.clients
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Principal = { Service = "pods.eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "archive" {
  for_each = local.clients
  role     = aws_iam_role.archive[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([{
      Effect   = "Allow"
      Action   = concat(["s3:GetObject", "s3:GetObjectVersion"], each.value.service == "read-api" && !contains(local.hubs, each.value.region) ? [] : ["s3:PutObject", "s3:PutObjectRetention", "s3:PutObjectLegalHold"])
      Resource = [for region, bucket in aws_s3_bucket.archive : "${bucket.arn}/${each.value.prefix}" if each.value.service == "identity" ? region == each.value.region : contains(local.hubs, region)]
      }], each.value.service == "read-api" && contains(local.hubs, each.value.region) ? [{
      Effect    = "Allow"
      Action    = ["s3:ListBucketVersions"]
      Resource  = [for region, bucket in aws_s3_bucket.archive : bucket.arn if contains(local.hubs, region)]
      Condition = { StringLike = { "s3:prefix" = "read/history/*" } }
    }] : [])
  })
}

resource "aws_eks_pod_identity_association" "archive" {
  for_each        = local.clients
  region          = each.value.region
  cluster_name    = aws_eks_cluster.exchange[each.value.region].name
  namespace       = "exchange"
  service_account = "exchange-${each.value.service}"
  role_arn        = aws_iam_role.archive[each.key].arn
  depends_on      = [aws_eks_addon.identity]
}
