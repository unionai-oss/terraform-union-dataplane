# Credential-free mock plans: configuration behaviour only, nothing is provisioned.
mock_provider "coreweave" {}
mock_provider "random" {}

override_resource {
  target          = random_id.suffix
  override_during = plan
  values = {
    hex = "a1b2c3"
  }
}

variables {
  name   = "review"
  region = "US-EAST-04A"
}

# The metadata bucket expires its data.
run "retention_default" {
  command = plan

  assert {
    condition     = coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].bucket == "review-a1b2c3" && one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).expiration.days == 30
    error_message = "the metadata bucket expires objects after 30 days"
  }

  assert {
    condition     = one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).noncurrent_version_expiration.noncurrent_days == 7
    error_message = "the versioned metadata bucket expires noncurrent versions 7 days after they become noncurrent"
  }

  assert {
    # A traversal to the leaf, not one(rule) or length(rule): the rule's deprecated prefix attribute marks the whole
    # list, and Terraform 1.16.6 panics printing a failed assertion that references a marked value. The other
    # assertions already show there is one rule.
    condition     = coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule[0].filter.prefix == ""
    error_message = "the rule's filter has an empty prefix, so it covers the whole bucket"
  }

  assert {
    condition     = length(coreweave_object_storage_bucket_lifecycle_configuration.fast_registration) == 0
    error_message = "no separate fast-registration bucket, so none of its rules by default"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).expiration.days == 90 && one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).noncurrent_version_expiration.noncurrent_days == 7
    error_message = "data_retention_days sets the expiration; the noncurrent window stays 7 days"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(coreweave_object_storage_bucket_lifecycle_configuration.metadata) == 0
    error_message = "data_retention_days = 0 adds no lifecycle rule to the metadata bucket"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(coreweave_object_storage_bucket_lifecycle_configuration.metadata) == 0
    error_message = "data_retention_days = null adds no lifecycle rule to the metadata bucket"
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

# The other storage layout: a separate fast-registration bucket. The metadata bucket keeps its retention rule, and the
# separate bucket keeps only its own expiry.
run "retention_with_separate_fast_registration_bucket" {
  command = plan

  variables {
    separate_fast_registration_bucket = true
    fast_registration_retention_days  = 14
    data_retention_days               = 90
  }

  assert {
    condition = (
      length(coreweave_object_storage_bucket_lifecycle_configuration.metadata) == 1 &&
      coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].bucket == "review-a1b2c3" &&
      one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).expiration.days == 90 &&
      one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).noncurrent_version_expiration.noncurrent_days == 7
    )
    error_message = "with a separate fast-registration bucket, the metadata bucket still expires objects at data_retention_days and noncurrent versions after 7 days"
  }

  assert {
    condition = (
      coreweave_object_storage_bucket_lifecycle_configuration.fast_registration[0].bucket == "review-a1b2c3-fast-reg" &&
      one(coreweave_object_storage_bucket_lifecycle_configuration.fast_registration[0].rule).expiration.days == 14
    )
    error_message = "the separate fast-registration bucket expires at fast_registration_retention_days, not data_retention_days"
  }
}

# Every other switch of this root at the value the runs above do not use:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint = true
  }

  assert {
    condition = (
      one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).expiration.days == 30
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
