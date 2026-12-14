# Credential-free mock plans: configuration behaviour only, nothing is provisioned.
mock_provider "oci" {
  mock_data "oci_objectstorage_namespace" {
    defaults = {
      namespace = "exampletenancy"
    }
  }
}
mock_provider "random" {}

override_resource {
  target          = random_id.suffix
  override_during = plan
  values = {
    hex = "a1b2c3"
  }
}

override_data {
  target          = data.oci_identity_availability_domains.this
  override_during = plan
  values = {
    availability_domains = [{ name = "ad-1" }]
  }
}

override_data {
  target          = data.oci_containerengine_node_pool_option.this
  override_during = plan
  values = {
    sources = [{ source_name = "Oracle-Linux-8-OKE-1.34.1-100", image_id = "image-x86" }]
  }
}

override_resource {
  target          = oci_containerengine_cluster.this
  override_during = plan
  values = {
    id        = "cluster-id"
    endpoints = [{ public_endpoint = "203.0.113.10:6443" }]
  }
}

variables {
  region           = "us-ashburn-1"
  tenancy_ocid     = "tenancy-id"
  compartment_ocid = "compartment-id"
  api_allowed_cidr = "203.0.113.0/24"
  name             = "demo"
}

# The metadata bucket expires its data; the fast-registration bucket keeps its own rule and gets no new one.
run "retention_default" {
  command = plan

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE"]) == 1 && one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE"]).time_amount == "30" && one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE"]).time_unit == "DAYS"
    error_message = "the metadata bucket deletes objects after 30 days"
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "previous-object-versions" && r.action == "DELETE"]) == 1 && one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "previous-object-versions" && r.action == "DELETE"]).time_amount == "7"
    error_message = "the versioned metadata bucket deletes previous versions 7 days after they become previous"
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "ARCHIVE" || r.action == "INFREQUENT_ACCESS"]) == 0
    error_message = "no cold-storage rule by default"
  }

  # A rule without object_name_filter covers the whole bucket.
  assert {
    condition     = alltrue([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : length(r.object_name_filter) == 0])
    error_message = "no rule has an object name filter, so each covers the whole bucket"
  }

  assert {
    condition     = oci_objectstorage_object_lifecycle_policy.fast_registration.bucket == "demo-a1b2c3-fast-reg" && length(oci_objectstorage_object_lifecycle_policy.fast_registration.rules) == 1
    error_message = "the fast-registration bucket keeps only its own rule"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE" && r.time_amount == "90"]) == 1 && length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "previous-object-versions" && r.time_amount == "7"]) == 1
    error_message = "data_retention_days sets the object delete rule; the previous-version window stays 7 days"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(oci_objectstorage_object_lifecycle_policy.metadata) == 0
    error_message = "data_retention_days = 0 adds no lifecycle rule to the metadata bucket"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(oci_objectstorage_object_lifecycle_policy.metadata) == 0
    error_message = "data_retention_days = null adds no lifecycle rule to the metadata bucket"
  }
}

run "cold_storage_on" {
  command = plan

  variables {
    data_cold_storage_days = 10
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "INFREQUENT_ACCESS"]) == 1 && one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "INFREQUENT_ACCESS"]).time_amount == "10"
    error_message = "the metadata bucket moves objects to Infrequent Access after data_cold_storage_days"
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "DELETE"]) == 2
    error_message = "the delete rules stay when cold storage is on"
  }

  assert {
    condition     = one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "INFREQUENT_ACCESS"]).time_amount == "10"
    error_message = "the default cold storage class is INFREQUENT_ACCESS"
  }

  # A rule without object_name_filter covers the whole bucket.
  assert {
    condition     = alltrue([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : length(r.object_name_filter) == 0])
    error_message = "no rule has an object name filter, so each covers the whole bucket"
  }
}

run "cold_storage_archive" {
  command = plan

  variables {
    data_cold_storage_days  = 10
    data_cold_storage_class = "ARCHIVE"
  }

  assert {
    condition     = length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "ARCHIVE" && r.target == "objects" && r.time_amount == "10"]) == 1 && length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "INFREQUENT_ACCESS"]) == 0
    error_message = "data_cold_storage_class = ARCHIVE archives objects"
  }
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
    data_cold_storage_days  = 10
    data_cold_storage_class = "GLACIER"
  }

  expect_failures = [var.data_cold_storage_class]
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

run "cold_storage_without_retention" {
  command = plan

  variables {
    data_retention_days    = 0
    data_cold_storage_days = 10
  }

  assert {
    condition = (
      length(oci_objectstorage_object_lifecycle_policy.metadata) == 1 &&
      length(oci_objectstorage_object_lifecycle_policy.metadata[0].rules) == 1 &&
      one(oci_objectstorage_object_lifecycle_policy.metadata[0].rules).action == "INFREQUENT_ACCESS" &&
      one(oci_objectstorage_object_lifecycle_policy.metadata[0].rules).time_amount == "10"
    )
    error_message = "with retention off the only rule is the move to Infrequent Access"
  }
}

run "cold_storage_zero" {
  command = plan

  variables {
    data_cold_storage_days = 0
  }

  assert {
    condition = (
      length([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action != "DELETE"]) == 0 &&
      one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE"]).time_amount == "30"
    )
    error_message = "data_cold_storage_days = 0 adds no move rule, and the delete rule is unchanged"
  }
}

# Every other switch of this root at the value the runs above do not use, with cold storage on:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint = true
    data_cold_storage_days    = 10
  }

  assert {
    condition = (
      one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.target == "objects" && r.action == "DELETE"]).time_amount == "30" &&
      one([for r in oci_objectstorage_object_lifecycle_policy.metadata[0].rules : r if r.action == "INFREQUENT_ACCESS"]).time_amount == "10"
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
