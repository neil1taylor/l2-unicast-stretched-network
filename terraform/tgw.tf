# Transit Gateway connection with prefix filters
# TGW itself is pre-existing — only the VPC connection is managed

resource "ibm_tg_connection" "vpc" {
  gateway      = data.ibm_tg_gateway.tgw.id
  name         = var.vpc_name
  network_type = "vpc"
  network_id   = ibm_is_vpc.l2ext.crn
}

# Default prefix filter: deny all
resource "ibm_tg_connection_prefix_filter" "deny_default" {
  gateway       = data.ibm_tg_gateway.tgw.id
  connection_id = ibm_tg_connection.vpc.connection_id
  action        = "deny"
  prefix        = "0.0.0.0/0"
  le            = 32
}

# Explicit permit for Subnet B only (transit — non-overlapping)
resource "ibm_tg_connection_prefix_filter" "permit_subnet_b" {
  gateway       = data.ibm_tg_gateway.tgw.id
  connection_id = ibm_tg_connection.vpc.connection_id
  action        = "permit"
  prefix        = var.subnet_b_cidr
  before        = ibm_tg_connection_prefix_filter.deny_default.filter_id
}
