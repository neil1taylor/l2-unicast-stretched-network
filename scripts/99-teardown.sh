#!/usr/bin/env bash
# Teardown: delete all VPC resources in reverse dependency order

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
init

ic_login

# Helper: delete resource if it exists
delete_if_exists() {
  local resource_type="$1" resource_id="$2" extra_args="${3:-}"
  if [[ -z "$resource_id" ]]; then
    log_warn "No ID for $resource_type — skipping"
    return
  fi
  log_info "Deleting $resource_type: $resource_id"
  # shellcheck disable=SC2086
  if ibmcloud is "${resource_type}-delete" "$resource_id" --force $extra_args 2>/dev/null; then
    log_info "Deleted $resource_type: $resource_id"
  else
    log_warn "Failed to delete $resource_type $resource_id (may already be gone)"
  fi
}

# Delete migrated VSI if it exists (from migration test)
if [[ -n "${MIGRATED_VSI_ID:-}" ]]; then
  delete_if_exists "instance" "$MIGRATED_VSI_ID"
  log_info "Waiting for migrated VSI deletion..."
  sleep 30
fi

# Delete test VSIs
delete_if_exists "instance" "${TEST_VSI_2_ID:-}"
delete_if_exists "instance" "${TEST_VSI_1_ID:-}"

# Delete L2 VPN VSI
delete_if_exists "instance" "${L2VPN_VSI_ID:-}"

# Wait for instance deletions to complete
if [[ -n "${TEST_VSI_1_ID:-}" || -n "${L2VPN_VSI_ID:-}" ]]; then
  log_info "Waiting for instance deletions to complete..."
  sleep 60
fi

# Delete custom route
if [[ -n "${VPC_ID:-}" && -n "${ROUTING_TABLE_ID:-}" && -n "${ROUTE_EGRESS_ID:-}" ]]; then
  log_info "Deleting egress custom route"
  ibmcloud is vpc-routing-table-route-delete "$VPC_ID" "$ROUTING_TABLE_ID" "$ROUTE_EGRESS_ID" --force 2>/dev/null || true
fi

# Restore Subnet A to default routing table before deleting custom routing table
if [[ -n "${SUBNET_A_ID:-}" && -n "${VPC_ID:-}" ]]; then
  DEFAULT_RT=$(ibmcloud is vpc-routing-tables "$VPC_ID" --output json 2>/dev/null | \
    jq -r '.[] | select(.is_default==true) | .id' | head -1)
  if [[ -n "$DEFAULT_RT" ]]; then
    log_info "Restoring Subnet A to default routing table"
    ibmcloud is subnet-update "$SUBNET_A_ID" --routing-table-id "$DEFAULT_RT" --output json >/dev/null 2>&1 || true
  fi
fi

# Delete custom routing table
if [[ -n "${VPC_ID:-}" && -n "${ROUTING_TABLE_ID:-}" ]]; then
  log_info "Deleting routing table"
  ibmcloud is vpc-routing-table-delete "$VPC_ID" "$ROUTING_TABLE_ID" --force 2>/dev/null || true
fi

# Delete subnets
delete_if_exists "subnet" "${SUBNET_A_ID:-}"
delete_if_exists "subnet" "${SUBNET_B_ID:-}"

# Wait for subnet deletions
if [[ -n "${SUBNET_A_ID:-}" ]]; then
  log_info "Waiting for subnet deletions..."
  sleep 30
fi

# Delete VPC
delete_if_exists "vpc" "${VPC_ID:-}"

# Delete SSH key (with confirmation)
if [[ -n "${SSH_KEY_ID:-}" ]]; then
  log_info "Deleting SSH key from IBM Cloud"
  ibmcloud is key-delete "$SSH_KEY_ID" --force 2>/dev/null || true
fi

# Clean up state
log_info "Cleaning up state files"
rm -f "$STATE_FILE"

log_info "Teardown complete"
