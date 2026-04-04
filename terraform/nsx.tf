# NSX-T T1 gateway, locale service, firewall policy, and SNAT rules on T0

# ── T1 gateway connected to T0 ──

resource "nsxt_policy_tier1_gateway" "l2ext" {
  display_name = var.nsx_t1_gateway
  tier0_path   = data.nsxt_policy_tier0_gateway.t0.path
  failover_mode = "NON_PREEMPTIVE"

  route_advertisement_types = [
    "TIER1_CONNECTED",
    "TIER1_STATIC_ROUTES",
  ]

  locale_service {
    edge_cluster_path = data.nsxt_policy_edge_cluster.edge.path
  }
}

# ── T1 gateway firewall: allow-all ──

resource "nsxt_policy_gateway_policy" "l2ext_allow" {
  display_name = "${var.nsx_t1_gateway}-allow"
  category     = "LocalGatewayRules"

  rule {
    display_name       = "allow-all"
    action             = "ALLOW"
    source_groups      = []
    destination_groups = []
    services           = []
    scope              = [nsxt_policy_tier1_gateway.l2ext.path]
    sequence_number    = 1
  }
}

# ── SNAT rules on T0 for l2ext segments ──
# VMs on overlay segments need SNAT on T0 to reach BCR (no return route for overlay CIDRs)

locals {
  snat_segments = {
    transport = "192.168.2.0/24"
    workload  = "192.168.10.0/24"
  }

  # Build all 6 SNAT rules: 2 segments × 3 destinations (private-10, private-161, public)
  snat_rules = merge(
    {
      for seg_name, seg_cidr in local.snat_segments : "l2ext-${seg_name}-private-10-snat" => {
        source      = seg_cidr
        destination = "10.0.0.0/8"
        translated  = var.nsx_t0_private_uplink_ip
        scope_type  = "private"
        sequence    = 99
      }
    },
    {
      for seg_name, seg_cidr in local.snat_segments : "l2ext-${seg_name}-private-snat" => {
        source      = seg_cidr
        destination = "161.26.0.0/16"
        translated  = var.nsx_t0_private_uplink_ip
        scope_type  = "private"
        sequence    = 100
      }
    },
    {
      for seg_name, seg_cidr in local.snat_segments : "l2ext-${seg_name}-public-snat" => {
        source      = seg_cidr
        destination = null
        translated  = var.nsx_t0_public_snat_ip
        scope_type  = "public"
        sequence    = 101
      }
    },
  )
}

resource "nsxt_policy_nat_rule" "snat" {
  for_each = local.snat_rules

  display_name         = each.key
  gateway_path         = data.nsxt_policy_tier0_gateway.t0.path
  action               = "SNAT"
  source_networks      = [each.value.source]
  destination_networks = each.value.destination != null ? [each.value.destination] : null
  translated_networks  = [each.value.translated]
  enabled              = true
  logging              = false
  sequence_number      = each.value.sequence
}
