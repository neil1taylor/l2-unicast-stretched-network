#!/usr/bin/env bash
# Create a trusted profile for the L2 VPN VSI route daemon.
# The profile lets the daemon authenticate via instance identity (no API key).
# Run after 02-l2vpn-vsi-provision.sh (needs L2VPN_VSI_ID).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

PROFILE_NAME="l2ext-route-daemon"

# ── Step 1: Enable metadata service on L2 VPN VSI ──
log_info "Enabling metadata service on L2 VPN VSI (${L2VPN_VSI_ID})"
token=$(ibmcloud iam oauth-tokens --output json 2>/dev/null | jq -r '.iam_token')
meta_result=$(curl -s -X PATCH \
  "https://${REGION}.iaas.cloud.ibm.com/v1/instances/${L2VPN_VSI_ID}?version=2026-03-31&generation=2" \
  -H "Authorization: $token" \
  -H "Content-Type: application/json" \
  -d '{"metadata_service": {"enabled": true, "protocol": "http", "response_hop_limit": 1}}')

meta_enabled=$(echo "$meta_result" | jq -r '.metadata_service.enabled')
if [[ "$meta_enabled" == "true" ]]; then
  log_pass "Metadata service enabled"
else
  log_error "Failed to enable metadata service: $(echo "$meta_result" | jq -r '.errors[0].message // "unknown error"')"
  exit 1
fi

# ── Step 2: Create trusted profile (idempotent) ──
existing_profile_id=$(ibmcloud iam trusted-profiles --output json 2>/dev/null | \
  jq -r ".[] | select(.name==\"${PROFILE_NAME}\") | .id" | head -1)

if [[ -n "$existing_profile_id" ]]; then
  log_info "Trusted profile '${PROFILE_NAME}' already exists: $existing_profile_id"
  TRUSTED_PROFILE_ID="$existing_profile_id"
else
  log_info "Creating trusted profile '${PROFILE_NAME}'"
  profile_result=$(ibmcloud iam trusted-profile-create "$PROFILE_NAME" \
    --description "Route daemon on L2 VPN VSI — polls VPC API for /32 route reconciliation" \
    --output json)
  TRUSTED_PROFILE_ID=$(echo "$profile_result" | jq -r '.id')

  if [[ -z "$TRUSTED_PROFILE_ID" || "$TRUSTED_PROFILE_ID" == "null" ]]; then
    log_error "Failed to create trusted profile"
    exit 1
  fi
  log_pass "Trusted profile created: $TRUSTED_PROFILE_ID"
fi

save_state "TRUSTED_PROFILE_ID" "$TRUSTED_PROFILE_ID"

# ── Step 3: Add compute resource rule linking to L2 VPN VSI ──
existing_rules=$(ibmcloud iam trusted-profile-rules "$TRUSTED_PROFILE_ID" --output json 2>/dev/null | \
  jq -r "[.[] | select(.type==\"Profile-CR\")] | length")

if [[ "$existing_rules" -gt 0 ]]; then
  log_info "Compute resource rule already exists on profile"
else
  log_info "Adding compute resource rule for VSI ${L2VPN_VSI_ID}"
  ibmcloud iam trusted-profile-rule-create "$TRUSTED_PROFILE_ID" \
    --type "Profile-CR" \
    --conditions "claim:instance_id,operator:EQUALS,value:${L2VPN_VSI_ID}" \
    --cr-type "VSI" \
    --output json >/dev/null
  log_pass "Compute resource rule added"
fi

# ── Step 4: Attach IAM policy — Viewer on VPC service ──
existing_policies=$(ibmcloud iam trusted-profile-policies "$TRUSTED_PROFILE_ID" --output json 2>/dev/null | \
  jq -r "[.[] | select(.resources[0].attributes[] | select(.name==\"serviceName\" and .value==\"is\"))] | length")

if [[ "$existing_policies" -gt 0 ]]; then
  log_info "VPC Viewer policy already exists on profile"
else
  log_info "Attaching Viewer policy for VPC service"
  ibmcloud iam trusted-profile-policy-create "$TRUSTED_PROFILE_ID" \
    --service-name is --roles Viewer --output json >/dev/null
  log_pass "Viewer policy attached"
fi

log_info "Trusted profile setup complete"
log_info "  Profile: ${PROFILE_NAME} (${TRUSTED_PROFILE_ID})"
log_info "  VSI: ${L2VPN_VSI_ID}"
log_info "  Policy: Viewer on VPC (is)"
