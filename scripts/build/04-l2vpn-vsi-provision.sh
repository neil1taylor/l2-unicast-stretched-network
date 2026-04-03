#!/usr/bin/env bash
# Provision the L2 VPN VSI in Subnet B and enable IP spoofing

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

# Lookup image
IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

# Create L2 VPN VSI in Subnet B
L2VPN_VSI_ID=$(ic_ensure_instance "$L2VPN_VSI_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_B_ID" "$IMAGE_ID" "$SSH_KEY_ID" "$SG_ID")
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

# ── Secondary NIC on Subnet A (TEE+DROP target for same-subnet forwarding) ──
# VPC fabric drops same-subnet traffic for IPs it doesn't own. By reserving
# VMware VM IPs (.50, .60, .253, .254) on a secondary VNI attached to Subnet A,
# the fabric proxy-ARPs and delivers to ens9. iptables TEE+DROP then copies
# the packet to VMware via the bridge before the kernel accepts it locally.

log_info "Creating secondary VNI on Subnet A for TEE+DROP"
TOKEN=$(ibmcloud iam oauth-tokens --output json 2>/dev/null | jq -r '.iam_token')

# Create VNI
SECONDARY_VNI_ID=$(curl -s "https://${REGION}.iaas.cloud.ibm.com/v1/virtual_network_interfaces?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN" | jq -r '.virtual_network_interfaces[] | select(.name=="l2ext-subnet-a-vni") | .id')

if [[ -n "$SECONDARY_VNI_ID" ]]; then
  log_info "Secondary VNI already exists: $SECONDARY_VNI_ID"
else
  SECONDARY_VNI_ID=$(curl -s -X POST "https://${REGION}.iaas.cloud.ibm.com/v1/virtual_network_interfaces?version=2026-03-31&generation=2" \
    -H "Authorization: $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{
      \"name\": \"l2ext-subnet-a-vni\",
      \"subnet\": {\"id\": \"${SUBNET_A_ID}\"},
      \"security_groups\": [{\"id\": \"${SG_ID}\"}],
      \"allow_ip_spoofing\": true,
      \"enable_infrastructure_nat\": true
    }" | jq -r '.id')
  log_info "Created secondary VNI: $SECONDARY_VNI_ID"
fi
save_state "SECONDARY_VNI_ID" "$SECONDARY_VNI_ID"

# Attach to VSI
EXISTING_ATTACH=$(curl -s "https://${REGION}.iaas.cloud.ibm.com/v1/instances/${L2VPN_VSI_ID}/network_attachments?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN" | jq -r '.network_attachments[] | select(.name=="l2ext-subnet-a-attachment") | .id')

if [[ -n "$EXISTING_ATTACH" ]]; then
  log_info "Secondary NIC already attached: $EXISTING_ATTACH"
else
  curl -s -X POST "https://${REGION}.iaas.cloud.ibm.com/v1/instances/${L2VPN_VSI_ID}/network_attachments?version=2026-03-31&generation=2" \
    -H "Authorization: $TOKEN" \
    -H "Content-Type: application/json" \
    -d "{\"name\": \"l2ext-subnet-a-attachment\", \"virtual_network_interface\": {\"id\": \"${SECONDARY_VNI_ID}\"}}" >/dev/null
  log_info "Attached secondary NIC to VSI"
  sleep 15
fi

# Reserve VMware IPs on the VNI — fabric will proxy-ARP for these
for entry in "l2ext-vmware-50:${VMWARE_VM_A_IP}" "l2ext-vmware-60:${VMWARE_VM_B_IP}" "l2ext-vmware-253:192.168.10.253" "l2ext-bridge-254:192.168.10.254"; do
  rip_name="${entry%%:*}"
  rip_addr="${entry##*:}"

  existing_rip=$(curl -s "https://${REGION}.iaas.cloud.ibm.com/v1/virtual_network_interfaces/${SECONDARY_VNI_ID}/ips?version=2026-03-31&generation=2" \
    -H "Authorization: $TOKEN" | jq -r ".ips[] | select(.address==\"${rip_addr}\") | .id")

  if [[ -n "$existing_rip" ]]; then
    log_info "Reserved IP ${rip_addr} already bound"
  else
    # Create reserved IP on subnet
    rip_id=$(curl -s -X POST "https://${REGION}.iaas.cloud.ibm.com/v1/subnets/${SUBNET_A_ID}/reserved_ips?version=2026-03-31&generation=2" \
      -H "Authorization: $TOKEN" \
      -H "Content-Type: application/json" \
      -d "{\"name\": \"${rip_name}\", \"address\": \"${rip_addr}\"}" | jq -r '.id')

    # Bind to VNI
    curl -s -X PUT "https://${REGION}.iaas.cloud.ibm.com/v1/virtual_network_interfaces/${SECONDARY_VNI_ID}/ips/${rip_id}?version=2026-03-31&generation=2" \
      -H "Authorization: $TOKEN" >/dev/null
    log_info "Reserved and bound ${rip_addr} (${rip_name})"
  fi
done

log_info "L2 VPN VSI provisioning complete"
log_info "  Instance:   $L2VPN_VSI_ID"
log_info "  NIC:        $L2VPN_NIC_ID"
log_info "  Private IP: $L2VPN_PRIVATE_IP"
log_info "  IP spoofing: enabled"
log_info "  Secondary NIC: Subnet A (ens9) with reserved IPs for TEE+DROP"
