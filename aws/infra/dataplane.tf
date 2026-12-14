# The Union dataplane layer on top of the base in main.tf: object storage, the image registry and the IRSA role
# the Union Helm chart's service accounts assume. The chart itself is installed by ../helm/dataplane.tf, from the
# helm_values output.

locals {
  metadata_bucket = "${var.name}-${random_id.suffix.hex}-metadata"
  fast_reg_bucket = "${var.name}-${random_id.suffix.hex}-fast-reg"

  buckets = {
    metadata = local.metadata_bucket
    fast_reg = local.fast_reg_bucket
  }

  # 0 or null keeps everything: no delete rule. Cold storage can be on without it, and then only moves objects.
  data_retention_on    = coalesce(var.data_retention_days, 0) > 0
  data_cold_storage_on = coalesce(var.data_cold_storage_days, 0) > 0

  # Old versions of the versioned metadata bucket are deleted this many days after they become noncurrent: long enough to
  # recover an accidental overwrite, short enough that the delete at data_retention_days actually frees storage.
  # A fixed window, not data_retention_days, so data does not live twice as long as the setting.
  data_noncurrent_days = 7
}

resource "aws_s3_bucket" "this" {
  # One bucket for execution metadata, one for code bundles, so they can have different retention.
  for_each = local.buckets

  bucket = each.value
}

resource "aws_s3_bucket_public_access_block" "this" {
  # Both buckets: nothing here is ever public.
  for_each = aws_s3_bucket.this

  bucket                  = each.value.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Versioning is recommended on the metadata bucket only.
resource "aws_s3_bucket_versioning" "metadata" {
  bucket = aws_s3_bucket.this["metadata"].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_cors_configuration" "this" {
  # Code Viewer in the Union UI fetches code bundles straight from S3, so both buckets allow its origin.
  for_each = aws_s3_bucket.this

  bucket = each.value.id

  cors_rule {
    allowed_headers = ["*"]
    allowed_methods = ["GET", "HEAD"]
    allowed_origins = ["https://*.unionai.cloud"]
    expose_headers  = ["ETag"]
    max_age_seconds = 3600
  }
}

# Refuse plain-HTTP access to both buckets.
data "aws_iam_policy_document" "bucket" {
  for_each = aws_s3_bucket.this

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value.arn, "${each.value.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "this" {
  for_each = aws_s3_bucket.this

  bucket = each.value.id
  policy = data.aws_iam_policy_document.bucket[each.key].json

  # The public access block and the policy are both bucket-level writes that S3 rejects when they race.
  depends_on = [aws_s3_bucket_public_access_block.this]
}

# Docs: a TTL on fast-registration objects bounds cost.
resource "aws_s3_bucket_lifecycle_configuration" "fast_reg" {
  bucket = aws_s3_bucket.this["fast_reg"].id

  rule {
    id     = "expire-code-bundles"
    status = "Enabled"

    filter {}

    expiration {
      days = var.fast_registration_expiration_days
    }
  }
}

# Flyte never cleans up its own run data, so the metadata bucket expires it. A bucket has one lifecycle configuration,
# and the fast-registration bucket's is above, so this one is for the metadata bucket alone.
resource "aws_s3_bucket_lifecycle_configuration" "metadata" {
  # No retention and no cold storage means nothing to configure, so no lifecycle configuration at all.
  count = local.data_retention_on || local.data_cold_storage_on ? 1 : 0

  bucket = aws_s3_bucket.this["metadata"].id

  rule {
    id     = "expire-data"
    status = "Enabled"

    filter {}

    # Expiration is a block, so it exists only when retention is on.
    dynamic "expiration" {
      # Off for data_retention_days of 0 or null, when nothing may expire.
      for_each = local.data_retention_on ? [1] : []
      content {
        days = var.data_retention_days
      }
    }

    # The bucket is versioned: expiring the live object only leaves a delete marker over it, so old versions go too.
    dynamic "noncurrent_version_expiration" {
      # Same condition: noncurrent versions only need expiring when the live objects do.
      for_each = local.data_retention_on ? [1] : []
      content {
        noncurrent_days = local.data_noncurrent_days
      }
    }

    # Optional colder storage class before the expiration fires.
    dynamic "transition" {
      # Transition is a block, so it exists only when a cold-storage age is set.
      for_each = local.data_cold_storage_on ? [1] : []
      content {
        days          = var.data_cold_storage_days
        storage_class = var.data_cold_storage_class
      }
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # The AWS provider docs: lifecycle configuration and versioning on one bucket race unless this one waits.
  depends_on = [aws_s3_bucket_versioning.metadata]
}

resource "aws_ecr_repository" "image_builder" {
  name = var.name

  image_scanning_configuration {
    scan_on_push = true
  }
}

# Platform services run in the dataplane namespace and task pods in per-project namespaces, and both assume this
# role, hence the wildcard on the service-account subject (as given in the Union docs). The audience condition
# still limits it to this cluster's OIDC provider.
data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [module.eks.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${module.eks.oidc_provider}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "${module.eks.oidc_provider}:sub"
      values   = ["system:serviceaccount:*"]
    }
  }
}

resource "aws_iam_role" "union_system" {
  name               = "${var.name}-union-system"
  assume_role_policy = data.aws_iam_policy_document.trust.json
}

data "aws_iam_policy_document" "access" {
  statement {
    sid       = "S3BucketAccess"
    actions   = ["s3:DeleteObject*", "s3:GetObject*", "s3:ListBucket", "s3:PutObject*"]
    resources = flatten([for b in aws_s3_bucket.this : [b.arn, "${b.arn}/*"]])
  }

  statement {
    sid       = "ECRAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "ECRReadWrite"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [aws_ecr_repository.image_builder.arn]
  }
}

resource "aws_iam_role_policy" "access" {
  name   = "union-access"
  role   = aws_iam_role.union_system.id
  policy = data.aws_iam_policy_document.access.json
}
