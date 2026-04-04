# All values consumed by Ansible via gen-inventory.sh

# ── SSH ──

output "ssh_private_key" {
  value     = tls_private_key.ssh.private_key_pem
  sensitive = true
}

output "ssh_public_key" {
  value = tls_private_key.ssh.public_key_openssh
}

# ── VPC L2 VPN VSI ──

output "l2vpn_vsi_id" {
  value = ibm_is_instance.l2vpn.id
}

output "l2vpn_private_ip" {
  value = ibm_is_virtual_network_interface.l2vpn_primary.primary_ip[0].address
}

# ── Subnets ──

output "subnet_a_id" {
  value = ibm_is_subnet.subnet_a.id
}

output "subnet_b_id" {
  value = ibm_is_subnet.subnet_b.id
}

# ── IAM ──

output "trusted_profile_id" {
  value = ibm_iam_trusted_profile.route_daemon.id
}

# ── WireGuard keys ──

output "vpc_wg_private_key" {
  value     = wireguard_asymmetric_key.vpc.private_key
  sensitive = true
}

output "vpc_wg_public_key" {
  value = wireguard_asymmetric_key.vpc.public_key
}

output "vmw_wg_private_key" {
  value     = wireguard_asymmetric_key.vmware.private_key
  sensitive = true
}

output "vmw_wg_public_key" {
  value = wireguard_asymmetric_key.vmware.public_key
}

# ── Test VSIs ──

output "test_vsi_1_ip" {
  value = ibm_is_instance.test_vsi_1.primary_network_attachment[0].virtual_network_interface[0].primary_ip[0].address
}

output "test_vsi_2_ip" {
  value = ibm_is_instance.test_vsi_2.primary_network_attachment[0].virtual_network_interface[0].primary_ip[0].address
}

# ── VMware ──

output "vmware_l2vpn_host_ip" {
  value = var.vmware_l2vpn_host_ip
}

output "vmware_vm_a_ip" {
  value = var.vmware_vm_a_ip
}

output "vmware_vm_b_ip" {
  value = var.vmware_vm_b_ip
}

# ── Network params (passed through to Ansible) ──

output "region" {
  value = var.region
}

output "wg_port" {
  value = var.wg_port
}

output "wg_vpc_ip" {
  value = var.wg_vpc_ip
}

output "wg_vmw_ip" {
  value = var.wg_vmw_ip
}

output "wg_vpc_ip_plain" {
  value = var.wg_vpc_ip_plain
}

output "wg_vmw_ip_plain" {
  value = var.wg_vmw_ip_plain
}

output "wg_mtu" {
  value = var.wg_mtu
}

output "vxlan_vni" {
  value = var.vxlan_vni
}

output "vxlan_port" {
  value = var.vxlan_port
}

output "vxlan_mtu" {
  value = var.vxlan_mtu
}

output "underlay_mtu" {
  value = var.underlay_mtu
}

output "subnet_a_cidr" {
  value = var.subnet_a_cidr
}

output "subnet_b_cidr" {
  value = var.subnet_b_cidr
}
