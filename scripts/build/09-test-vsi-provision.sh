#!/usr/bin/env bash
# Provision test VSIs in Subnet A

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

require_state VPC_ID SUBNET_A_ID SSH_KEY_ID SG_ID

# Lookup image
IMAGE_ID=$(ic_get_image_id "$L2VPN_IMAGE_NAME")

# Create test-vsi-1
TEST_VSI_1_ID=$(ic_ensure_instance "$TEST_VSI_1_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID" "$SG_ID")
save_state "TEST_VSI_1_ID" "$TEST_VSI_1_ID"
ic_wait_running "$TEST_VSI_1_ID"

TEST_VSI_1_IP=$(ic_get_private_ip "$TEST_VSI_1_ID")
save_state "TEST_VSI_1_IP" "$TEST_VSI_1_IP"

# Create test-vsi-2
TEST_VSI_2_ID=$(ic_ensure_instance "$TEST_VSI_2_NAME" "$VPC_ID" "$ZONE" "$L2VPN_PROFILE" "$SUBNET_A_ID" "$IMAGE_ID" "$SSH_KEY_ID" "$SG_ID")
save_state "TEST_VSI_2_ID" "$TEST_VSI_2_ID"
ic_wait_running "$TEST_VSI_2_ID"

TEST_VSI_2_IP=$(ic_get_private_ip "$TEST_VSI_2_ID")
save_state "TEST_VSI_2_IP" "$TEST_VSI_2_IP"

log_info "Test VSI provisioning complete"
log_info "  test-vsi-1: $TEST_VSI_1_ID ($TEST_VSI_1_IP)"
log_info "  test-vsi-2: $TEST_VSI_2_ID ($TEST_VSI_2_IP)"
