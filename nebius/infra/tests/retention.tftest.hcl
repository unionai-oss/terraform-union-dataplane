mock_provider "nebius" {}
mock_provider "random" {}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# id is computed, so it is unknown during plan unless overridden there; the bucket policy and the
# group membership refer to it.
override_resource {
  target          = nebius_iam_v1_group.union
  override_during = plan
  values          = { id = "group-e00test" }
}

override_resource {
  target          = nebius_iam_v1_service_account.this
  override_during = plan
  values          = { id = "serviceaccount-e00test" }
}

override_resource {
  target          = nebius_mk8s_v1_cluster.this
  override_during = plan
  values          = { id = "mk8scluster-e00test" }
}

override_resource {
  target          = nebius_registry_v1_registry.this
  override_during = plan
  values          = { id = "registry-e00test" }
}

variables {
  region    = "test-region1"
  parent_id = "project-e00test"
  tenant_id = "tenant-e00test"
  subnet_id = "vpc-subnet-e00test"

  public_endpoint_allowed_cidrs = ["203.0.113.0/24"]
}

# The metadata bucket expires its data; the fast-registration bucket keeps its own rule and gets no new one.
run "retention_default" {
  command = plan

  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].expiration.days == 30 && nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].status == "ENABLED"
    error_message = "the metadata bucket expires objects after 30 days"
  }

  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].noncurrent_version_expiration.noncurrent_days == 7
    error_message = "the versioned metadata bucket expires noncurrent versions 7 days after they become noncurrent"
  }

  # The rule covers the whole bucket. Its filter is optional and computed, so the mock plan leaves it unknown when the
  # code does not set it; this override gives what is unset the values of an empty filter, while a prefix, size limit
  # or tag set in the code still plans as written and fails an assertion below.
  override_resource {
    target          = nebius_storage_v1_bucket.metadata
    override_during = plan
    values = {
      lifecycle_configuration = { rules = { filter = { prefix = "", object_size_greater_than_bytes = 0, object_size_less_than_bytes = 0, tags = {} } } }
    }
  }

  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].filter.prefix == ""
    error_message = "the rule has no prefix filter, so it covers the whole bucket"
  }

  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].filter.object_size_greater_than_bytes == 0 && nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].filter.object_size_less_than_bytes == 0
    error_message = "the rule has no object size limit, so it covers the whole bucket"
  }

  assert {
    condition     = length(nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].filter.tags) == 0
    error_message = "the rule has no tag filter, so it covers the whole bucket"
  }

  assert {
    condition     = nebius_storage_v1_bucket.fast_registration.lifecycle_configuration.rules[0].expiration.days == 7 && length(nebius_storage_v1_bucket.fast_registration.lifecycle_configuration.rules) == 1
    error_message = "the fast-registration bucket keeps only its own 7 day rule"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].expiration.days == 90 && nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].noncurrent_version_expiration.noncurrent_days == 7
    error_message = "data_retention_days sets the expiration; the noncurrent window stays 7 days"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length([for r in nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules : r if r.status == "ENABLED"]) == 0 && one(nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules).status == "DISABLED"
    error_message = "data_retention_days = 0 leaves no enabled lifecycle rule on the metadata bucket"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length([for r in nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules : r if r.status == "ENABLED"]) == 0 && one(nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules).status == "DISABLED"
    error_message = "data_retention_days = null leaves no enabled lifecycle rule on the metadata bucket"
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

# Every other switch of this root at the value the runs above do not use:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint = true
    node_public_ip            = false
  }

  assert {
    condition = (
      nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].expiration.days == 30 &&
      nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].status == "ENABLED"
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
