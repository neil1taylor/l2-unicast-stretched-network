# ── IBM Cloud data sources ──

data "ibm_resource_group" "rg" {
  name = var.resource_group_name
}

data "ibm_is_image" "ubuntu" {
  name = var.l2vpn_image_name
}

data "ibm_tg_gateway" "tgw" {
  name = var.tgw_name
}

# ── NSX-T data sources ──

data "nsxt_policy_tier0_gateway" "t0" {
  display_name = var.nsx_t0_gateway
}

data "nsxt_policy_tier0_gateway_locale_service" "t0_sr" {
  gateway_path = data.nsxt_policy_tier0_gateway.t0.path
  display_name = var.nsx_t0_locale_service
}

data "nsxt_policy_edge_cluster" "edge" {
  # Discovered from T0 locale service — uses the same edge cluster
  id = regex("edgeClusters/([^/]+)", data.nsxt_policy_tier0_gateway_locale_service.t0_sr.edge_cluster_path)[0]
}

data "nsxt_policy_transport_zone" "overlay" {
  display_name = var.nsx_overlay_tz
}

# ── vSphere data sources ──

data "vsphere_datacenter" "dc" {
  # Auto-discover first datacenter
}

data "vsphere_datastore" "datastore" {
  name          = var.vmware_datastore
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_resource_pool" "pool" {
  name          = var.vmware_resource_pool
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_network" "transport_segment" {
  name          = var.nsx_segment_transport
  datacenter_id = data.vsphere_datacenter.dc.id

  depends_on = [nsxt_policy_segment.transport]
}

data "vsphere_network" "workload_segment" {
  name          = var.nsx_segment_workload
  datacenter_id = data.vsphere_datacenter.dc.id

  depends_on = [nsxt_policy_segment.workload]
}
