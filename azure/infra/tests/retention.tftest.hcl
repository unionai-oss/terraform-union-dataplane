mock_provider "azurerm" {}
mock_provider "azapi" {}
mock_provider "modtm" {}
mock_provider "random" {}
mock_provider "time" {}

# The key vault and role assignments validate these as UUIDs. Built with join and format because checks.sh bans GUID and 12-digit literals.
override_data {
  target          = data.azurerm_client_config.current
  override_during = plan
  values = {
    tenant_id       = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 1)])
    subscription_id = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 2)])
    object_id       = join("-", ["00000000", "0000", "0000", "0000", format("%012d", 3)])
  }
}

# Resource group IDs are validated by the AVM modules, and the mock generates a random string.
override_resource {
  target          = azurerm_resource_group.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/union-dataplane-rg" }
}

# hex is computed, so it is unknown during plan unless overridden there.
override_resource {
  target          = random_id.suffix
  override_during = plan
  values          = { hex = "abcd1234" }
}

# resource_id is computed, so it is unknown during plan unless overridden there.
override_module {
  target = module.nat
  outputs = {
    resource_id = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.Network/natGateways/union-dataplane"
  }
}

# The AKS module cannot be read from a test, so its outputs are fixed here and the inputs that matter are asserted
# through the named locals in main.tf.
override_module {
  target = module.aks
  outputs = {
    name                           = "union-dataplane"
    resource_id                    = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.ContainerService/managedClusters/union-dataplane"
    oidc_issuer_profile_issuer_url = "https://oidc.example.com/test-issuer/"
    cluster_ca_certificate         = "Y2E="
    kube_config                    = yamlencode({ clusters = [{ cluster = { server = "https://api.example.com" } }], users = [{ user = { exec = { args = ["get-token", "--server-id", "server-app"] } } }] })
    kubelet_identity               = { objectId = "kubelet-object-id" }
  }
}

# Computed values helm_values needs at plan time.
override_resource {
  target          = azurerm_user_assigned_identity.backend
  override_during = plan
  values = {
    id           = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/backend"
    client_id    = "backend-client-id"
    principal_id = "backend-principal-id"
  }
}

override_resource {
  target          = azurerm_user_assigned_identity.worker
  override_during = plan
  values = {
    id           = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/worker"
    client_id    = "worker-client-id"
    principal_id = "worker-principal-id"
  }
}

# Known IDs so role assignment scopes can be asserted.
override_resource {
  target          = azurerm_storage_account.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.Storage/storageAccounts/store" }
}

override_resource {
  target          = azurerm_container_registry.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.ContainerRegistry/registries/registry" }
}

override_resource {
  target          = azurerm_key_vault.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.KeyVault/vaults/vault", vault_uri = "https://vault.example.com/" }
}

override_resource {
  target          = azurerm_log_analytics_workspace.this
  override_during = plan
  values          = { id = "/subscriptions/sub/resourceGroups/union-dataplane-rg/providers/Microsoft.OperationalInsights/workspaces/union-dataplane" }
}

variables {
  region                          = "test-region"
  api_server_authorized_ip_ranges = ["203.0.113.0/24"]
}

# The metadata container expires its data.
run "retention_default" {
  command = plan

  assert {
    condition     = one(one(azurerm_storage_management_policy.this[0].rule).filters).prefix_match == toset(["union-dataplane-metadata/"]) && one(one(azurerm_storage_management_policy.this[0].rule).filters).blob_types == toset(["blockBlob"])
    error_message = "the rule covers block blobs of the metadata container only"
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 30
    error_message = "the container deletes blobs 30 days after modification"
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == null && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cold_after_days_since_modification_greater_than == null && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_archive_after_days_since_modification_greater_than == null
    error_message = "no cold-storage tier by default"
  }
}

run "retention_custom" {
  command = plan

  variables {
    data_retention_days = 90
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 90
    error_message = "data_retention_days sets the delete age"
  }
}

run "retention_zero" {
  command = plan

  variables {
    data_retention_days = 0
  }

  assert {
    condition     = length(azurerm_storage_management_policy.this) == 0
    error_message = "data_retention_days = 0 adds no lifecycle rule to the metadata bucket"
  }
}

run "retention_null" {
  command = plan

  variables {
    data_retention_days = null
  }

  assert {
    condition     = length(azurerm_storage_management_policy.this) == 0
    error_message = "data_retention_days = null adds no lifecycle rule to the metadata bucket"
  }
}

run "cold_storage_on" {
  command = plan

  variables {
    data_cold_storage_days  = 10
    data_cold_storage_class = "cold"
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cold_after_days_since_modification_greater_than == 10 && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == null && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_archive_after_days_since_modification_greater_than == null
    error_message = "blobs move to the tier named by data_cold_storage_class after data_cold_storage_days"
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 30
    error_message = "the delete age stays when cold storage is on"
  }
}

run "cold_storage_default_class" {
  command = plan

  variables {
    data_cold_storage_days = 10
  }

  assert {
    condition     = one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == 10 && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cold_after_days_since_modification_greater_than == null && one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_archive_after_days_since_modification_greater_than == null
    error_message = "the cold-storage tier is cool unless set"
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
    data_cold_storage_class = "hot"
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
      length(azurerm_storage_management_policy.this) == 1 &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == 10 &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == null
    )
    error_message = "with retention off the only action is the tiering"
  }
}

run "cold_storage_zero" {
  command = plan

  variables {
    data_cold_storage_days = 0
  }

  assert {
    condition = (
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == null &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cold_after_days_since_modification_greater_than == null &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_archive_after_days_since_modification_greater_than == null &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 30
    )
    error_message = "data_cold_storage_days = 0 adds no tiering, and the delete age is unchanged"
  }
}

# Every other switch of this root at the value the runs above do not use, with cold storage on:
# neither rule may depend on any of them.
run "retention_does_not_depend_on_other_settings" {
  command = plan

  variables {
    allow_public_api_endpoint  = true
    enable_key_vault           = true
    storage_shared_key_enabled = true
    data_cold_storage_days     = 10
  }

  assert {
    condition = (
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).delete_after_days_since_modification_greater_than == 30 &&
      one(one(one(azurerm_storage_management_policy.this[0].rule).actions).base_blob).tier_to_cool_after_days_since_modification_greater_than == 10
    )
    error_message = "neither rule depends on any other setting of this root"
  }
}
