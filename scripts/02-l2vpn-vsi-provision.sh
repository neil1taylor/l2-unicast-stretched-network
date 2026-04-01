#!/usr/bin/env bash
# Provision the L2 VPN VSI in Subnet B and enable IP spoofing

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
init

ic_login

# Lookup image
IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

# Create L2 VPN VSI in Subnet B
L2VPN_VSI_ID=$(ic_ensure_instance "$L2VPN_VSI_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_B_ID" "$IMAGE_ID" "$SSH_KEY_ID")
save_state "L2VPN_VSI_ID" "$L2VPN_VSI_ID"

# Wait for running
ic_wait_running "$L2VPN_VSI_ID"

# Get NIC ID and private IP
L2VPN_NIC_ID=$(ic_get_nic_id "$L2VPN_VSI_ID")
save_state "L2VPN_NIC_ID" "$L2VPN_NIC_ID"

L2VPN_PRIVATE_IP=$(ic_get_private_ip "$L2VPN_VSI_ID")
save_state "L2VPN_PRIVATE_IP" "$L2VPN_PRIVATE_IP"

# Enable IP spoofing — critical for forwarding packets
ic_enable_ip_spoofing "$L2VPN_VSI_ID" "$L2VPN_NIC_ID"

log_info "L2 VPN VSI provisioning complete"
log_info "  Instance:   $L2VPN_VSI_ID"
log_info "  NIC:        $L2VPN_NIC_ID"
log_info "  Private IP: $L2VPN_PRIVATE_IP"
log_info "  IP spoofing: enabled"
