# Node Maintenance Hooks

Rolling Talos OS upgrades reboot each node. Workloads whose storage **cannot
reschedule** — for example CloudNativePG instances backed by Longhorn
`strict-local` volumes (1 replica, data pinned to the pod's node) — are stranded
if their pod is evicted to another node: the volume refuses to attach off the
replica's node. These hooks let a consumer evacuate such workloads *before* a
node is touched and verify recovery *before* the next node is upgraded.

The module provides the **mechanism** only. The evacuation **policy** (e.g. CNPG
switchover + instance rebuild) is supplied by the consumer as shell snippets; no
CNPG/Longhorn-specific logic lives in the module.

## Variables

| Variable | Type | Default | Purpose |
|---|---|---|---|
| `talos_upgrade_pre_node_command` | string | `""` | Shell snippet run **before** each node is upgraded. Non-zero exit aborts that node's upgrade. |
| `talos_upgrade_post_node_command` | string | `""` | Shell snippet run **after** each node is upgraded, Ready, and past the workload gate. Non-zero exit aborts the run. |
| `cluster_workload_healthcheck_command` | string | `""` | Shell snippet run after each node upgrade to gate on workload health before the next node. Retries up to `talosctl_retries`, then aborts. Empty disables the gate. |
| `talos_upgrade_drain` | bool | `null` | `null` omits `--drain` (keeps talosctl's default). `true`/`false` pass `--drain=<value>`. Requires a talosctl that supports `--drain` when set. |
| `talos_upgrade_drain_timeout` | string | `null` | Passed as `--drain-timeout` only when `talos_upgrade_drain` is set; `null` uses talosctl's default (5m). |

All defaults preserve the previous behavior: with empty commands and
`talos_upgrade_drain = null`, the rendered upgrade scripts are unchanged.

## Per-node execution order

For each node that actually needs upgrading:

```
pre-node hook → talosctl upgrade → wait node Ready → Talos health gate
              → workload health gate → post-node hook
```

Nodes already at the target version are skipped without running hooks.

## Hook environment

- `UPGRADE_NODE` — the node's **private IP** (the value the upgrade loop iterates).
  Resolve the Kubernetes node name from it inside your snippet if needed.
- `KUBECONFIG` — a cluster kubeconfig fetched **at runtime** via
  `talosctl kubeconfig` (against the primary control-plane node) with the server
  rewritten to the external API URL, mirroring the on-prem upgrade path. It is
  fetched lazily, only when a hook or gate is configured. This avoids a Terraform
  dependency cycle on the module's `kubeconfig` output.
- `TALOSCONFIG` is also available (the upgrade scripts already use it).

Commands are passed to the scripts as environment variables
(`NODE_PRE_UPGRADE_COMMAND`, `NODE_POST_UPGRADE_COMMAND`,
`WORKLOAD_HEALTHCHECK_COMMAND`) and executed with `bash -c`, so snippets
containing quotes/spaces run verbatim.

## Failure semantics and idempotency

- A failing **pre-node hook** aborts that node's upgrade (the node is not
  touched). Because the upgrade loop retries, the pre-hook **must be
  idempotent** — it can run more than once for the same node.
- A failing **workload gate** retries (bounded by `talosctl_retries`) and then
  aborts the run before proceeding to the next node.
- A failing **post-node hook** aborts the run.
- Empty commands are no-ops.

## The `--legacy` / `--drain` caveat

The hcloud upgrade path runs `talosctl upgrade --legacy`. talosctl's
**client-side** eviction drain (`--drain`) is bypassed under `--legacy`, and
older talosctl versions may not expose `--drain` at all. Therefore the
`talos_upgrade_drain` toggle alone is **not** a reliable way to keep
non-reschedulable pods on their node — the **pre-node hook** is the dependable
evacuation path. The drain flag is a secondary convenience for consumers whose
talosctl supports it and who drop `--legacy`; the `null` default omits the flag
entirely so older talosctl keeps working.

## Consumer example (policy lives outside the module)

Illustrative only — this is consumer-side policy, not module behavior:

```hcl
# Evacuate CNPG instances off the node before it is drained/upgraded.
talos_upgrade_pre_node_command = <<-EOT
  set -eu
  node=$(kubectl get nodes -o wide | awk -v ip="$UPGRADE_NODE" '$6==ip{print $1}')
  [ -n "$node" ] || exit 0
  # switchover any primary off this node, then destroy the instance so the
  # operator rebuilds it elsewhere via pg_basebackup (idempotent).
  # ... consumer-specific CNPG logic ...
EOT

# Gate on storage + database health before the next node.
cluster_workload_healthcheck_command = <<-EOT
  set -eu
  # ... wait for Longhorn volumes healthy and CNPG clusters ready ...
EOT
```

## Scope

These hooks cover the hcloud, bare-metal, and cluster-autoscaler upgrade paths
(`terraform_data.upgrade_control_plane`, `upgrade_worker`, `upgrade_bare_metal`,
`upgrade_cluster_autoscaler`). They do **not** apply to the on-prem worker
upgrade path (`upgrade_on_prem`), which drains via kubectl and hardcodes
`--drain=false`. They also do **not** cover server destroy/create (node
replacement): replacing a VM provisions a fresh disk, so a `strict-local` volume
on it is lost and must be rebuilt by the consumer. Node replacement remains a
separate, manually gated operation.
