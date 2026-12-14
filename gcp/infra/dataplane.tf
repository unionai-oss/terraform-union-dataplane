locals {
  metadata_bucket = "${var.name}-metadata-${random_id.suffix.hex}"
  fast_reg_bucket = "${var.name}-fast-reg-${random_id.suffix.hex}"

  # Union's Code Viewer reads both buckets from the browser.
  cors = {
    method          = ["HEAD", "GET"]
    response_header = ["ETag"]
    max_age_seconds = 3600
  }

  # 0 or null keeps everything: no delete rule. Cold storage can be on without it, and then only moves objects.
  data_retention_on    = coalesce(var.data_retention_days, 0) > 0
  data_cold_storage_on = coalesce(var.data_cold_storage_days, 0) > 0

  # Old versions of the versioned metadata bucket are deleted this many days after they become noncurrent: long enough to
  # recover an accidental overwrite, short enough that the delete at data_retention_days actually frees storage.
  # A fixed window, not data_retention_days, so data does not live twice as long as the setting.
  data_noncurrent_days = 7
}

resource "google_storage_bucket" "metadata" {
  name                        = local.metadata_bucket
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  versioning {
    enabled = true
  }

  # Flyte never cleans up its own run data, so the bucket expires it.
  dynamic "lifecycle_rule" {
    # A single-element list turns the rule on only when retention is on.
    for_each = local.data_retention_on ? [1] : []
    content {
      condition {
        age = var.data_retention_days
      }
      action {
        type = "Delete"
      }
    }
  }

  # The bucket is versioned: deleting the live object only archives it, so the archived versions go too.
  dynamic "lifecycle_rule" {
    # Archived versions only exist to be deleted along with the live objects, so the same condition.
    for_each = local.data_retention_on ? [1] : []
    content {
      condition {
        with_state                 = "ARCHIVED"
        days_since_noncurrent_time = local.data_noncurrent_days
      }
      action {
        type = "Delete"
      }
    }
  }

  # Optional colder storage class before the delete rule fires.
  dynamic "lifecycle_rule" {
    # A single-element list turns the rule on only when a cold-storage age is set.
    for_each = local.data_cold_storage_on ? [1] : []
    content {
      condition {
        age = var.data_cold_storage_days
      }
      action {
        type          = "SetStorageClass"
        storage_class = var.data_cold_storage_class
      }
    }
  }

  cors {
    origin          = var.cors_origins
    method          = local.cors.method
    response_header = local.cors.response_header
    max_age_seconds = local.cors.max_age_seconds
  }

  depends_on = [google_project_service.apis]
}

resource "google_storage_bucket" "fast_registration" {
  name                        = local.fast_reg_bucket
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  labels                      = local.labels

  # Fast-registration code bundles are only needed until the run that uses them finishes.
  lifecycle_rule {
    condition {
      age = var.fast_registration_retention_days
    }
    action {
      type = "Delete"
    }
  }

  cors {
    origin          = var.cors_origins
    method          = local.cors.method
    response_header = local.cors.response_header
    max_age_seconds = local.cors.max_age_seconds
  }

  depends_on = [google_project_service.apis]
}

resource "google_artifact_registry_repository" "this" {
  repository_id = var.name
  location      = var.region
  format        = "DOCKER"
  description   = "Union Image Builder repository"
  labels        = local.labels

  depends_on = [google_project_service.apis]
}

# One Google service account for both the union-system (platform) and union (task) Kubernetes service
# accounts; the chart's BACKEND and WORKER roles point at it.
resource "google_service_account" "union" {
  account_id   = "${var.name}-system"
  display_name = "Union data plane service account"

  depends_on = [google_project_service.apis]
}

resource "google_service_account_iam_member" "workload_identity" {
  # One binding per Kubernetes service account that impersonates the Google service account.
  for_each = toset(["union-system", "union"])

  service_account_id = google_service_account.union.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${module.gke.identity_namespace}[${var.namespace}/${each.value}]"
}

# Per-bucket grants (the docs' alternative to a project-wide conditional binding). objectAdmin does not
# include storage.buckets.get, which the operator calls at startup, hence the two reader roles the docs name
# (legacyBucketReader in the procedure, bucketViewer in the pitfalls section).
resource "google_storage_bucket_iam_member" "metadata" {
  # Each role on each bucket is its own member resource.
  for_each = toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader", "roles/storage.bucketViewer"])

  bucket = google_storage_bucket.metadata.name
  role   = each.value
  member = "serviceAccount:${google_service_account.union.email}"
}

resource "google_storage_bucket_iam_member" "fast_registration" {
  # Same roles as the metadata bucket.
  for_each = toset(["roles/storage.objectAdmin", "roles/storage.legacyBucketReader", "roles/storage.bucketViewer"])

  bucket = google_storage_bucket.fast_registration.name
  role   = each.value
  member = "serviceAccount:${google_service_account.union.email}"
}

# Image Builder pushes and pulls images.
resource "google_artifact_registry_repository_iam_member" "writer" {
  repository = google_artifact_registry_repository.this.name
  location   = var.region
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.union.email}"
}

# Kubelet pulls task images as the node account, not the pod's Workload Identity. Scoped to this repository
# rather than the module's project-wide grant_registry_access.
resource "google_artifact_registry_repository_iam_member" "node_reader" {
  repository = google_artifact_registry_repository.this.name
  location   = var.region
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${module.gke.service_account}"
}

# iam.serviceAccounts.signBlob, required for Image Builder authentication. The docs grant this project-wide;
# it is scoped to the account itself here, which is enough for self-signing and needs no condition.
resource "google_service_account_iam_member" "token_creator" {
  service_account_id = google_service_account.union.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.union.email}"
}
