# Security group and rules for L2 VPN VSI

resource "ibm_is_security_group" "l2ext" {
  name           = var.sg_name
  vpc            = ibm_is_vpc.l2ext.id
  resource_group = data.ibm_resource_group.rg.id
}

# All protocols from VMware L2 VPN Host management IP
resource "ibm_is_security_group_rule" "vmware_host_icmp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "${var.vmware_l2vpn_host_ip}/32"
  icmp {}
}

resource "ibm_is_security_group_rule" "vmware_host_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "${var.vmware_l2vpn_host_ip}/32"
  tcp {}
}

resource "ibm_is_security_group_rule" "vmware_host_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "${var.vmware_l2vpn_host_ip}/32"
  udp {}
}

# All protocols from bridged traffic (192.168.10.0/24)
resource "ibm_is_security_group_rule" "bridged_icmp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.10.0/24"
  icmp {}
}

resource "ibm_is_security_group_rule" "bridged_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.10.0/24"
  tcp {}
}

resource "ibm_is_security_group_rule" "bridged_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.10.0/24"
  udp {}
}

# ICMP from anywhere (diagnostics)
resource "ibm_is_security_group_rule" "icmp_any" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "0.0.0.0/0"
  icmp {}
}

# TCP/UDP within VPC subnets
resource "ibm_is_security_group_rule" "subnet_a_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = var.subnet_a_cidr
  tcp {}
}

resource "ibm_is_security_group_rule" "subnet_b_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = var.subnet_b_cidr
  tcp {}
}

resource "ibm_is_security_group_rule" "subnet_a_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = var.subnet_a_cidr
  udp {}
}

resource "ibm_is_security_group_rule" "subnet_b_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = var.subnet_b_cidr
  udp {}
}

# All protocols from TGW-routed VMware traffic (10.0.0.0/8)
resource "ibm_is_security_group_rule" "tgw_icmp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "10.0.0.0/8"
  icmp {}
}

resource "ibm_is_security_group_rule" "tgw_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "10.0.0.0/8"
  tcp {}
}

resource "ibm_is_security_group_rule" "tgw_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "10.0.0.0/8"
  udp {}
}

# All protocols from VMware management subnet (WG outer transport)
resource "ibm_is_security_group_rule" "vmware_mgmt_icmp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.2.0/24"
  icmp {}
}

resource "ibm_is_security_group_rule" "vmware_mgmt_tcp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.2.0/24"
  tcp {}
}

resource "ibm_is_security_group_rule" "vmware_mgmt_udp" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "192.168.2.0/24"
  udp {}
}

# SSH from anywhere (management via VPN)
resource "ibm_is_security_group_rule" "ssh" {
  group     = ibm_is_security_group.l2ext.id
  direction = "inbound"
  remote    = "0.0.0.0/0"
  tcp {
    port_min = 22
    port_max = 22
  }
}
