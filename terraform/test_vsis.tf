# Test VSIs on Subnet A for validating the L2 bridge

resource "ibm_is_instance" "test_vsi_1" {
  name           = var.test_vsi_1_name
  vpc            = ibm_is_vpc.l2ext.id
  zone           = var.zone
  profile        = var.l2vpn_profile
  image          = data.ibm_is_image.ubuntu.id
  resource_group = data.ibm_resource_group.rg.id
  keys           = [ibm_is_ssh_key.l2ext.id]

  primary_network_attachment {
    name   = "primary"
    subnet = ibm_is_subnet.subnet_a.id
    security_groups = [ibm_is_security_group.l2ext.id]
  }
}

resource "ibm_is_instance" "test_vsi_2" {
  name           = var.test_vsi_2_name
  vpc            = ibm_is_vpc.l2ext.id
  zone           = var.zone
  profile        = var.l2vpn_profile
  image          = data.ibm_is_image.ubuntu.id
  resource_group = data.ibm_resource_group.rg.id
  keys           = [ibm_is_ssh_key.l2ext.id]

  primary_network_attachment {
    name   = "primary"
    subnet = ibm_is_subnet.subnet_a.id
    security_groups = [ibm_is_security_group.l2ext.id]
  }
}
