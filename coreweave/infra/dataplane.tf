# The Union dataplane layer on top of the base in main.tf: AI Object Storage and its credentials. CoreWeave
# authenticates with an S3 access key, so there is no workload identity or registry to create. Then the cloud layer
# of the Helm values, which the helm root (../helm/dataplane.tf) passes to the chart with the Union settings.

locals {
  metadata_bucket = local.unique_name
  # The metadata bucket doubles as the fast-registration bucket (as on the CoreWeave deploy page) unless a
  # separate one with an expiry rule is requested.
  fast_registration_bucket = var.separate_fast_registration_bucket ? "${local.unique_name}-fast-reg" : local.metadata_bucket
  bucket_names             = distinct([local.metadata_bucket, local.fast_registration_bucket])

  # 0 or null keeps everything: no expiration rule.
  data_retention_on = coalesce(var.data_retention_days, 0) > 0

  # Old versions of the versioned metadata bucket are deleted this many days after they become noncurrent: long enough to
  # recover an accidental overwrite, short enough that the delete at data_retention_days actually frees storage.
  # A fixed window, not data_retention_days, so data does not live twice as long as the setting.
  data_noncurrent_days = 7
}

# The organization needs at least one access policy before a bucket can be created, and without one every request
# returns 403 even with valid keys. Resources are built from names, not bucket references, to keep the policy
# ahead of the buckets in the dependency graph.
resource "coreweave_object_storage_organization_access_policy" "this" {
  name = local.unique_name

  statements = [
    {
      name       = "allow-union-s3-access"
      effect     = "Allow"
      actions    = ["s3:*"]
      resources  = flatten([for b in local.bucket_names : [b, "${b}/*"]])
      principals = ["*"]
    },
  ]
}

resource "coreweave_object_storage_bucket" "metadata" {
  name = local.metadata_bucket
  zone = var.region
  tags = local.labels

  # CoreWeave rejects bucket creation until the organization has an access policy.
  depends_on = [coreweave_object_storage_organization_access_policy.this]
}

# Versioning is recommended for the metadata bucket.
resource "coreweave_object_storage_bucket_versioning" "metadata" {
  bucket = coreweave_object_storage_bucket.metadata.name

  versioning_configuration {
    status = "Enabled"
  }
}

resource "coreweave_object_storage_bucket" "fast_registration" {
  # Optional second bucket, so the expiry rule never touches the metadata bucket.
  count = var.separate_fast_registration_bucket ? 1 : 0

  name = local.fast_registration_bucket
  zone = var.region
  tags = local.labels

  # CoreWeave rejects bucket creation until the organization has an access policy.
  depends_on = [coreweave_object_storage_organization_access_policy.this]
}

# Flyte never cleans up its own run data, so the metadata bucket expires it. Without a separate fast-registration
# bucket the code bundles live here too and expire with it. The bucket is versioned, so old versions go as well.
resource "coreweave_object_storage_bucket_lifecycle_configuration" "metadata" {
  # Retention off means nothing to configure (there is no cold-storage setting here), so no lifecycle configuration at all.
  count = local.data_retention_on ? 1 : 0

  bucket = coreweave_object_storage_bucket.metadata.name

  rule {
    id     = "expire-data"
    status = "Enabled"

    filter {
      prefix = ""
    }

    expiration {
      days = var.data_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = local.data_noncurrent_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  # The lifecycle write races the versioning one on the same bucket.
  depends_on = [coreweave_object_storage_bucket_versioning.metadata]
}

# TTL on code bundles bounds cost (data-retention recommendation).
resource "coreweave_object_storage_bucket_lifecycle_configuration" "fast_registration" {
  # Only the separate bucket gets an expiry rule.
  count = var.separate_fast_registration_bucket ? 1 : 0

  bucket = coreweave_object_storage_bucket.fast_registration[0].name

  rule {
    id     = "expire-fast-registration"
    status = "Enabled"

    filter {
      prefix = ""
    }

    expiration {
      days = var.fast_registration_retention_days
    }
  }
}

# The helm root writes this key pair into the `storage-credentials` Secret the dataplane reads. The secret key lives
# in this root's state, which the helm root reads in full: protect both state backends.
resource "coreweave_object_storage_access_key" "this" {
  duration_seconds = var.access_key_duration_seconds

  # A fixed map on purpose (as in union-dataplane-tf): changing attributes replaces the key, so deriving them
  # from var.labels would rotate the credentials on any label edit, and the API rejects uppercase letters and "/"
  # that labels allow.
  attributes = { application = "union-dataplane" }

  # Without an access policy the key authenticates but every request returns 403.
  depends_on = [coreweave_object_storage_organization_access_policy.this]
}

# --- Helm values: the CoreWeave layer of the dataplane values per the CoreWeave deploy page. The chart ships no
# CoreWeave overlay, so this is the whole cloud layer; the org, host and client ID are helm variables. No
# credentials: the key pair is in the storage-credentials Secret the helm root creates.

locals {
  helm_values = yamlencode({
    clusterName = coreweave_cks_cluster.this.name
    provider    = "custom"
    storage = {
      provider                   = "custom"
      authType                   = "accesskey"
      bucketName                 = coreweave_object_storage_bucket.metadata.name
      fastRegistrationBucketName = local.fast_registration_bucket
      credentialsSecretRef       = { name = "storage-credentials" }
      custom = {
        type      = "stow"
        container = coreweave_object_storage_bucket.metadata.name
        stow = {
          kind = "s3"
          config = {
            region                   = var.region
            auth_type                = "accesskey"
            endpoint                 = "https://cwobject.com"
            disable_ssl              = false
            disable_force_path_style = true
          }
        }
      }
    }
    fluentbit = {
      enabled = true
      env = [
        { name = "AWS_ACCESS_KEY_ID", valueFrom = { secretKeyRef = { name = "storage-credentials", key = "access_key_id" } } },
        { name = "AWS_SECRET_ACCESS_KEY", valueFrom = { secretKeyRef = { name = "storage-credentials", key = "secret_key" } } },
      ]
    }
  })
}
