# checks.sh runs this once per examples/nebius/infra/*.tfvars, with its values as each run's variables.
mock_provider "nebius" {}
mock_provider "random" {}

run "plans" {
  command = plan

  # No example sets data_retention_days, so every shipped configuration gets the default rule.
  assert {
    condition     = nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].expiration.days == 30 && nebius_storage_v1_bucket.metadata.lifecycle_configuration.rules[0].status == "ENABLED"
    error_message = "every example gets the default rule: delete at 30 days; an example that sets data_retention_days needs its own assertion"
  }
}
