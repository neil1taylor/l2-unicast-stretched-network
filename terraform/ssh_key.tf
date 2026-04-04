# Generate SSH key pair and upload to IBM Cloud

resource "tls_private_key" "ssh" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "ibm_is_ssh_key" "l2ext" {
  name           = "l2ext-key"
  resource_group = data.ibm_resource_group.rg.id
  public_key     = tls_private_key.ssh.public_key_openssh
}
