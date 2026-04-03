#!/usr/bin/env bash
# Add VPC to Transit Gateway with prefix filters
#
# The TGW connection allows VPC Subnet B (10.20.0.0/24) to reach VMware
# via the existing TGW. A deny-by-default prefix filter with an explicit
# permit for 10.20.0.0/24 prevents the overlapping 192.168.10.0/24 from
# conflicting with VMware's route.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

# Get TGW ID
TGW_ID=$(ibmcloud tg gateways --output json 2>/dev/null | jq -r ".[] | select(.name==\"${TGW_NAME}\") | .id")
if [[ -z "$TGW_ID" ]]; then
  log_error "Transit Gateway '${TGW_NAME}' not found"
  exit 1
fi
log_info "Transit Gateway: $TGW_ID"

# Get VPC CRN
VPC_CRN=$(ibmcloud is vpc "$VPC_ID" --output json 2>/dev/null | jq -r '.crn')

# Create connection if it doesn't exist
CONN_ID=$(ibmcloud tg connections "$TGW_ID" --output json 2>/dev/null | jq -r ".[] | select(.name==\"${VPC_NAME}\") | .id")

if [[ -n "$CONN_ID" ]]; then
  log_info "TGW connection '${VPC_NAME}' already exists: $CONN_ID"
else
  log_info "Creating TGW connection '${VPC_NAME}'"
  CONN_ID=$(ibmcloud tg connection-create "$TGW_ID" \
    --name "$VPC_NAME" \
    --network-type vpc \
    --network-id "$VPC_CRN" \
    --output json 2>/dev/null | jq -r '.id')
  log_info "TGW connection created: $CONN_ID"

  # Wait for connection to be attached
  log_info "Waiting for TGW connection to attach..."
  for i in $(seq 1 30); do
    status=$(ibmcloud tg connection "$TGW_ID" "$CONN_ID" --output json 2>/dev/null | jq -r '.status')
    if [[ "$status" == "attached" ]]; then
      break
    fi
    sleep 10
  done
fi

# Set default prefix filter to deny
log_info "Setting prefix filter default to deny"
ibmcloud tg connection-update "$TGW_ID" "$CONN_ID" --prefix-filters-default deny 2>/dev/null || true

# Add permit for 10.20.0.0/24 (transit subnet only)
EXISTING_FILTER=$(ibmcloud tg prefix-filters "$TGW_ID" "$CONN_ID" --output json 2>/dev/null | \
  jq -r '.[] | select(.prefix=="10.20.0.0/24" and .action=="permit") | .id' 2>/dev/null)

if [[ -n "$EXISTING_FILTER" ]]; then
  log_info "Prefix filter for 10.20.0.0/24 already exists"
else
  log_info "Adding prefix filter: permit 10.20.0.0/24"
  ibmcloud tg prefix-filter-create "$TGW_ID" "$CONN_ID" --action permit --prefix "10.20.0.0/24" 2>/dev/null
fi

log_pass "TGW connection configured"
log_info "  Connection: ${VPC_NAME} → ${TGW_NAME}"
log_info "  Default filter: deny"
log_info "  Permit: 10.20.0.0/24"
