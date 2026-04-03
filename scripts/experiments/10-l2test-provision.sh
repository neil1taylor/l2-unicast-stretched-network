#!/usr/bin/env bash
# Provision L2 behavior test VSIs in Subnet A and install test tools

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

ic_login

# Lookup image
IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

# Create l2test-vsi-1
L2TEST_VSI_1_ID=$(ic_ensure_instance "$L2TEST_VSI_1_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID")
save_state "L2TEST_VSI_1_ID" "$L2TEST_VSI_1_ID"
ic_wait_running "$L2TEST_VSI_1_ID"

L2TEST_VSI_1_IP=$(ic_get_private_ip "$L2TEST_VSI_1_ID")
save_state "L2TEST_VSI_1_IP" "$L2TEST_VSI_1_IP"

# Create l2test-vsi-2
L2TEST_VSI_2_ID=$(ic_ensure_instance "$L2TEST_VSI_2_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID")
save_state "L2TEST_VSI_2_ID" "$L2TEST_VSI_2_ID"
ic_wait_running "$L2TEST_VSI_2_ID"

L2TEST_VSI_2_IP=$(ic_get_private_ip "$L2TEST_VSI_2_ID")
save_state "L2TEST_VSI_2_IP" "$L2TEST_VSI_2_IP"

# Add /32 routes on L2 VPN VSI so jump-host SSH works for these new IPs
log_info "Adding /32 routes on L2 VPN VSI for l2test VSIs"
SUBNET_B_GW=$(echo "$SUBNET_B_CIDR" | sed 's|\.[0-9]*/.*|.1|')
run_on_vsi "$L2VPN_PRIVATE_IP" "ip route replace ${L2TEST_VSI_1_IP}/32 via ${SUBNET_B_GW} dev br0 2>/dev/null || true"
run_on_vsi "$L2VPN_PRIVATE_IP" "ip route replace ${L2TEST_VSI_2_IP}/32 via ${SUBNET_B_GW} dev br0 2>/dev/null || true"

# Wait for SSH on both VSIs via jump host
log_info "Waiting for SSH on l2test-vsi-1 ($L2TEST_VSI_1_IP)"
wait_for_ssh "$L2TEST_VSI_1_IP" "" 300
log_info "Waiting for SSH on l2test-vsi-2 ($L2TEST_VSI_2_IP)"
wait_for_ssh "$L2TEST_VSI_2_IP" "" 300

# Verify required tools are present on both VSIs (base image includes them)
REQUIRED_TOOLS="tcpdump netcat tracepath mtr python3 ip ping"
log_info "Verifying required tools on both VSIs: $REQUIRED_TOOLS"

for vsi_label in "l2test-vsi-1:$L2TEST_VSI_1_IP" "l2test-vsi-2:$L2TEST_VSI_2_IP"; do
  name="${vsi_label%%:*}"
  ip="${vsi_label##*:}"
  MISSING=""
  for tool in $REQUIRED_TOOLS; do
    EXISTS=$(run_on_subnet_a "$ip" "which $tool 2>/dev/null | wc -l")
    if [[ "$EXISTS" -eq 0 ]]; then
      MISSING="$MISSING $tool"
    fi
  done
  if [[ -z "$MISSING" ]]; then
    log_info "All required tools present on $name"
  else
    log_warn "Missing tools on $name:$MISSING"
  fi
done

log_info "L2 behavior test VSI provisioning complete"
log_info "  l2test-vsi-1: $L2TEST_VSI_1_ID ($L2TEST_VSI_1_IP)"
log_info "  l2test-vsi-2: $L2TEST_VSI_2_ID ($L2TEST_VSI_2_IP)"
