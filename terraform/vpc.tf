# VPC, address prefixes, and subnets

resource "ibm_is_vpc" "l2ext" {
  name           = var.vpc_name
  resource_group = data.ibm_resource_group.rg.id
}

resource "ibm_is_vpc_address_prefix" "workload" {
  name = "l2ext-workload"
  vpc  = ibm_is_vpc.l2ext.id
  zone = var.zone
  cidr = var.subnet_a_cidr
}

resource "ibm_is_vpc_address_prefix" "transit" {
  name = "l2ext-transit"
  vpc  = ibm_is_vpc.l2ext.id
  zone = var.zone
  cidr = var.subnet_b_cidr
}

resource "ibm_is_subnet" "subnet_a" {
  name            = var.subnet_a_name
  vpc             = ibm_is_vpc.l2ext.id
  zone            = var.zone
  ipv4_cidr_block = var.subnet_a_cidr
  resource_group  = data.ibm_resource_group.rg.id

  depends_on = [ibm_is_vpc_address_prefix.workload]
}

resource "ibm_is_subnet" "subnet_b" {
  name            = var.subnet_b_name
  vpc             = ibm_is_vpc.l2ext.id
  zone            = var.zone
  ipv4_cidr_block = var.subnet_b_cidr
  resource_group  = data.ibm_resource_group.rg.id

  depends_on = [ibm_is_vpc_address_prefix.transit]
}
