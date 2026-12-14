# Union data plane on GCP (self-managed)

Terraform for a self-managed Union.ai data plane on GCP, in two roots applied in order: `infra/` builds the network,
the GKE cluster, the buckets, the registry and the Workload Identity service account; `helm/` installs the Union
`dataplane` chart into that cluster, reading everything it needs from the infra root's state. Standalone: nothing here
references another cloud folder.

Validated (fmt, validate, tflint, terraform test with mock providers, for both roots) but not yet applied live:
`terraform plan` against a real project and `apply` were not run, because there are no credentials.

## What it creates

`infra/`, through the Google Cloud APIs:

| File | What |
|---|---|
| `terraform.tf` | Terraform and provider pins. |
| `main.tf` | The base: API enablement; VPC and private subnet with pod and service secondary ranges, Private Google Access (`terraform-google-modules/network`); Cloud Router and Cloud NAT with dynamic port allocation (`terraform-google-modules/cloud-router`); private GKE cluster, regional by default, with Workload Identity (`terraform-google-modules/kubernetes-engine//modules/beta-private-cluster`) and its pools: `system` (3 non-burstable nodes, one per zone), optional `worker` and `gpu` pools, and `buildkit-pool`; every pool can run on Spot VMs, with node graceful shutdown (see Spot nodes). |
| `dataplane.tf` | Metadata bucket (versioned) and fast-registration bucket (7-day delete lifecycle), both with the Code Viewer CORS rule; Artifact Registry Docker repository; Google service account `<name>-system` with Workload Identity bindings for the `<namespace>/union-system` and `<namespace>/union` Kubernetes service accounts, bucket access (`objectAdmin`, `legacyBucketReader`, `bucketViewer`), Artifact Registry `writer` and self token creator; registry `reader` for the node service account. |
| `variables.tf`, `outputs.tf` | Inputs, and the outputs the helm root reads (including the `helm_values` YAML string). |

`helm/`, through the Kubernetes API:

| File | What |
|---|---|
| `terraform.tf` | Terraform and provider pins (`helm`, `kubernetes`; no cloud provider). |
| `main.tf` | The helm base: `data.terraform_remote_state.infra`, and the `kubernetes` and `helm` providers, which reach the cluster with `gke-gcloud-auth-plugin`; with the microVM pool, the `kata-deploy` release and the `kata-clh` RuntimeClass (Sandbox node pools). |
| `dataplane.tf` | `helm_release.dataplane`: the Union `dataplane` chart 2026.10.1 in the infra root's `namespace`, with two values layers: the infra root's `helm_values` (cluster name, buckets, service account, registry), then this root's GCP settings, built in Terraform from the infra state and the variables: GCS storage, the GKE Workload Identity annotation on the platform and task service accounts, GKE's GPU node labels, the chart's fluentbit off, and the org, control plane host and client ID. The keys were chosen after the chart's own `values.gcp.yaml`, which is not copied into this repository. `secrets.admin.create = false`: the chart reads the client secret from the `union-secret-auth` Secret you create (Apply, step 2). |
| `variables.tf`, `outputs.tf` | Inputs and outputs. |

Base modules: `terraform-google-modules/network/google` 18.3.1, `terraform-google-modules/cloud-router/google` 9.1.0
(the network module does not create a NAT) and `terraform-google-modules/kubernetes-engine/google//modules/beta-private-cluster`
47.0.0 (the beta variant, for GKE Sandbox: Upgrading). The GKE module declares the `kubernetes` provider for kube-system ConfigMaps (ip-masq-agent, kube-dns), but
each is behind an input this root leaves at its default, so it creates none: the infra root pins the provider for the
module and never configures it, and never talks to the Kubernetes API.

GPUs: GKE installs the NVIDIA driver (`gpu_driver_version = "DEFAULT"`) and runs the device plugin on GPU nodes itself,
so the helm root installs no device plugin, unlike aws and azure.

Requirements implemented, from the Union self-managed GCP docs: cluster, BuildKit pool, networking and IP capacity,
GCS, CORS, Artifact Registry, Workload Identity, deploy configuration, system pool sizing, private nodes, Cloud NAT
with dynamic port allocation, bucket versioning and TTL.

Logs: the persisted logs backend is GKE's default Cloud Logging. `infra/main.tf` sets neither `logging_service` nor
`logging_enabled_components`, so the module's defaults apply (Cloud Logging for Kubernetes, GKE's default system
and workload components), and the node service account the module creates has
`roles/container.defaultNodeServiceAccount`, which includes writing logs. The helm root turns the chart's own
fluentbit off for the same reason.

## Spot nodes

The system, worker and GPU pools each take `spot = true` (Spot VMs, the cheapest path; the default is on-demand). That
includes the system pool, which runs the operator, ingress proxy and executor: Google can reclaim a Spot VM at any
time, and the pods on it restart on another node when it does, so a preemption of a system node briefly takes the
data plane's control components down. Run the system pool on-demand if that matters to you.

On a pool with `spot = true`, `spot_shutdown_grace_period` sets GKE's node graceful shutdown: on preemption the
kubelet gets `total_seconds` to stop pods, of which the last `critical_pods_seconds` are for critical pods. The default
is 120 and 15. GKE accepts a total of 30 or 120 (0 means off, which is `null` here) and a critical-pods value from 0 to
120 that is below the total, both in whole seconds (a fractional value is rejected), and the validation enforces the same. It is only valid on Spot (or preemptible) pools, so
pools without `spot` get none of it, it needs a control plane at or above 1.35.0-gke.1171000, and changing it
re-creates the nodes of the spot pools. For that reason the default `kubernetes_version` is `1.35`; the validation on
`kubernetes_version` checks the minor only, and on an older control plane you set `spot_shutdown_grace_period = null`.
The module adds a kubelet block as soon as either key is set and defaults its `cpu_manager_policy` to `static`, which
would pin CPUs; `main.tf` passes `none`, GKE's own default, so nothing else changes.

**Not on the system pool.** The system pool never gets these settings, even with `spot = true`. The GKE module copies
the first pool's kubelet settings, but not its `spot` flag, into the default node pool it creates with the cluster and
then deletes, and GKE rejects the cluster: `Shutdown_grace_period_seconds or shutdown_grace_period_critical_pod_seconds
are only supported on spot/preemptable nodes`. A reclaimed system node therefore gets GKE's default shutdown handling;
the worker, GPU and sandbox pools, where tasks run, keep the grace period.

## Private cluster and admission webhooks

On a private GKE cluster the control plane reaches nodes only on ports 443 and 10250, so an admission webhook served by
a pod on another port (9443, for instance) times out. The shared `main.tf` sets the module's
`add_master_webhook_firewall_rules = true` and `firewall_inbound_ports = ["8443", "9443"]`, which creates one firewall
rule from the control plane's range to the nodes on those ports. A webhook on any other port needs its port added to
that list.

## Prerequisites

- Terraform 1.11 or newer (validated with 1.16.6).
- A billing-enabled project with the Cloud Resource Manager and Service Usage APIs already enabled (Terraform
  needs them to enable the rest), and permission to create the resources and grant IAM roles.
- Compute quota for the node pools in the region.
- Authentication: Application Default Credentials, e.g. `gcloud auth application-default login`
  (or `GOOGLE_APPLICATION_CREDENTIALS`, or workload identity federation). Credentials are never Terraform variables.
  The helm root uses the same credentials, through `gke-gcloud-auth-plugin --use_application_default_credentials`.
- For the helm apply only: `gke-gcloud-auth-plugin` on `PATH` (`gcloud components install gke-gcloud-auth-plugin`),
  and a route to the cluster API: the address you apply from must be in `master_authorized_networks`. The infra
  apply does not talk to the cluster.
- `kubectl`, for the Secret in Apply step 2.
- The data plane's Union client ID and secret: register the cluster with Union as in
  [Deploy the data plane](https://www.union.ai/docs/v2/union/deployment/selfmanaged/deploy.md)
  (`uctl selfserve provision-dataplane-resources`). Terraform does not create them, and Union does not store the
  secret.

## Apply

Two applies, infra then helm, with the Secret step between them. Copy the examples and fill in your own values first:
`project_id`, `region` and `master_authorized_networks` in [`../examples/gcp/infra/`](../examples/gcp/infra/),
the org, control plane host and client ID in [`../examples/gcp/helm/`](../examples/gcp/helm/).

1. The cloud resources:

   ```bash
   gcloud auth application-default login
   terraform -chdir=gcp/infra init && terraform -chdir=gcp/infra apply -var-file=../../examples/gcp/infra/basic.tfvars
   ```

2. The Union auth Secret, in the namespace the chart is installed into. Both keys hold the client secret (the chart
   reads `client_secret` and `app_secret`). It is created outside Terraform so the secret never reaches a state file:

   ```bash
   $(terraform -chdir=gcp/infra output -raw kubeconfig_command)
   NAMESPACE="$(terraform -chdir=gcp/infra output -raw namespace)"
   kubectl create namespace "$NAMESPACE"
   kubectl -n "$NAMESPACE" create secret generic union-secret-auth \
     --from-literal=client_secret="$UNION_CLIENT_SECRET" --from-literal=app_secret="$UNION_CLIENT_SECRET"
   ```

3. The chart:

   ```bash
   terraform -chdir=gcp/helm init && terraform -chdir=gcp/helm apply -var-file=../../examples/gcp/helm/basic.tfvars
   ```

The helm root reads the cluster, project, region, service account, namespace and chart values (buckets included)
from the infra state; nothing
is copied between the applies. Without the Secret the release waits out its 15-minute timeout with crashlooping pods:
the chart does not check for it.

`region` and `project_id` have no default. A second data plane in the same project needs a different `name`. A helm
plan before the infra apply fails with "No stored state was found".

## State and backends

Neither root commits a `backend` block; the choice is yours.

- **First run, nothing configured:** both roots use local state, and the helm root's default `infra_state` reads
  `../infra/terraform.tfstate`.
- **Remote state (recommended):** add a `backend.tf` to both roots, for example a `gcs` backend, and give the helm
  root the infra root's settings once, in its tfvars. This says where the state lives, like the backend block:

  ```hcl
  infra_state = { backend = "gcs", config = { bucket = "example-tfstate", prefix = "union-dataplane/gcp/infra" } }
  ```

The helm runner needs read access to the infra state: give it read-only access. Both states hold what Terraform
passes to the chart; keep them encrypted at rest with restricted access. Workspaces other than `default` are not
supported.

## Destroy

In reverse: helm first, then infra. Destroying infra first deletes the cluster under the release and leaves a helm
state that only `terraform -chdir=gcp/helm state rm` of everything clears.

```bash
terraform -chdir=gcp/helm  destroy -var-file=../../examples/gcp/helm/basic.tfvars
terraform -chdir=gcp/infra apply   -var-file=../../examples/gcp/infra/basic.tfvars -var deletion_protection=false
terraform -chdir=gcp/infra destroy -var-file=../../examples/gcp/infra/basic.tfvars -var deletion_protection=false
```

The cluster has `deletion_protection = true` by default, so turn it off with an apply before the destroy. The
namespace and the `union-secret-auth` Secret are not in Terraform; they go with the cluster.

## Inputs that matter

`infra/`:

| Variable | Meaning |
|---|---|
| `project_id`, `region` | Required. |
| `name` | Prefix for every resource (default `union-dataplane`, max 23 characters). Must not start with `goog` or contain `google`: Cloud Storage refuses bucket names like that. |
| `labels` | Extra labels merged over `managed-by` and `stack`. |
| `kubernetes_version` | Minimum control-plane minor (default `1.35`, the first with Spot node graceful shutdown; not checked against a live project, confirm it is among the three newest in your region and that its channel offers 1.35.0-gke.1171000 or later). |
| `master_ipv4_cidr_block` | Unused `/28` for the private control plane's peering (default `172.16.0.0/28`). |
| `nodes_cidr`, `pods_cidr`, `services_cidr` | Network ranges. `/19` pods with 32 pods per node is 128 nodes; choose a `/14` before the first apply if you expect more than a few hundred. |
| `system_node_pool`, `worker_node_pool`, `gpu_node_pool`, `buildkit_node_pool` | One object per pool; the last three carry `enabled`. Autoscaled pools scale from zero. Counts are per zone. The system, worker and GPU pools carry `spot` (default `false`; see Spot nodes). `system_node_pool.disk_size_gb` (default 100, the GKE module's own default) is each system node's boot disk. |
| `enable_dataplane_v2` | Default `true`: Dataplane V2, which enforces NetworkPolicy itself (the Calico addon is then off). Fixed when the cluster is created. `false` uses the legacy datapath with Calico (NetworkPolicy enforcement). |
| `autoscaling_profile` | `BALANCED` (default) or `OPTIMIZE_UTILIZATION`: the cluster autoscaler's profile. Node auto-provisioning stays off. |
| `gvisor_node_pool`, `microvm_node_pool` | Optional sandbox pools, off by default, always Spot, scaling from zero: `{ enabled, machine_type, disk_size_gb = 50, max_nodes_per_zone = 1 }`, with `c3d-standard-4` and `n2-standard-4` as the machine types. Sandbox node pools. |
| `spot_shutdown_grace_period` | Node graceful shutdown for every pool with `spot = true` except the system pool: `{ total_seconds = 120, critical_pods_seconds = 15 }` by default; `null` turns it off (Spot nodes). |
| `regional` | Default `true`: a regional cluster, three control-plane replicas, and GKE's cluster management fee applies. `false` makes a zonal cluster: one control plane in the first zone, free under GKE's free tier for one zonal cluster per billing account, a 99.5% control-plane SLA (99.95% regional), and the Kubernetes API unavailable while the control plane is upgraded. With it the default `zones` is one zone instead of three. Changing it re-creates the cluster. The system pool stays non-burstable either way (terraform-flyte accepts a shared-core `e2-medium` system pool on its zonal cheapest path; this repository does not). |
| `zones` | Defaults to the first three zones (the first one when `regional = false`) that a live lookup reports as UP in the region, so the set can change between plans; set `zones` to pin it, and when the GPU type is not offered in all of them. |
| `master_authorized_networks`, `allow_public_api_endpoint` | CIDRs allowed to reach the Kubernetes API (the endpoint is public, nodes are private). Required: an empty list is rejected unless `allow_public_api_endpoint = true`. Include the address the helm apply runs from. |
| `namespace` | Namespace of the chart (default `union`). The Workload Identity bindings are for its service accounts, and the helm root installs into it. |
| `cors_origins` | Default follows the docs' wildcard `https://*.unionai.cloud`; Cloud Storage may reject wildcard subdomains, in which case set `["https://<org>.hosted.unionai.cloud"]`. |
| `fast_registration_retention_days` | Days before fast-registration objects are deleted (default 7, the docs' example). |
| `data_retention_days` | Delete objects from the metadata bucket this many days after they were written (default 30; `0` or `null` keeps everything, no delete rule). See Data retention. |
| `data_cold_storage_days`, `data_cold_storage_class` | Optional, off by default (`null` or `0`): move objects to `NEARLINE` (default), `COLDLINE` or `ARCHIVE` this many days after they were written; must be less than `data_retention_days`. |
| `deletion_protection` | Default `true`; set `false` with an apply before destroying (Destroy). |

`helm/`:

| Variable | Meaning |
|---|---|
| `union_org_name` | Required. Union organization name (`global.ORG_NAME`). |
| `union_control_plane_host` | Required. Control plane hostname without scheme or port (`global.CONTROLPLANE_HOST`). Copy it from your Union console or the Union deploy documentation; it is not derived from the org name. |
| `union_client_id` | Required. The data plane's client ID (`global.AUTH_CLIENT_ID`). Its secret is the `union-secret-auth` Secret, not an input. |
| `infra_state` | Where the infra state is (State and backends). Default: `../infra/terraform.tfstate`. |

## Data retention

Deleting objects means the metadata bucket's run metadata, inputs and outputs, code bundles, checkpoints and run history older than the age are gone: those runs can no longer be inspected, resumed or re-run. Once the 7-day noncurrent window and the GCS soft-delete period have passed, the data cannot be recovered. `data_retention_days` (default 30) puts a Delete lifecycle rule on the metadata bucket, and, because the bucket is versioned, a second Delete rule for noncurrent versions so the delete frees storage: 7 days after an object becomes noncurrent (a fixed window, long enough to recover an accidental overwrite), not `data_retention_days` again. Data is removed at the age, and the last version of each object lingers up to 7 more days as a noncurrent version. GCS also keeps deleted objects for its default soft-delete period (7 days) before removing them for good. `0` or `null` creates no rule and keeps everything. The fast-registration bucket keeps its own `fast_registration_retention_days` rule and gets no new one.

The rule applies to objects already in the bucket, not only to new ones. The first `terraform apply` after you upgrade to a version that has this variable, left at the default, deletes everything written more than 30 days ago as soon as the storage service next runs its lifecycle job, with no confirmation. To keep existing data, set `data_retention_days` to `0`, `null` or an age longer than your oldest data before that apply.

`data_cold_storage_days` (off by default) moves objects to `data_cold_storage_class` before the delete rule fires. Each class bills a minimum storage duration (30 days for `NEARLINE`, 90 for `COLDLINE`, 365 for `ARCHIVE`), so an object deleted sooner is still charged for the rest of it (early deletion charge).

The UI still lists runs whose data has been deleted, and opening their inputs or outputs fails. Cached task outputs older than the age are deleted too, so a later run that hits such a cache entry can fail: turn caching off or bump the cache version for long-lived caches, or raise the age.

The Terraform state backend bucket is yours (this repository creates none) and never gets a rule.

## Outputs

`infra/`: `artifact_registry_path`, `artifact_registry_repository`, `bucket_name` (metadata),
`cluster_ca_certificate`, `cluster_endpoint` (an IP address, no scheme), `cluster_name`, `fast_registration_bucket`,
`helm_values`, `kubeconfig_command`, `namespace`, `node_service_account_email`, `project_id`, `region`,
`sandbox_runtimes`, `service_account_email`. The helm root reads `cluster_endpoint`, `cluster_ca_certificate`, `helm_values`,
`namespace`, `project_id`, `region`, `sandbox_runtimes` and `service_account_email` from the state; `helm_values` carries `global.CLUSTER_NAME` as the
GKE cluster name, the buckets, project, region, service account and registry, and no Union org settings.

`helm/`: `chart_version`, `namespace`, `sandbox_runtime_classes`.

## Add-ons

None. The Tailscale and MCP add-ons are terraform-flyte's: the data plane serves no endpoint of its own, and Union
hosts its own MCP.

## Upgrading

Moving to this version from one that used the non-beta GKE module (`.../modules/private-cluster`) is **a rebuild**:
`infra/main.tf` now calls `.../modules/beta-private-cluster` at the same version (`47.0.0`), which is the only variant
with the GKE Sandbox node pool setting, and its resources have different addresses in the state. Destroy, then apply
(Destroy, then Apply); there are no `moved` blocks. Dataplane V2 (`enable_dataplane_v2`) is also fixed at cluster
creation, so an existing cluster cannot gain it without being re-created.

## Sandbox node pools

Two optional node pools run sealed workloads (for example an agent factory's sub-agents) as pods of their own, with no secrets, with egress
denied by a NetworkPolicy (NetworkPolicy enforcement, below) and with a stronger boundary than a container's: a
user-space kernel (gVisor) or a virtual machine (Kata Containers). Both are off by default, scale from zero, and are
**always Spot**: there is no option, because they only run short, retried work, and an idle pool costs nothing.

| | `gvisor_node_pool` | `microvm_node_pool` |
| --- | --- | --- |
| Pool name | `gvisor-pool` | `microvm-pool` |
| Defaults | `c3d-standard-4`, 50 GB, `max_nodes_per_zone = 1` | `n2-standard-4`, 50 GB, `max_nodes_per_zone = 1` |
| Boundary | gVisor, GKE Sandbox | Kata Containers on Cloud Hypervisor, installed by `helm/` |
| Node image | `COS_CONTAINERD` (GKE Sandbox needs it) | `UBUNTU_CONTAINERD` |
| Taint | `sandbox.gke.io/runtime=gvisor:NoSchedule`, set by GKE | `sandbox.flyte.org/runtime=kata:NoSchedule`, set by this root (with the same label) |
| RuntimeClass | `gvisor`, created by GKE | `kata-clh`, created by `helm/` |
| Pod asks for | `runtimeClassName: gvisor` | `runtimeClassName: kata-clh` |

**How a pod lands on a pool.** Both RuntimeClasses carry a `scheduling` block, so a pod that names one gets the pool's
node selector and toleration added and needs none of its own: GKE's `gvisor` RuntimeClass does it for GKE's taint ("GKE
automatically applies a node affinity and a toleration to the Pod", [GKE Sandbox how-to](https://cloud.google.com/kubernetes-engine/docs/how-to/sandbox-pods)),
and the `kata-clh` one that `helm/` creates carries this root's. This root puts no taint of its own on `gvisor-pool`: GKE's
is the only one, and a second would only drift from it. A pod that does not name a RuntimeClass never lands on either
pool, so ordinary tasks cannot reach them by accident. Pods in the pools are Spot pods: expect the node to be reclaimed
(Spot nodes), and have the caller retry.

```yaml
spec:
  runtimeClassName: gvisor   # or: kata-clh
  automountServiceAccountToken: false
  containers:
    - name: sealed
      image: <your image>
      resources:
        limits: { cpu: "1", memory: 2Gi }   # gVisor enforces limits only when every container sets them
```

`helm/` outputs `sandbox_runtime_classes` (`{ gvisor = "gvisor", microvm = "kata-clh" }`, null for a pool that does not
exist) so a consumer can read the names instead of hard-coding them.

**What `helm/` installs for the microVM pool.** When `infra/`'s `sandbox_runtimes` output says the pool exists,
`helm/main.tf` installs the upstream [`kata-deploy` chart](https://github.com/kata-containers/kata-containers/tree/4.4.0/tools/packaging/kata-deploy/helm-chart/kata-deploy)
(`oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy`, version `4.4.0`, the [release of
2026-11-17](https://github.com/kata-containers/kata-containers/releases/tag/4.4.0)) into `kube-system`, and a
`RuntimeClass` named `kata-clh`. The chart runs as a DaemonSet (its default install Jobs run only at install, and this pool
scales from zero), restricted to the pool by node selector and toleration, with one shim, Cloud Hypervisor on Kata's Rust runtime (`clh-runtime-rs`, handler `kata-clh-runtime-rs`).
The chart's own RuntimeClass is switched off: its `scheduling` block can carry a node selector but no toleration, and
the pool is tainted. The replacement is a `kubernetes_manifest` (the `kubernetes_runtime_class_v1` resource has no
`scheduling` or `overhead` argument), with the chart's own pod overhead for Cloud Hypervisor (250m CPU, 130Mi). It selects only on
the pool's label `sandbox.flyte.org/runtime=kata`, not on the `katacontainers.io/kata-runtime=true` label the chart's
RuntimeClass uses: kata-deploy sets that one only on a running node, so the autoscaler, which reads labels from the
pool's template, would never scale a pool at zero up for it (this happened in a live test).
A pod that reaches a fresh node before kata-deploy has installed the shim waits in `ContainerCreating` while the kubelet
retries, then starts.

**Why Cloud Hypervisor, and not QEMU or Firecracker.** Cloud Hypervisor is the VMM GKE's own `microvm` sandbox type
runs (`kata-clh`), so a pod sees the same kind of boundary it would on GKE's native type, and the switch later changes
nothing a task depends on. It runs on Kata's Rust runtime, `runtime-rs`, because the kata-deploy 4.4.0 chart marks the
Go runtime deprecated: still supported, no new features. Firecracker (`kata-fc`) is not used:

- it does no filesystem sharing, so every container image has to reach the guest as a block device, through
  containerd's `devmapper` snapshotter on a thin pool ([Kata with Firecracker](https://github.com/kata-containers/kata-containers/blob/4.4.0/docs/how-to/how-to-use-kata-containers-with-firecracker.md))
  that kata-deploy does not set up (the chart's own `try-kata-fc.values.yaml` says so) and GKE's node images do not have;
- its CRI support is partial: what a pod gets through a shared filesystem (ConfigMap, Secret and `emptyDir` volumes
  updated in place) has no path into a Firecracker guest;
- `kata-fc` exists only on the deprecated Go runtime.

QEMU would work too, but it is a larger VMM with a larger per-pod overhead (320Mi against 130Mi) and is not what GKE's
type runs.

**Follow-up: GKE's native microVM sandbox.** GKE has its own `microvm` sandbox type (RuntimeClass `microvm`), managed by
GKE like gVisor, with no installer on the nodes. `terraform-google-modules/kubernetes-engine` 47.0.0 can set only the
`gvisor` sandbox type, so this root installs Kata itself. Once the module can set `microvm`, the pool should switch to
it and `helm/` should stop installing kata-deploy; the `kata-clh` name does not collide with `microvm`, so both can exist
during the move.

**Restrictions that are encoded.**

- gVisor needs `COS_CONTAINERD` and a Standard cluster with at least one non-sandbox node pool holding a node; the
  system pool is that, and `system_node_pool.node_count` must stay at 1 or more ([GKE Sandbox restrictions](https://cloud.google.com/kubernetes-engine/docs/concepts/sandbox-pods)).
- Both pools' boot disks are `pd-balanced`, not the module's default `pd-standard`: C3D does not offer `pd-standard`,
  and the newer series (C4, N4, C4D, C4A, N4D, N4A, A4, X4) offer only Hyperdisk, so `gvisor_node_pool.machine_type` in
  those is rejected with a message. `microvm_node_pool.machine_type` is limited to the Intel series that support nested
  virtualization and `pd-balanced`: `n1`, `n2`, `c2`, `c3`, `m1`, `m2`, `m3`. E2, AMD (`n2d`, `c3d`) and Arm VMs cannot
  use nested virtualization ([nested virtualization](https://cloud.google.com/compute/docs/instances/nested-virtualization/overview);
  N4D is the one AMD exception and is Hyperdisk-only, so it is out here as well).
- microVM nodes are Ubuntu because Kata's installer writes into the host's containerd configuration and installs the
  runtime under the host's filesystem, and COS's root filesystem is read-only.
- No GPUs or TPUs in either pool, and none of them host-network, privileged or `port-forward` workloads (the GKE
  Sandbox restrictions page lists them). Container-level memory metrics do not exist for sandboxed pods.
- The Spot graceful-shutdown settings (`spot_shutdown_grace_period`) apply to both pools like any Spot pool; the
  documentation names no incompatibility with GKE Sandbox or nested virtualization, and GKE accepted them on both pools
  in a live apply (pods then ran on both). A reclaim of a sandbox node has not been observed.
- A sandboxed pod can still reach the node's metadata server: with Workload Identity on, add a NetworkPolicy that
  denies egress to `169.254.169.254/32`, or a default-deny egress policy (NetworkPolicy enforcement, below), so the pod
  cannot fetch the credentials of the Kubernetes service account it runs as.

**Not used: the Agent Sandbox addon.** GKE has an `agent_sandbox_config` cluster addon (the module's
`agent_sandbox_enabled`). It is a managed controller for stateful, singleton sandbox pods with their own API objects.
The factory already creates its sealed pods itself, one per child action, so this stack gives it only the isolation
boundary and the capacity (the two pools) and leaves the lifecycle to the factory.

**Cost.** Idle at zero nodes, a pool costs **$0**. One node for a month (730 hours, us-central1, prices as of 2026-12
from [Spot VM pricing](https://cloud.google.com/spot-vms/pricing) and [disk pricing](https://cloud.google.com/compute/disks-image-pricing),
Spot prices change up to once a day), with its 50 GB `pd-balanced` disk at $0.10/GB-month and a Cloud NAT VM at
$0.0014/h ([Cloud NAT pricing](https://cloud.google.com/nat/pricing)):

| Pool | Spot rate | Node, 730 h | Disk, 50 GB | NAT VM | One node, a month | Per hour while running |
| --- | --- | --- | --- | --- | --- | --- |
| `gvisor-pool`, `c3d-standard-4` | $0.045776/h | $33.42 | $5.00 | $1.02 | **$39.44** | $0.0540 |
| `microvm-pool`, `n2-standard-4` | $0.116512/h | $85.05 | $5.00 | $1.02 | **$91.08** | $0.1248 |

## NetworkPolicy enforcement (Dataplane V2)

`enable_dataplane_v2` (default `true`) creates the cluster with Dataplane V2, GKE's Cilium-based datapath
(`datapath_provider = "ADVANCED_DATAPATH"`), which enforces Kubernetes NetworkPolicy itself. The Calico addon is then
off, because GKE rejects both together. Sealed pods depend on this: a pod that cannot be given secrets
is only isolated if a NetworkPolicy can really deny its egress. It is fixed when the cluster is created: changing it
re-creates the cluster. With `false` the cluster keeps the legacy datapath and turns the Calico addon on instead, so
NetworkPolicy is still enforced.
`autoscaling_profile` is a separate cluster setting (`BALANCED`, or `OPTIMIZE_UTILIZATION` to remove underused Spot
nodes sooner); it does not turn node auto-provisioning on.

**Check that it is enforced.** Run this once after the apply, with `kubectl` pointed at the cluster (Apply, step 2). It
needs a node that can run a pod, which on a worker pool that scales from zero takes a minute.

```bash
kubectl create namespace netpol-check

# 1. Allowed: no policy yet, so the pod reaches the internet.
kubectl -n netpol-check run probe --image=busybox:1.37 --restart=Never --command -- sleep 3600
kubectl -n netpol-check wait --for=condition=Ready pod/probe --timeout=300s
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com && echo "egress allowed (expected)"

# 2. Deny all egress from every pod in the namespace.
kubectl -n netpol-check apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-egress
spec:
  podSelector: {}
  policyTypes: [Egress]
YAML
sleep 5
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com || echo "egress denied (expected)"

# 3. The DNS-allow variant: names resolve again, but a connection to the internet is still denied.
kubectl -n netpol-check apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-dns-egress
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
YAML
sleep 5
kubectl -n netpol-check exec probe -- nslookup example.com && echo "DNS allowed (expected)"
kubectl -n netpol-check exec probe -- wget -q -O /dev/null -T 5 https://example.com || echo "egress still denied (expected)"

# Clean up.
kubectl delete namespace netpol-check
```

Step 1 prints `egress allowed (expected)`; steps 2 and 3 print the `denied` lines. If step 2 still succeeds the policy is
not enforced: confirm the cluster is a Dataplane V2 one with
`gcloud container clusters describe <name> --format='value(networkConfig.datapathProvider)'` (`ADVANCED_DATAPATH`).
A sealed pod usually also needs egress to an endpoint it reports to, which a real policy has to allow by address.

## Not covered, and why

- **Artifact Registry cleanup policy**: the docs give no retention values apart from the 7-day fast-registration
  example; the metadata bucket's own age is `data_retention_days` (Data retention).
- **Monitoring node pool and pool-aware pod tuning**: described as optional tuning, with no machine types given.
- **Per-prefix conditional project binding**: per-bucket grants are used, the docs' alternative.
- **NodeLocal DNS Cache, CoreDNS scaling, vCPU quota requests, executor limits**: cluster, Helm or console tasks.
- **Secret Manager access**: belongs to the BYOC (UI-driven) install, not the self-managed one.
- **The rest of the chart's GCP overlay** (`values.gcp.yaml`): Cloud Console task-log links, Cloud Logging as the
  operator's persisted-log source (it needs `roles/logging.viewer`, which the infra root does not grant), and the Secret
  Manager identity. Add them to `local.dataplane_values` in `helm/dataplane.tf` if you need them.
- **The Union auth Secret**: created by you (Apply, step 2), so the client secret is in no Terraform state.

## Changed from union-dataplane-tf

Dropped from `union-dataplane-tf/gcp`, with the reason:

- `single_bucket`, `bucket_prefix`: two buckets with random-suffixed names (CONVENTIONS section 3) replace them.
- `gsa_name`, `artifact_registry_repository`, `cluster_name`: all derive from `name`.
- `release_channel`: fixed to `REGULAR`.
- `system_machine_type`, `system_nodes_per_zone`, `worker_pool_enabled`, `worker_machine_type`,
  `worker_max_nodes_per_zone`, `worker_spot`: folded into the `system_node_pool` and `worker_node_pool` objects.
- Output `metadata_bucket`: now `bucket_name`.
- The node service account's four project roles: the GKE module grants them to the account it creates.
- The node service account's registry access is still scoped to the repository, not project-wide
  (`grant_registry_access` is left off).

## Conservative readings

- **Token creator** is granted on the service account itself, not project-wide; `signBlob` on itself is what Image
  Builder needs.
- **Bucket reader roles**: the procedure says `legacyBucketReader`, the pitfalls section `bucketViewer`; both are granted.
- **Private cluster**: nodes are private; the API endpoint stays public, restrict it with `master_authorized_networks` (required; empty only with `allow_public_api_endpoint = true`).
- **`name` is also used for the service account ID** (`<name>-system`), hence the 23-character limit.
- **`global.UNION_CONTROL_PLANE_HOST`** is not set: the chart 2026.10.1 marks it a deprecated alias of
  `global.CONTROLPLANE_HOST`, which is set.

## Differences from the sibling repo

The sibling `terraform-flyte/gcp` deploys open-source Flyte on the same base, with the same two roots:
`infra/main.tf` and `helm/main.tf` are byte-identical, and so is `tests/base.tftest.hcl`.

### infra

Here and not there:

- `dataplane.tf`, `tests/dataplane.tftest.hcl`: the dataplane product layer and its tests.
- Variables `cors_origins`, `fast_registration_retention_days` and `namespace`: the Code Viewer's CORS rule, the
  fast-registration bucket's lifecycle and the chart's namespace.
- Outputs `artifact_registry_path`, `artifact_registry_repository`, `fast_registration_bucket`, `helm_values`,
  `namespace` and `service_account_email`: what the Union chart reads.

Same name, different meaning or default:

- `bucket_name`: here the metadata bucket; there Flyte's data bucket.
- `buildkit_node_pool`: enabled by default here (Image Builder uses it); there it is off and nothing in Flyte uses it.
- `deletion_protection`: here only the cluster; there the cluster and the Cloud SQL instance.
- `name`: defaults to `union-dataplane` here, at most 23 characters; `flyte` there, at most 22 and not ending in a
  hyphen (CONVENTIONS section 3).

### helm

Here and not there:

- `dataplane.tf`, `tests/dataplane.tftest.hcl`: the Union chart release and its tests.
- `tests/fixtures/basic.json`, `tests/fixtures/gpu.json`: the infra outputs of each dataplane scenario.
- Variables `union_client_id`, `union_control_plane_host` and `union_org_name`.
- Outputs `chart_version` and `namespace`.

Same name, different meaning or default:

- None.

The sibling's own extras are listed in its README (`flyte.tf`, `exposure.tf`, `oauth.tf`, `factory_bucket.tf`, the
Cloud SQL database, the front door and the add-ons).
