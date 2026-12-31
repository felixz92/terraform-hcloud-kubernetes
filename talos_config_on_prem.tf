locals {
  # Schema normalization for the untyped on_prem_worker_nodes variable:
  # defaults mirror the documented optional attributes.
  on_prem_worker_nodes = {
    for node in var.on_prem_worker_nodes : node.name => {
      name            = node.name
      ipv4_address    = node.ipv4_address
      installer_image = node.installer_image
      ipv6_address    = try(node.ipv6_address, null)
      labels          = try(node.labels, {})
      annotations     = try(node.annotations, {})
      taints          = try(node.taints, [])
      patches         = try(node.patches, [])
      wipe            = try(node.wipe, false)
    }
  }

  # Talos strategic merge appends lists. Appending an on-prem ResolverConfig or
  # KubeNodeConfig would keep the cloud defaults (Hetzner resolvers, cloud node
  # CIDR) alongside the on-prem values. Filter both kinds out of the common
  # base and rebuild them below so the substitution is deterministic.
  # VolumeConfig is filtered too: the common base's STATE/EPHEMERAL encryption
  # documents default to enabled, but on-prem nodes are installed manually and
  # their encryption state is fixed at install time — applying encryption over
  # an unencrypted volume bricks the node on the next reboot. Nodes that do
  # use encryption can supply VolumeConfig documents via patches. The Longhorn
  # UserVolumeConfig document is a different kind and is kept.
  on_prem_common_config_patches = [
    for patch in local.talos_common_config_patches : patch
    if !contains(["ResolverConfig", "KubeNodeConfig", "VolumeConfig"], try(patch.kind, ""))
  ]

  on_prem_talos_nameservers = [
    for ns in coalesce(var.on_prem_talos_nameservers, var.talos_nameservers) : ns
    if var.talos_ipv6_enabled || !strcontains(ns, ":")
  ]

  on_prem_resolver_config_patch = {
    apiVersion = "v1alpha1"
    kind       = "ResolverConfig"
    hostDNS    = local.talos_host_dns
    nameservers = [
      for ns in local.on_prem_talos_nameservers : {
        address = ns
      }
    ]
  }

  # Derive the target schematic from the installer URL. An empty fallback never
  # schematic-skips a node during upgrade, which is the safe direction.
  on_prem_worker_schematic_ids = {
    for name, node in local.on_prem_worker_nodes : name => try(
      regex("factory\\.talos\\.dev/(?:installer|installer-secureboot|metal-installer|metal-installer-secureboot)/(?P<id>[0-9a-f]+):", node.installer_image).id,
      ""
    )
  }

  on_prem_talos_config_patches = {
    for name, node in local.on_prem_worker_nodes : name => concat(
      [{
        apiVersion = "v1alpha1"
        kind       = "KubeNodeConfig"
        nodeIP = {
          validSubnets = [var.on_prem_network_node_ipv4_cidr]
        }
        labels      = node.labels
        annotations = node.annotations
      }],
      local.talos_legacy_kubelet_config_enabled ? [{
        machine = {
          kubelet = {
            extraConfig = merge(
              {
                systemReserved = {
                  cpu               = "100m"
                  memory            = "300Mi"
                  ephemeral-storage = "1Gi"
                }
                kubeReserved = {
                  cpu               = "100m"
                  memory            = "350Mi"
                  ephemeral-storage = "1Gi"
                }
                runtimeRequestTimeout = "4m0s"
                registerWithTaints    = node.taints
              },
              var.kubernetes_kubelet_extra_config
            )
          }
        }
      }] : [],
      local.talos_legacy_kubelet_config_enabled ? [] : [{
        apiVersion = "v1alpha1"
        kind       = "KubeletConfig"
        config = merge(
          {
            systemReserved = {
              cpu               = "100m"
              memory            = "300Mi"
              ephemeral-storage = "1Gi"
            }
            kubeReserved = {
              cpu               = "100m"
              memory            = "350Mi"
              ephemeral-storage = "1Gi"
            }
            runtimeRequestTimeout = "4m0s"
            registerWithTaints    = node.taints
          },
          var.kubernetes_kubelet_extra_config
        )
      }],
      [{
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        hostname   = node.name
        auto       = "off"
      }],
      # No diskSelector here: per-node patches supply it and merge after this
      # document, keeping both the installer and the disk selection.
      [{
        apiVersion = "v1alpha1"
        kind       = "UnattendedInstallConfig"
        installer = {
          image = node.installer_image
        }
        provisioning = {
          wipe = node.wipe
        }
      }]
    )
  }
}

data "talos_machine_configuration" "on_prem_worker" {
  for_each = local.on_prem_worker_nodes

  talos_version      = var.talos_version
  cluster_name       = var.cluster_name
  cluster_endpoint   = local.kube_api_url_external
  kubernetes_version = var.kubernetes_version
  machine_type       = "worker"
  machine_secrets    = talos_machine_secrets.this.machine_secrets
  docs               = false
  examples           = false

  config_patches = concat(
    [for patch in local.on_prem_common_config_patches : yamlencode(patch)],
    [yamlencode(local.on_prem_resolver_config_patch)],
    [for patch in local.on_prem_talos_config_patches[each.key] : yamlencode(patch)],
    [for patch in var.on_prem_worker_config_patches : yamlencode(patch)],
    [for patch in each.value.patches : yamlencode(patch)]
  )
}

resource "talos_machine_configuration_apply" "on_prem_worker" {
  for_each = local.on_prem_worker_nodes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.on_prem_worker[each.key].machine_configuration
  endpoint                    = each.value.ipv4_address
  node                        = each.value.ipv4_address
  apply_mode                  = var.talos_machine_configuration_apply_mode

  # No on_destroy reset: on-prem nodes are unmanaged laptops/PIs. Deliberately
  # absent from talos_machine_bootstrap/synchronize_manifests depends_on so a
  # powered-off node cannot block cluster bootstrap.

  depends_on = [
    terraform_data.upgrade_on_prem,
    terraform_data.upgrade_kubernetes,
    talos_machine_configuration_apply.control_plane,
    talos_machine_configuration_apply.worker,
    terraform_data.talos_staged_configuration_reboot_control_plane,
    terraform_data.talos_staged_configuration_reboot_worker
  ]
}

resource "terraform_data" "upgrade_on_prem" {
  count = length(local.on_prem_worker_nodes) > 0 ? 1 : 0

  triggers_replace = [
    var.talos_version,
    sha1(jsonencode([
      for name in sort(keys(local.on_prem_worker_nodes)) : local.on_prem_worker_nodes[name].installer_image
    ]))
  ]

  provisioner "local-exec" {
    when = create
    # Unlike the other upgrade resources, unreachable nodes are skipped with
    # exit 0; quiet = true would hide the loud per-node warnings and the
    # skipped-nodes summary on success.
    quiet = false
    command = local.cluster_initialized ? join("\n", [
      "set -eu",
      local.talosctl_commands,
      "printf '%s\\n' \"Start upgrading On-Prem Worker Nodes\"",
      "talos_wait_for_health",
      templatefile("${path.module}/templates/talos_upgrade_on_prem.sh.tftpl", {
        nodes = [
          for name in sort(keys(local.on_prem_worker_nodes)) : {
            name      = name
            ip        = local.on_prem_worker_nodes[name].ipv4_address
            image     = local.on_prem_worker_nodes[name].installer_image
            schematic = local.on_prem_worker_schematic_ids[name]
          }
        ]
        talos_version = var.talos_version
        reboot_mode   = var.talos_upgrade_reboot_mode
        kube_api_url  = local.kube_api_url_external
        cp_endpoint   = local.talos_primary_endpoint
      }),
      "printf '%s\\n' \"On-Prem Worker Nodes upgraded successfully\"",
    ]) : "printf '%s\\n' \"Cluster not initialized, skipping On-Prem Worker Node upgrade\""

    environment = {
      TALOSCONFIG = nonsensitive(data.talos_client_configuration.this.talos_config)
    }
  }

  depends_on = [
    data.external.talosctl_version_check,
    data.talos_machine_configuration.on_prem_worker,
    terraform_data.upgrade_worker,
    terraform_data.upgrade_bare_metal,
    terraform_data.upgrade_cluster_autoscaler
  ]
}