#!/usr/bin/env bash
# Generate Ansible inventory and group_vars from Terraform outputs.
# Run after: terraform apply
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${SCRIPT_DIR}/terraform"
ANSIBLE_DIR="${SCRIPT_DIR}/ansible"

# Extract Terraform outputs
tf_out() {
  terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null
}

tf_out_sensitive() {
  terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null
}

# Read all outputs
L2VPN_IP=$(tf_out l2vpn_private_ip)
SUBNET_A_ID=$(tf_out subnet_a_id)
TRUSTED_PROFILE_ID=$(tf_out trusted_profile_id)
REGION=$(tf_out region)

VPC_WG_PUBKEY=$(tf_out vpc_wg_public_key)
VMW_WG_PUBKEY=$(tf_out vmw_wg_public_key)

WG_PORT=$(tf_out wg_port)
WG_VPC_IP=$(tf_out wg_vpc_ip)
WG_VMW_IP=$(tf_out wg_vmw_ip)
WG_VPC_IP_PLAIN=$(tf_out wg_vpc_ip_plain)
WG_VMW_IP_PLAIN=$(tf_out wg_vmw_ip_plain)
WG_MTU=$(tf_out wg_mtu)
VXLAN_VNI=$(tf_out vxlan_vni)
VXLAN_PORT=$(tf_out vxlan_port)
VXLAN_MTU=$(tf_out vxlan_mtu)
UNDERLAY_MTU=$(tf_out underlay_mtu)

SUBNET_A_CIDR=$(tf_out subnet_a_cidr)
SUBNET_B_CIDR=$(tf_out subnet_b_cidr)

VMW_HOST_IP=$(tf_out vmware_l2vpn_host_ip)
VM_A_IP=$(tf_out vmware_vm_a_ip)
VM_B_IP=$(tf_out vmware_vm_b_ip)

TEST_VSI_1_IP=$(tf_out test_vsi_1_ip)
TEST_VSI_2_IP=$(tf_out test_vsi_2_ip)

# Compute gateway from L2VPN IP (replace last octet with .1)
GATEWAY=$(echo "$L2VPN_IP" | sed 's/\.[0-9]*$/.1/')

# Export SSH key
tf_out_sensitive ssh_private_key > "${SCRIPT_DIR}/state/tf_l2ext_key"
chmod 600 "${SCRIPT_DIR}/state/tf_l2ext_key"

# Export WireGuard keys to temp files for Ansible
mkdir -p "${SCRIPT_DIR}/state"
tf_out_sensitive vpc_wg_private_key > "${SCRIPT_DIR}/state/vpc_wg_private.key"
tf_out_sensitive vmw_wg_private_key > "${SCRIPT_DIR}/state/vmw_wg_private.key"
chmod 600 "${SCRIPT_DIR}/state/vpc_wg_private.key" "${SCRIPT_DIR}/state/vmw_wg_private.key"

VPC_WG_PRIVKEY=$(cat "${SCRIPT_DIR}/state/vpc_wg_private.key")
VMW_WG_PRIVKEY=$(cat "${SCRIPT_DIR}/state/vmw_wg_private.key")

# Write group_vars/all.yml
cat > "${ANSIBLE_DIR}/group_vars/all.yml" <<EOF
wg_port: ${WG_PORT}
vxlan_vni: ${VXLAN_VNI}
vxlan_port: ${VXLAN_PORT}

underlay_mtu: ${UNDERLAY_MTU}
wg_mtu: ${WG_MTU}
vxlan_mtu: ${VXLAN_MTU}

wg_vpc_ip: "${WG_VPC_IP}"
wg_vmw_ip: "${WG_VMW_IP}"
wg_vpc_ip_plain: "${WG_VPC_IP_PLAIN}"
wg_vmw_ip_plain: "${WG_VMW_IP_PLAIN}"

subnet_a_cidr: "${SUBNET_A_CIDR}"
subnet_b_cidr: "${SUBNET_B_CIDR}"

vmware_vm_a_ip: "${VM_A_IP}"
vmware_vm_b_ip: "${VM_B_IP}"

tee_drop_ips:
  - "${VM_A_IP}"
  - "${VM_B_IP}"
  - "192.168.10.253"
EOF

# Write inventory/hosts.yml
cat > "${ANSIBLE_DIR}/inventory/hosts.yml" <<EOF
all:
  children:
    vpc_l2vpn_vsi:
      hosts:
        l2vpn-vsi:
          ansible_host: "${L2VPN_IP}"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: "../state/tf_l2ext_key"
          ansible_ssh_common_args: "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
          wg_role: vpc
          bridge_iface: "ens3"
          wg_local_ip: "${WG_VPC_IP}"
          wg_local_ip_plain: "${WG_VPC_IP_PLAIN}"
          wg_remote_ip_plain: "${WG_VMW_IP_PLAIN}"
          wg_private_key: "${VPC_WG_PRIVKEY}"
          wg_public_key: "${VPC_WG_PUBKEY}"
          wg_peer_pubkey: "${VMW_WG_PUBKEY}"
          wg_peer_endpoint: "${VMW_HOST_IP}"
          wg_peer_allowed_ips: "${WG_VMW_IP_PLAIN}/32,${SUBNET_A_CIDR},${SUBNET_B_CIDR}"
          bridge_ip: "${L2VPN_IP}/24"
          bridge_gateway: "${GATEWAY}"
          bridge_overlay_ip: "192.168.10.254/24"
          subnet_a_id: "${SUBNET_A_ID}"
          trusted_profile_id: "${TRUSTED_PROFILE_ID}"
          region: "${REGION}"

    vmware_l2vpn_host:
      hosts:
        l2vpn-host:
          ansible_host: "${VMW_HOST_IP}"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: "../state/tf_l2ext_key"
          ansible_ssh_common_args: "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyJump=ubuntu@${L2VPN_IP}"
          wg_role: vmware
          bridge_iface: "ens224"
          wg_local_ip: "${WG_VMW_IP}"
          wg_local_ip_plain: "${WG_VMW_IP_PLAIN}"
          wg_remote_ip_plain: "${WG_VPC_IP_PLAIN}"
          wg_private_key: "${VMW_WG_PRIVKEY}"
          wg_public_key: "${VMW_WG_PUBKEY}"
          wg_peer_pubkey: "${VPC_WG_PUBKEY}"
          wg_peer_endpoint: "${L2VPN_IP}"
          wg_peer_allowed_ips: "${WG_VPC_IP_PLAIN}/32,${SUBNET_A_CIDR},${SUBNET_B_CIDR}"
          bridge_ip: "192.168.10.253/24"
          bridge_gateway: "192.168.10.1"

    vmware_workload_vms:
      hosts:
        vm-a:
          ansible_host: "${VM_A_IP}"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: "../state/tf_l2ext_key"
          ansible_ssh_common_args: "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyJump=ubuntu@${L2VPN_IP}"
          static_arp_dev: "ens192"
        vm-b:
          ansible_host: "${VM_B_IP}"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: "../state/tf_l2ext_key"
          ansible_ssh_common_args: "-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ProxyJump=ubuntu@${L2VPN_IP}"
          static_arp_dev: "ens192"
EOF

echo "Ansible inventory generated:"
echo "  ${ANSIBLE_DIR}/inventory/hosts.yml"
echo "  ${ANSIBLE_DIR}/group_vars/all.yml"
echo "  SSH key: ${SCRIPT_DIR}/state/tf_l2ext_key"
echo "  Test VSI 1: ${TEST_VSI_1_IP}"
echo "  Test VSI 2: ${TEST_VSI_2_IP}"
