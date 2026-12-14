mock_provider "google" {
  mock_data "google_compute_zones" {
    defaults = { names = ["zone-a", "zone-b", "zone-c", "zone-d"] }
  }
}
mock_provider "google-beta" {}
mock_provider "random" {}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# The module's endpoint_dns output indexes a block that mock providers leave empty.
override_module {
  target = module.gke
  outputs = {
    ca_certificate     = "Y2E="
    endpoint           = "192.0.2.1"
    identity_namespace = "test-project.svc.id.goog"
    name               = "union-dataplane"
    service_account    = "node@test-project.iam.gserviceaccount.com"
  }
}

# email and name are computed, so they are unknown during plan unless overridden there.
override_resource {
  target          = google_service_account.union
  override_during = plan
  values = {
    email = "union-dataplane-system@test-project.iam.gserviceaccount.com"
    name  = "projects/test-project/serviceAccounts/union-dataplane-system@test-project.iam.gserviceaccount.com"
  }
}

# The repository's full name is computed; the IAM members take it as their target.
override_resource {
  target          = google_artifact_registry_repository.this
  override_during = plan
  values          = { name = "projects/test-project/locations/test-region1/repositories/union-dataplane" }
}

variables {
  project_id                 = "test-project"
  region                     = "test-region1"
  master_authorized_networks = [{ cidr_block = "203.0.113.0/24", display_name = "office" }]
}

# The metadata bucket expires its data; the fast-registration bucket keeps its own rule and gets no new one.
run "retention_default" {
  command = plan

  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete" && one(r.condition).age == 30]) == 1
    error_message = "the metadata bucket deletes objects after 30 days by default"
  }
  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete" && one(r.condition).with_state == "ARCHIVED" && one(r.condition).days_since_noncurrent_time == 7]) == 1
    error_message = "the versioned metadata bucket also deletes noncurrent versions 7 days after they become noncurrent"
  }
  assert {
    condition     = length(google_storage_bucket.metadata.lifecycle_rule) == 2 && length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]) == 0
    error_message = "no cold-storage rule by default"
  }

  # with_state cannot be asserted absent: it is unknown at plan when unset (the factory test in terraform-flyte says the
  # same). Every other condition attribute is known and null when unset.
  assert {
    condition     = [for r in google_storage_bucket.metadata.lifecycle_rule : [for k, v in one(r.condition) : k if k != "with_state" && v != null] if one(r.action).type == "Delete" && one(r.condition).age != null] == [["age"]]
    error_message = "the delete rule is conditioned on age alone, so it covers the whole bucket"
  }
  assert {
    condition     = [for r in google_storage_bucket.metadata.lifecycle_rule : [for k, v in one(r.condition) : k if k != "with_state" && v != null] if one(r.action).type == "Delete" && one(r.condition).days_since_noncurrent_time != null] == [["days_since_noncurrent_time"]]
    error_message = "the noncurrent rule is conditioned on days_since_noncurrent_time (and with_state) alone"
  }
  assert {
    condition     = length(google_storage_bucket.fast_registration.lifecycle_rule) == 1 && one(one(google_storage_bucket.fast_registration.lifecycle_rule).condition).age == 7
    error_message = "the fast-registration bucket keeps only its own 7 day rule"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete" && one(r.condition).age == 90]) == 1 && length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete" && one(r.condition).days_since_noncurrent_time == 7]) == 1
    error_message = "data_retention_days sets the age rule; the noncurrent window stays 7 days"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(google_storage_bucket.metadata.lifecycle_rule) == 0
    error_message = "data_retention_days = 0 leaves the metadata bucket without lifecycle rules"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(google_storage_bucket.metadata.lifecycle_rule) == 0
    error_message = "data_retention_days = null leaves the metadata bucket without lifecycle rules"
  }
}

run "cold_storage_on" {
  command = plan

  variables {
    data_cold_storage_days  = 10
    data_cold_storage_class = "COLDLINE"
  }

  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "SetStorageClass" && one(r.action).storage_class == "COLDLINE" && one(r.condition).age == 10]) == 1
    error_message = "the metadata bucket moves objects to the cold class after data_cold_storage_days"
  }
  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete"]) == 2
    error_message = "the delete rules stay when cold storage is on"
  }

  # with_state cannot be asserted absent: it is unknown at plan when unset (the factory test in terraform-flyte says the
  # same). Every other condition attribute is known and null when unset.
  assert {
    condition     = [for r in google_storage_bucket.metadata.lifecycle_rule : [for k, v in one(r.condition) : k if k != "with_state" && v != null] if one(r.action).type == "Delete" && one(r.condition).age != null] == [["age"]]
    error_message = "the delete rule is conditioned on age alone, so it covers the whole bucket"
  }
  assert {
    condition     = [for r in google_storage_bucket.metadata.lifecycle_rule : [for k, v in one(r.condition) : k if k != "with_state" && v != null] if one(r.action).type == "Delete" && one(r.condition).days_since_noncurrent_time != null] == [["days_since_noncurrent_time"]]
    error_message = "the noncurrent rule is conditioned on days_since_noncurrent_time (and with_state) alone"
  }
  assert {
    condition     = [for r in google_storage_bucket.metadata.lifecycle_rule : [for k, v in one(r.condition) : k if k != "with_state" && v != null] if one(r.action).type == "SetStorageClass"] == [["age"]]
    error_message = "the cold-storage rule is conditioned on age alone, so it covers the whole bucket"
  }
}

run "cold_storage_default_class" {
  command = plan

  variables {
    data_cold_storage_days = 10
  }

  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "SetStorageClass" && one(r.action).storage_class == "NEARLINE"]) == 1
    error_message = "the cold-storage class is NEARLINE unless set"
  }
}

run "cold_storage_zero" {
  command = plan

  variables {
    data_cold_storage_days = 0
  }

  assert {
    condition     = length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "SetStorageClass"]) == 0
    error_message = "data_cold_storage_days = 0 adds no cold-storage rule"
  }
}

run "retention_negative" {
  command = plan

  variables {
    data_retention_days = -1
  }

  expect_failures = [var.data_retention_days]
}

run "retention_fractional" {
  command = plan

  variables {
    data_retention_days = 1.5
  }

  expect_failures = [var.data_retention_days]
}

run "cold_storage_not_before_retention" {
  command = plan

  variables {
    data_retention_days    = 30
    data_cold_storage_days = 30
  }

  expect_failures = [var.data_cold_storage_days]
}

run "cold_storage_negative" {
  command = plan

  variables {
    data_cold_storage_days = -1
  }

  expect_failures = [var.data_cold_storage_days]
}

run "cold_storage_fractional" {
  command = plan

  variables {
    data_cold_storage_days = 2.5
  }

  expect_failures = [var.data_cold_storage_days]
}

run "cold_storage_bad_class" {
  command = plan

  variables {
    data_cold_storage_class = "STANDARD"
  }

  expect_failures = [var.data_cold_storage_class]
}

run "cold_storage_without_retention" {
  command = plan

  variables {
    data_retention_days    = 0
    data_cold_storage_days = 10
  }

  assert {
    condition = (
      length(google_storage_bucket.metadata.lifecycle_rule) == 1 &&
      one(one(google_storage_bucket.metadata.lifecycle_rule).action).type == "SetStorageClass" &&
      one(one(google_storage_bucket.metadata.lifecycle_rule).condition).age == 10
    )
    error_message = "with retention off the only rule is the move to the cold class after data_cold_storage_days"
  }
}

# Every other switch of this root at the value the runs above do not use, with cold storage on:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint = true
    deletion_protection       = false
    regional                  = false
    data_cold_storage_days    = 10
  }

  assert {
    condition = (
      length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "Delete" && one(r.condition).age == 30]) == 1 &&
      length([for r in google_storage_bucket.metadata.lifecycle_rule : r if one(r.action).type == "SetStorageClass" && one(r.condition).age == 10]) == 1
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
