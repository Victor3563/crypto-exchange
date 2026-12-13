data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "archive" {
  for_each            = var.regions
  region              = each.key
  bucket              = "${local.name}-${data.aws_caller_identity.current.account_id}-${each.key}"
  object_lock_enabled = true
}

resource "aws_s3_bucket_versioning" "archive" {
  for_each = var.regions
  region   = each.key
  bucket   = aws_s3_bucket.archive[each.key].id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_object_lock_configuration" "archive" {
  for_each = var.regions
  region   = each.key
  bucket   = aws_s3_bucket_versioning.archive[each.key].bucket
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = 35
    }
  }
}

resource "aws_iam_role" "database" {
  for_each           = var.regions
  name               = "${local.name}-db-${each.key}"
  assume_role_policy = aws_iam_role.service["node"].assume_role_policy
}

resource "aws_iam_instance_profile" "database" {
  for_each = var.regions
  role     = aws_iam_role.database[each.key].name
}

resource "aws_iam_role_policy" "database" {
  for_each = var.regions
  role     = aws_iam_role.database[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ssm:GetParameter"], Resource = "arn:aws:ssm:${each.key}:${data.aws_caller_identity.current.account_id}:parameter/${local.name}-*/*" },
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = aws_s3_bucket.archive[each.key].arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"], Resource = "${aws_s3_bucket.archive[each.key].arn}/pg/*" }
    ]
  })
}
