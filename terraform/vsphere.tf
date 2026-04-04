# VMware VMs: OVA template, L2 VPN Host (2 NICs), workload VMs (vm-a, vm-b)

# ── OVA template import ──
# The template is imported once; all VMs clone from it.
# NOTE: vsphere_virtual_machine with ovf_deploy creates a running VM, not a template.
# To use as a template, first deploy then mark as template via vsphere_virtual_machine.

resource "vsphere_virtual_machine" "template" {
  name             = "ubuntu-2204-template"
  datacenter_id    = data.vsphere_datacenter.dc.id
  datastore_id     = data.vsphere_datastore.datastore.id
  resource_pool_id = data.vsphere_resource_pool.pool.id

  ovf_deploy {
    remote_ovf_url = var.vmware_ova_url
  }

  network_interface {
    network_id = data.vsphere_network.workload_segment.id
  }

  lifecycle {
    ignore_changes = [
      # OVF import sets these; ignore drift after initial creation
      disk,
      guest_id,
      hardware_version,
    ]
  }
}

# ── L2 VPN Host (2 NICs: transport + workload) ──

resource "vsphere_virtual_machine" "l2vpn_host" {
  name             = var.vmware_l2vpn_host_name
  resource_pool_id = data.vsphere_resource_pool.pool.id
  datastore_id     = data.vsphere_datastore.datastore.id

  num_cpus = 2
  memory   = 4096

  clone {
    template_uuid = vsphere_virtual_machine.template.id
  }

  # NIC 1: transport segment (ens192) — management, WireGuard outer
  network_interface {
    network_id = data.vsphere_network.transport_segment.id
  }

  # NIC 2: workload segment (ens224) — bridged with vxlan0, unconfigured
  network_interface {
    network_id = data.vsphere_network.workload_segment.id
  }

  # Cloud-init via guestinfo
  extra_config = {
    "guestinfo.userdata"          = base64encode(templatefile("${path.module}/templates/l2vpn-host-userdata.yaml", {
      hostname        = var.vmware_l2vpn_host_name
      mgmt_ip         = var.vmware_l2vpn_host_ip
      subnet_b_cidr   = var.subnet_b_cidr
      ssh_public_key  = tls_private_key.ssh.public_key_openssh
    }))
    "guestinfo.userdata.encoding" = "base64"
    "guestinfo.metadata"          = base64encode(templatefile("${path.module}/templates/vm-metadata.yaml", {
      instance_id = var.vmware_l2vpn_host_name
      hostname    = var.vmware_l2vpn_host_name
    }))
    "guestinfo.metadata.encoding" = "base64"
  }
}

# ── Workload VMs (vm-a, vm-b) ──

locals {
  workload_vms = {
    (var.vmware_vm_a_name) = var.vmware_vm_a_ip
    (var.vmware_vm_b_name) = var.vmware_vm_b_ip
  }
}

resource "vsphere_virtual_machine" "workload" {
  for_each = local.workload_vms

  name             = each.key
  resource_pool_id = data.vsphere_resource_pool.pool.id
  datastore_id     = data.vsphere_datastore.datastore.id

  num_cpus = 2
  memory   = 4096

  clone {
    template_uuid = vsphere_virtual_machine.template.id
  }

  network_interface {
    network_id = data.vsphere_network.workload_segment.id
  }

  extra_config = {
    "guestinfo.userdata"          = base64encode(templatefile("${path.module}/templates/workload-vm-userdata.yaml", {
      hostname       = each.key
      vm_ip          = each.value
      ssh_public_key = tls_private_key.ssh.public_key_openssh
    }))
    "guestinfo.userdata.encoding" = "base64"
    "guestinfo.metadata"          = base64encode(templatefile("${path.module}/templates/vm-metadata.yaml", {
      instance_id = each.key
      hostname    = each.key
    }))
    "guestinfo.metadata.encoding" = "base64"
  }
}
