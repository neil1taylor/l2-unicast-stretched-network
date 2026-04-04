# Custom routing table on Subnet A: 0.0.0.0/0 → L2 VPN VSI
# Forces all egress from Subnet A workload VSIs through the L2 VPN bridge

resource "ibm_is_vpc_routing_table" "egress" {
  vpc                          = ibm_is_vpc.l2ext.id
  name                         = "l2ext-egress-rt"
  route_direct_link_ingress    = false
  route_transit_gateway_ingress = false
  route_vpc_zone_ingress       = false
}

resource "ibm_is_subnet_routing_table_attachment" "subnet_a" {
  subnet        = ibm_is_subnet.subnet_a.id
  routing_table = ibm_is_vpc_routing_table.egress.routing_table
}

resource "ibm_is_vpc_routing_table_route" "egress_via_l2vpn" {
  vpc           = ibm_is_vpc.l2ext.id
  routing_table = ibm_is_vpc_routing_table.egress.routing_table
  zone          = var.zone
  name          = "l2ext-egress-via-l2vpn"
  destination   = "0.0.0.0/0"
  next_hop      = ibm_is_virtual_network_interface.l2vpn_primary.primary_ip[0].address
  action        = "deliver"
}
