# Planned once per examples/coreweave/infra/*.tfvars by checks.sh (its values as each run's variables); no variables of
# its own.
mock_provider "coreweave" {}
mock_provider "random" {}

run "plan" {
  command = plan

  # No example sets data_retention_days, so every shipped configuration gets the default rule.
  assert {
    condition     = one(coreweave_object_storage_bucket_lifecycle_configuration.metadata[0].rule).expiration.days == 30
    error_message = "every example gets the default rule: delete at 30 days; an example that sets data_retention_days needs its own assertion"
  }
}
