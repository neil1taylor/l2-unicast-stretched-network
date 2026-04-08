#!/usr/bin/env bash
# Create a trusted profile for the L2 VPN VSI route daemon.
# The profile lets the daemon authenticate via instance identity (no API key).
# Run after 02-l2vpn-vsi-provision.sh (needs L2VPN_VSI_ID).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

require_state L2VPN_VSI_ID

PROFILE_NAME="l2ext-route-daemon"

# ── Step 1: Enable metadata service on L2 VPN VSI ──
log_info "Enabling metadata service on L2 VPN VSI (${L2VPN_VSI_ID})"
meta_result=$(vpc_api PATCH "/v1/instances/${L2VPN_VSI_ID}" \
  '{"metadata_service": {"enabled": true, "protocol": "http", "response_hop_limit": 1}}')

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

# ── Step 3: Create direct CR link to L2 VPN VSI ──
# Uses the IAM REST API to create a direct compute resource link.
# The ibmcloud CLI's --conditions flag wraps values in extra quotes,
# causing claim-based rules to silently fail to match the VSI's JWT claims.
existing_links=$(curl -sf "https://iam.cloud.ibm.com/v1/profiles/${TRUSTED_PROFILE_ID}/links" \
  -H "Authorization: $(ic_token)" | jq -r '.links | length')

if [[ "$existing_links" -gt 0 ]]; then
  log_info "Compute resource link already exists on profile"
else
  log_info "Creating direct CR link for VSI ${L2VPN_VSI_ID}"
  VSI_CRN=$(ibmcloud is instance "$L2VPN_VSI_ID" --output json 2>/dev/null | jq -r '.crn')
  if [[ -z "$VSI_CRN" || "$VSI_CRN" == "null" ]]; then
    log_error "Failed to get CRN for VSI ${L2VPN_VSI_ID}"
    exit 1
  fi

  link_result=$(curl -sf -X POST "https://iam.cloud.ibm.com/v1/profiles/${TRUSTED_PROFILE_ID}/links" \
    -H "Authorization: $(ic_token)" \
    -H "Content-Type: application/json" \
    -d "{\"cr_type\": \"VSI\", \"link\": {\"crn\": \"${VSI_CRN}\"}}")

  link_id=$(echo "$link_result" | jq -r '.id // empty')
  if [[ -z "$link_id" ]]; then
    log_error "Failed to create CR link: $(echo "$link_result" | jq -r '.errors[0].message // "unknown error"')"
    exit 1
  fi
  log_pass "Compute resource link created: $link_id"
fi

# ── Step 4: Attach IAM policy — Editor on VPC service ──
existing_policies=$(ibmcloud iam trusted-profile-policies "$TRUSTED_PROFILE_ID" --output json 2>/dev/null | \
  jq -r "[.[] | select(.resources[0].attributes[] | select(.name==\"serviceName\" and .value==\"is\"))] | length")

if [[ "$existing_policies" -gt 0 ]]; then
  log_info "VPC policy already exists on profile"
else
  log_info "Attaching VPC Editor policy (daemon needs VNI create/attach, reserved IP manage)"
  ibmcloud iam trusted-profile-policy-create "$TRUSTED_PROFILE_ID" \
    --service-name is --roles Editor --output json >/dev/null
  log_pass "VPC Editor policy attached"
fi

# Resource Controller Viewer — required so the daemon can reference resource groups
# when creating VNIs via the VPC API
existing_rc_policies=$(ibmcloud iam trusted-profile-policies "$TRUSTED_PROFILE_ID" --output json 2>/dev/null | \
  jq -r "[.[] | select(.resources[0].attributes[] | select(.name==\"serviceName\" and .value==\"resource-controller\"))] | length")

if [[ "$existing_rc_policies" -gt 0 ]]; then
  log_info "Resource Controller Viewer policy already exists on profile"
else
  log_info "Attaching Resource Controller Viewer policy"
  ibmcloud iam trusted-profile-policy-create "$TRUSTED_PROFILE_ID" \
    --service-name resource-controller --roles Viewer --output json >/dev/null
  log_pass "Resource Controller Viewer policy attached"
fi

log_info "Trusted profile setup complete"
log_info "  Profile: ${PROFILE_NAME} (${TRUSTED_PROFILE_ID})"
log_info "  VSI: ${L2VPN_VSI_ID}"
log_info "  Policies: VPC Editor, Resource Controller Viewer"
