# L2 VPN VSI with primary VNI (IP spoofing), secondary VNI on Subnet A,
# reserved IPs for proxy-ARP, and metadata service for trusted profile auth

# ── Primary VNI on Subnet B (transit) ──

resource "ibm_is_virtual_network_interface" "l2vpn_primary" {
  name                      = "${var.l2vpn_vsi_name}-primary-vni"
  subnet                    = ibm_is_subnet.subnet_b.id
  security_groups           = [ibm_is_security_group.l2ext.id]
  allow_ip_spoofing         = true
  enable_infrastructure_nat = true
}

# ── L2 VPN VSI ──

resource "ibm_is_instance" "l2vpn" {
  name           = var.l2vpn_vsi_name
  vpc            = ibm_is_vpc.l2ext.id
  zone           = var.zone
  profile        = var.l2vpn_profile
  image          = data.ibm_is_image.ubuntu.id
  resource_group = data.ibm_resource_group.rg.id
  keys           = [ibm_is_ssh_key.l2ext.id]

  primary_network_attachment {
    name = "primary"
    virtual_network_interface {
      id = ibm_is_virtual_network_interface.l2vpn_primary.id
    }
  }

  metadata_service {
    enabled            = true
    protocol           = "http"
    response_hop_limit = 1
  }
}

# ── Secondary VNI on Subnet A (TEE+DROP target) ──

resource "ibm_is_virtual_network_interface" "l2vpn_secondary" {
  name                      = "l2ext-subnet-a-vni"
  subnet                    = ibm_is_subnet.subnet_a.id
  security_groups           = [ibm_is_security_group.l2ext.id]
  allow_ip_spoofing         = true
  enable_infrastructure_nat = true
}

resource "ibm_is_instance_network_attachment" "secondary" {
  instance = ibm_is_instance.l2vpn.id
  name     = "l2ext-subnet-a-attachment"

  virtual_network_interface {
    id = ibm_is_virtual_network_interface.l2vpn_secondary.id
  }
}

# ── Reserved IPs on Subnet A (fabric proxy-ARPs for these) ──

resource "ibm_is_subnet_reserved_ip" "vmware_ips" {
  for_each = var.reserved_ips

  subnet  = ibm_is_subnet.subnet_a.id
  name    = each.key
  address = each.value
}

# ── Bind reserved IPs to secondary VNI ──

resource "ibm_is_virtual_network_interface_ip" "vmware_ips" {
  for_each = var.reserved_ips

  virtual_network_interface = ibm_is_virtual_network_interface.l2vpn_secondary.id
  reserved_ip               = ibm_is_subnet_reserved_ip.vmware_ips[each.key].reserved_ip

  depends_on = [ibm_is_instance_network_attachment.secondary]
}
