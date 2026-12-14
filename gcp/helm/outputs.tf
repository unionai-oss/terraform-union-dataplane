output "chart_version" {
  description = "Version of the Union dataplane chart installed."
  value       = helm_release.dataplane.version
}

output "namespace" {
  description = "Namespace the dataplane release runs in, where the union-secret-auth Secret lives."
  value       = helm_release.dataplane.namespace
}

output "sandbox_runtime_classes" {
  description = "RuntimeClass names a pod sets as runtimeClassName to run in a sandbox, null for a pool that does not exist: gvisor (GKE's own) and microvm (Kata, installed here). Each lands the pod on its pool without a toleration."
  value       = local.sandbox_runtime_classes
}
