# NSX-T overlay segments on the T1, MAC discovery profile for workload segment

# ── Transport segment (192.168.2.0/24) — carries WireGuard tunnel via TGW ──

resource "nsxt_policy_segment" "transport" {
  display_name        = var.nsx_segment_transport
  connectivity_path   = nsxt_policy_tier1_gateway.l2ext.path
  transport_zone_path = data.nsxt_policy_transport_zone.overlay.path

  subnet {
    gateway_address = var.nsx_segment_transport_gw
  }
}

# ── Workload segment (192.168.10.0/24) — bridged with VXLAN ──

resource "nsxt_policy_segment" "workload" {
  display_name        = var.nsx_segment_workload
  connectivity_path   = nsxt_policy_tier1_gateway.l2ext.path
  transport_zone_path = data.nsxt_policy_transport_zone.overlay.path

  subnet {
    gateway_address = var.nsx_segment_workload_gw
  }
}

# ── MAC discovery profile: learning + unknown unicast flooding ──
# Required so NSX forwards frames with unknown (VPC) MACs

resource "nsxt_policy_mac_discovery_profile" "l2ext" {
  display_name                  = "l2ext-mac-profile"
  mac_change_enabled            = true
  mac_learning_enabled          = true
  unknown_unicast_flooding_enabled = true
}

# Bind profile to workload segment
resource "nsxt_policy_segment_discovery_profile_binding_map" "l2ext" {
  display_name             = "l2ext-binding"
  segment_path             = nsxt_policy_segment.workload.path
  mac_discovery_profile_path = nsxt_policy_mac_discovery_profile.l2ext.path
}
