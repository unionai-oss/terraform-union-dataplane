# Data retention (dataplane.tf): the lifecycle rules on the metadata bucket. Plans against mock providers; nothing is
# created.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = {
      names = ["zone-a", "zone-b", "zone-c"]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = format("%012d", 1)
      arn        = format("arn:aws:iam::%012d:user/test", 1)
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }

  mock_data "aws_iam_session_context" {
    defaults = {
      issuer_arn = format("arn:aws:iam::%012d:role/test", 1)
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}"
    }
  }
}

mock_provider "random" {}

# The suffix is computed; fix it so the bucket names are known at plan time.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values = {
    hex = "abcd1234"
  }
}

# The role ARN is computed at apply time; override it so the plan sees a known value.
override_resource {
  target          = aws_iam_role.union_system
  override_during = plan
  values = {
    arn = format("arn:aws:iam::%012d:role/test-dp-union-system", 1)
  }
}

# Bucket ids and ARNs, the repository ARN and the OIDC provider ARN are computed. Known, distinct values let the
# tests read the policy documents (which are otherwise only known after apply) and tell the buckets apart.
override_resource {
  target          = aws_s3_bucket.this["metadata"]
  override_during = plan
  values = {
    id  = "metadata-id"
    arn = "arn:aws:s3:::metadata-bucket"
  }
}

override_resource {
  target          = aws_s3_bucket.this["fast_reg"]
  override_during = plan
  values = {
    id  = "fast-reg-id"
    arn = "arn:aws:s3:::fast-reg-bucket"
  }
}

override_resource {
  target          = aws_ecr_repository.image_builder
  override_during = plan
  values = {
    arn = format("arn:aws:ecr:us-east-2:%012d:repository/test-dp", 1)
  }
}

override_resource {
  target          = module.eks.aws_iam_openid_connect_provider.oidc_provider
  override_during = plan
  values = {
    arn = format("arn:aws:iam::%012d:oidc-provider/oidc.eks.us-east-2.amazonaws.com/id/TEST", 1)
    url = "oidc.eks.us-east-2.amazonaws.com/id/TEST"
  }
}

# module.eks.oidc_provider (the :aud and :sub condition keys) is derived from the cluster's OIDC issuer.
override_resource {
  target          = module.eks.aws_eks_cluster.this
  override_during = plan
  values = {
    identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-2.amazonaws.com/id/TEST" }] }]
    certificate_authority = [{ data = "Y2E=" }]
  }
}

variables {
  name   = "test-dp"
  region = "us-east-2"
}

# The metadata bucket expires its data; the fast-registration bucket keeps its own rule and gets no new one.
run "retention_default" {
  command = plan

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.expiration).days]) == 30
    error_message = "the metadata bucket expires objects after 30 days"
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.noncurrent_version_expiration).noncurrent_days]) == 7
    error_message = "the versioned metadata bucket expires noncurrent versions 7 days after they become noncurrent"
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : length(r.transition)]) == 0
    error_message = "no cold-storage transition by default"
  }

  # filter {} covers the whole bucket. The filter's prefix and object size limits are optional and computed, so the
  # mock plan leaves them unknown when the code does not set them; this override gives the unset ones the values S3
  # reports for an empty filter, while a value set in the code still plans as written and fails the assertion. Indexed
  # to the leaf, not through one(): the deprecated rule.prefix marks the list, and Terraform 1.16.6 panics printing a
  # failed assertion on a marked value.
  override_resource {
    target          = aws_s3_bucket_lifecycle_configuration.metadata
    override_during = plan
    values = {
      rule = { filter = { prefix = "", object_size_greater_than = 0, object_size_less_than = 0 } }
    }
  }

  assert {
    condition = (
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].prefix == "" &&
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].object_size_greater_than == 0 &&
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].object_size_less_than == 0
    )
    error_message = "the rule's filter has no prefix or object size limit, so it covers the whole bucket"
  }

  assert {
    condition = (
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter) == 1 &&
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].tag) == 0 &&
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].and) == 0
    )
    error_message = "the rule's filter has no tag or and condition, so it covers the whole bucket"
  }

  assert {
    condition     = aws_s3_bucket_lifecycle_configuration.metadata[0].bucket != aws_s3_bucket_lifecycle_configuration.fast_reg.bucket && one([for r in aws_s3_bucket_lifecycle_configuration.fast_reg.rule : one(r.expiration).days]) == 7 && one([for r in aws_s3_bucket_lifecycle_configuration.fast_reg.rule : length(r.transition)]) == 0
    error_message = "the fast-registration bucket keeps its own configuration, on its own bucket, unchanged"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.expiration).days]) == 90 && one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.noncurrent_version_expiration).noncurrent_days]) == 7
    error_message = "data_retention_days sets the expiration; the noncurrent window stays 7 days"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(aws_s3_bucket_lifecycle_configuration.metadata) == 0
    error_message = "data_retention_days = 0 adds no lifecycle rule to the metadata bucket"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(aws_s3_bucket_lifecycle_configuration.metadata) == 0
    error_message = "data_retention_days = null adds no lifecycle rule to the metadata bucket"
  }
}

run "cold_storage_on" {
  command = plan

  variables {
    data_retention_days     = 60
    data_cold_storage_days  = 30
    data_cold_storage_class = "STANDARD_IA"
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.transition).days]) == 30 && one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.transition).storage_class]) == "STANDARD_IA"
    error_message = "the metadata bucket moves objects to the cold class after data_cold_storage_days"
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.expiration).days]) == 60
    error_message = "the expiration stays when cold storage is on"
  }

  # filter {} covers the whole bucket. The filter's prefix and object size limits are optional and computed, so the
  # mock plan leaves them unknown when the code does not set them; this override gives the unset ones the values S3
  # reports for an empty filter, while a value set in the code still plans as written and fails the assertion. Indexed
  # to the leaf, not through one(): the deprecated rule.prefix marks the list, and Terraform 1.16.6 panics printing a
  # failed assertion on a marked value.
  override_resource {
    target          = aws_s3_bucket_lifecycle_configuration.metadata
    override_during = plan
    values = {
      rule = { filter = { prefix = "", object_size_greater_than = 0, object_size_less_than = 0 } }
    }
  }

  assert {
    condition = (
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].prefix == "" &&
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].object_size_greater_than == 0 &&
      aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].object_size_less_than == 0
    )
    error_message = "the rule's filter has no prefix or object size limit, so it covers the whole bucket"
  }

  assert {
    condition = (
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter) == 1 &&
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].tag) == 0 &&
      length(aws_s3_bucket_lifecycle_configuration.metadata[0].rule[0].filter[0].and) == 0
    )
    error_message = "the rule's filter has no tag or and condition, so it covers the whole bucket"
  }
}

run "cold_storage_default_class" {
  command = plan

  variables {
    data_cold_storage_days = 10
  }

  assert {
    condition     = one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.transition).storage_class]) == "GLACIER_IR"
    error_message = "the cold-storage class is GLACIER_IR unless set"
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
    data_cold_storage_class = "GLACIER_FLEXIBLE"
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
      length(aws_s3_bucket_lifecycle_configuration.metadata) == 1 &&
      length(one(aws_s3_bucket_lifecycle_configuration.metadata[0].rule).expiration) == 0 &&
      length(one(aws_s3_bucket_lifecycle_configuration.metadata[0].rule).noncurrent_version_expiration) == 0 &&
      length(one(aws_s3_bucket_lifecycle_configuration.metadata[0].rule).transition) == 1
    )
    error_message = "with retention off the only action is the transition, and no expiration of any kind remains"
  }
}

run "cold_storage_zero" {
  command = plan

  variables {
    data_cold_storage_days = 0
  }

  assert {
    condition = (
      length(one(aws_s3_bucket_lifecycle_configuration.metadata[0].rule).transition) == 0 &&
      one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.expiration).days]) == 30
    )
    error_message = "data_cold_storage_days = 0 adds no transition, and the expiration is unchanged"
  }
}

# Every other switch of this root at the value the runs above do not use, with cold storage on:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    cluster_endpoint_public_access       = true
    cluster_endpoint_public_access_cidrs = ["192.0.2.10/32"]
    single_nat_gateway                   = true
    data_cold_storage_days               = 10
  }

  assert {
    condition = (
      one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.expiration).days]) == 30 &&
      one([for r in aws_s3_bucket_lifecycle_configuration.metadata[0].rule : one(r.transition).days]) == 10
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
