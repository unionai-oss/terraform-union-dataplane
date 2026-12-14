variable "allow_public_api_endpoint" {
  type        = bool
  description = "Allow master_authorized_networks to be empty, which leaves the public Kubernetes API endpoint open to any address. Off by default: list your CIDRs instead."
  default     = false
}

variable "autoscaling_profile" {
  type        = string
  description = "GKE cluster autoscaler profile: BALANCED (default) or OPTIMIZE_UTILIZATION, which removes underused nodes sooner and suits Spot pools that scale from zero. It only sets the profile: node auto-provisioning stays off."
  default     = "BALANCED"

  validation {
    condition     = contains(["BALANCED", "OPTIMIZE_UTILIZATION"], var.autoscaling_profile)
    error_message = "autoscaling_profile must be BALANCED or OPTIMIZE_UTILIZATION."
  }
}

variable "buildkit_node_pool" {
  type = object({
    enabled            = optional(bool, true)
    machine_type       = optional(string, "e2-standard-8")
    disk_size_gb       = optional(number, 200)
    max_nodes_per_zone = optional(number, 2)
  })
  description = "BuildKit pool for Image Builder (needs 4 CPU and 50Gi ephemeral storage); scales from zero."
  default     = {}
}

variable "cors_origins" {
  type        = list(string)
  description = "Origins allowed to GET/HEAD the buckets for the Code Viewer. Docs value is a wildcard; see README for GCS's exact-match caveat."
  default     = ["https://*.unionai.cloud"]
}

variable "data_cold_storage_class" {
  type        = string
  description = "Storage class that data_cold_storage_days moves objects to: NEARLINE (default), COLDLINE or ARCHIVE. Each bills a minimum storage duration (30, 90 and 365 days) even when data_retention_days deletes the object sooner."
  default     = "NEARLINE"

  validation {
    condition     = contains(["NEARLINE", "COLDLINE", "ARCHIVE"], var.data_cold_storage_class)
    error_message = "data_cold_storage_class must be one of NEARLINE, COLDLINE, ARCHIVE."
  }
}

variable "data_cold_storage_days" {
  type        = number
  description = "Move objects in the data bucket to data_cold_storage_class this many days after they were written, before data_retention_days deletes them. Default null: off (0 is also off). Must be less than data_retention_days when that is on."
  default     = null

  validation {
    condition     = var.data_cold_storage_days == null || try(var.data_cold_storage_days >= 0 && floor(var.data_cold_storage_days) == var.data_cold_storage_days, false)
    error_message = "data_cold_storage_days must be null or a whole number of days, 0 or more (0 or null: off)."
  }

  validation {
    condition     = coalesce(var.data_cold_storage_days, 0) == 0 || coalesce(var.data_retention_days, 0) == 0 || coalesce(var.data_cold_storage_days, 0) < coalesce(var.data_retention_days, 0)
    error_message = "data_cold_storage_days must be less than data_retention_days, or the objects are deleted before they move."
  }
}

variable "data_retention_days" {
  type        = number
  description = "Delete objects from the data bucket this many days after they were written: run metadata, inputs, outputs, code bundles and checkpoints, so older runs can no longer be inspected, resumed or re-run. Default 30. 0 or null keeps everything (no delete rule)."
  default     = 30

  validation {
    condition     = var.data_retention_days == null || try(var.data_retention_days >= 0 && floor(var.data_retention_days) == var.data_retention_days, false)
    error_message = "data_retention_days must be null or a whole number of days, 0 or more (0 or null: no delete rule)."
  }
}

variable "deletion_protection" {
  type        = bool
  description = "Protect the GKE cluster from deletion by Terraform. Set to false before terraform destroy."
  default     = true
}

variable "enable_dataplane_v2" {
  type        = bool
  description = "Create the cluster with Dataplane V2 (GKE's Cilium-based datapath), which enforces Kubernetes NetworkPolicy itself; the Calico addon is then off, as GKE rejects both together. Default true. Fixed when the cluster is created: changing it re-creates the cluster. False uses the legacy datapath with the Calico addon, so NetworkPolicy is still enforced."
  default     = true
}

variable "fast_registration_retention_days" {
  type        = number
  description = "Delete fast-registration objects after this many days (docs example: 7)."
  default     = 7
}

variable "gpu_node_pool" {
  type = object({
    enabled            = optional(bool, false)
    machine_type       = optional(string, "g2-standard-8")
    accelerator_type   = optional(string, "nvidia-l4")
    accelerator_count  = optional(number, 1)
    disk_size_gb       = optional(number, 200)
    max_nodes_per_zone = optional(number, 2)
    spot               = optional(bool, false)
  })
  description = "Optional GPU pool for task pods; scales from zero. The accelerator must exist in every zone used (see zones)."
  default     = {}
}

variable "gvisor_node_pool" {
  type = object({
    enabled            = optional(bool, false)
    machine_type       = optional(string, "c3d-standard-4")
    disk_size_gb       = optional(number, 50)
    max_nodes_per_zone = optional(number, 1)
  })
  description = "Optional GKE Sandbox (gVisor) pool named gvisor-pool for the agent factory's sealed pods, which name runtimeClassName gvisor; scales from zero. Always Spot, with no option. GKE taints it sandbox.gke.io/runtime=gvisor:NoSchedule itself. The boot disk is pd-balanced, so machine types that only offer Hyperdisk (c4, n4 and the like) are rejected."
  default     = {}

  validation {
    condition     = !can(regex("^(c4|c4a|c4d|n4|n4a|n4d|a4|a4x|x4)-", var.gvisor_node_pool.machine_type))
    error_message = "gvisor_node_pool.machine_type: this series offers only Hyperdisk, and the pool's boot disk is pd-balanced. Use a series with Persistent Disk, such as c3d, c3, n2 or e2."
  }
}

variable "kubernetes_version" {
  type        = string
  description = "GKE minimum control-plane minor version (one of the three most recent minors). The release channel may upgrade beyond it. Spot node graceful shutdown (spot_shutdown_grace_period) needs a control plane of at least 1.35.0-gke.1171000, so the default is 1.35; the version check here only sees the minor, so on 1.35 confirm that your channel offers a patch release at or above that build."
  default     = "1.35"

  validation {
    # GKE rejects the kubelet shutdown settings on an older control plane, which a plan cannot see; the minor version
    # is the part of the requirement this can check.
    condition = (
      var.spot_shutdown_grace_period == null ||
      !anytrue([
        # Not the system pool: it never gets the shutdown settings (main.tf, system_pool).
        var.worker_node_pool.enabled && var.worker_node_pool.spot,
        var.gpu_node_pool.enabled && var.gpu_node_pool.spot,
        # Always Spot, so the shutdown settings apply to them whenever they exist.
        var.gvisor_node_pool.enabled,
        var.microvm_node_pool.enabled,
      ]) ||
      var.kubernetes_version == "latest" ||
      try(tonumber(split(".", var.kubernetes_version)[1]) >= 35, false)
    )
    error_message = "Spot node graceful shutdown needs GKE 1.35.0-gke.1171000 or later: set kubernetes_version to 1.35 or newer, or set spot_shutdown_grace_period = null."
  }
}

variable "labels" {
  type        = map(string)
  description = "Extra labels, merged over the defaults (managed-by, stack). Keys and values must be lowercase."
  default     = {}
}

variable "master_authorized_networks" {
  type = list(object({
    cidr_block   = string
    display_name = string
  }))
  description = "CIDRs allowed to reach the Kubernetes API (the endpoint is public, nodes are private). Required (non-empty) unless allow_public_api_endpoint is true."
  default     = []

  validation {
    # An empty list on a public endpoint admits the whole internet to the API, so it has to be asked for.
    condition     = length(var.master_authorized_networks) > 0 || var.allow_public_api_endpoint
    error_message = "master_authorized_networks must list at least one CIDR, or set allow_public_api_endpoint = true to leave the public API endpoint open to any address."
  }
}

variable "master_ipv4_cidr_block" {
  type        = string
  description = "Unused /28 for the private GKE control plane peering."
  default     = "172.16.0.0/28"
}

variable "microvm_node_pool" {
  type = object({
    enabled            = optional(bool, false)
    machine_type       = optional(string, "n2-standard-4")
    disk_size_gb       = optional(number, 50)
    max_nodes_per_zone = optional(number, 1)
  })
  description = "Optional microVM (Kata Containers) pool named microvm-pool for the agent factory's sealed pods; scales from zero. Always Spot, with no option. Ubuntu nodes with nested virtualization, tainted sandbox.flyte.org/runtime=kata:NoSchedule. The helm root installs Kata on it when enabled. machine_type must be an Intel series that supports nested virtualization and Persistent Disk: n1, n2, c2, c3, m1, m2 or m3 (not E2, not AMD, not Arm)."
  default     = {}

  validation {
    # https://cloud.google.com/compute/docs/instances/nested-virtualization/overview: no E2, AMD or Arm VMs. The pattern
    # is the Intel series that also offer pd-balanced; n2d and c3d are AMD and do not match "n2-" and "c3-".
    condition     = can(regex("^(n1|n2|c2|c3|m1|m2|m3)-", var.microvm_node_pool.machine_type))
    error_message = "microvm_node_pool.machine_type must be an Intel series that supports nested virtualization and pd-balanced disks: n1, n2, c2, c3, m1, m2 or m3 (not E2, AMD such as n2d or c3d, or Arm)."
  }
}

variable "name" {
  type        = string
  description = "Prefix for every resource name: cluster, VPC, buckets, registry and service account. Max 23 characters so derived service account IDs stay within GCP's 30."
  default     = "union-dataplane"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,22}$", var.name))
    error_message = "name must be 1-23 characters: lowercase letters, digits and hyphens, starting with a letter."
  }

  validation {
    # The name prefixes the buckets, and Cloud Storage refuses bucket names that start with "goog" or contain "google".
    condition     = !startswith(var.name, "goog") && !strcontains(var.name, "google")
    error_message = "name must not start with \"goog\" or contain \"google\": Cloud Storage refuses bucket names like that."
  }
}

variable "namespace" {
  type        = string
  description = "Kubernetes namespace the Union Helm chart is installed into. Its union-system and union service accounts get Workload Identity here, and the helm root installs the chart into it (the namespace output)."
  default     = "union"
}

variable "nodes_cidr" {
  type        = string
  description = "Primary range of the node subnet. Docs default: /19."
  default     = "10.0.0.0/19"
}

variable "pods_cidr" {
  type        = string
  description = "Secondary range for pods. Caps node count: /19 with 32 pods/node = 128 nodes; use a /14 up front if you expect more than a few hundred nodes. Cannot be resized later without recreating node pools."
  default     = "10.0.32.0/19"
}

variable "project_id" {
  type        = string
  description = "GCP project ID that hosts the data plane."
}

variable "region" {
  type        = string
  description = "GCP region for all resources. No default: this repository hard-codes no region."
}

variable "regional" {
  type        = bool
  description = "Regional (the default) runs three control-plane replicas across the region's zones, and GKE's cluster management fee applies. False makes a zonal cluster: one control plane in the first zone, which GKE's free tier covers for one zonal cluster per billing account, with a 99.5% control-plane SLA (99.95% regional), and the Kubernetes API unavailable while the control plane is upgraded. Changing it re-creates the cluster."
  default     = true
}

variable "services_cidr" {
  type        = string
  description = "Secondary range for Kubernetes services. Docs default: /20."
  default     = "10.0.64.0/20"
}

variable "spot_shutdown_grace_period" {
  type = object({
    total_seconds         = optional(number, 120)
    critical_pods_seconds = optional(number, 15)
  })
  description = "GKE node graceful shutdown for pools with spot = true other than the system pool (which the GKE module cannot give it: gcp/README.md, Spot nodes and graceful shutdown): when Google preempts a Spot VM the kubelet gets total_seconds to stop pods, the last critical_pods_seconds of them reserved for critical pods. total_seconds must be 30 or 120; critical_pods_seconds 0-120 and below total_seconds, in whole seconds. Null leaves it unset (the only way to run on a control plane older than 1.35.0-gke.1171000). Changing it re-creates the nodes of the spot pools."
  default     = {}

  validation {
    # The conditional, not ||: Terraform evaluates both sides of ||, and the attribute of a null object is an error.
    condition     = var.spot_shutdown_grace_period == null ? true : contains([30, 120], var.spot_shutdown_grace_period.total_seconds)
    error_message = "spot_shutdown_grace_period.total_seconds must be 30 or 120 (GKE accepts 0, 30 or 120; 0 means off, which is null here)."
  }

  validation {
    condition = (
      var.spot_shutdown_grace_period == null ? true :
      floor(var.spot_shutdown_grace_period.critical_pods_seconds) == var.spot_shutdown_grace_period.critical_pods_seconds &&
      var.spot_shutdown_grace_period.critical_pods_seconds >= 0 &&
      var.spot_shutdown_grace_period.critical_pods_seconds < var.spot_shutdown_grace_period.total_seconds
    )
    error_message = "spot_shutdown_grace_period.critical_pods_seconds must be a whole number of seconds, at least 0 and less than total_seconds."
  }
}

variable "system_node_pool" {
  type = object({
    machine_type = optional(string, "e2-standard-4")
    node_count   = optional(number, 1)
    disk_size_gb = optional(number, 100)
    spot         = optional(bool, false)
  })
  description = "System pool for the operator, ingress proxy and executor. node_count is per zone; with the default three zones that is the three nodes the docs ask for. disk_size_gb is each node's boot disk (pd-standard, the module's default type; 100 is the module's default size). spot runs it on Spot VMs, which Google can reclaim at any time: everything on the pool restarts, including the operator, ingress proxy and executor."
  default     = {}

  validation {
    condition     = !can(regex("^(e2-(micro|small|medium)|f1-micro|g1-small)$", var.system_node_pool.machine_type))
    error_message = "system_node_pool.machine_type must not be a burstable (shared-core) type."
  }
}

variable "worker_node_pool" {
  type = object({
    enabled            = optional(bool, false)
    machine_type       = optional(string, "e2-standard-8")
    disk_size_gb       = optional(number, 100)
    max_nodes_per_zone = optional(number, 10)
    spot               = optional(bool, false)
  })
  description = "Optional autoscaled worker pool for task pods; scales from zero. Without it, tasks run on the system pool."
  default     = {}
}

variable "zones" {
  type        = list(string)
  description = "Zones for the cluster's nodes. Null uses the first three zones (the first one when regional is false) that a live lookup reports as UP in the region, so the set can change between plans; set this to pin it. When regional is false the first zone holds the control plane and the others only nodes."
  default     = null
}
