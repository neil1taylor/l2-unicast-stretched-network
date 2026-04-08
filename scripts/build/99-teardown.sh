#!/usr/bin/env bash
# Teardown: delete all VPC resources in reverse dependency order

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

# Delete trusted profile (before VSI deletion — profile references the VSI)
if [[ -n "${TRUSTED_PROFILE_ID:-}" ]]; then
  log_info "Deleting trusted profile: $TRUSTED_PROFILE_ID"
  ibmcloud iam trusted-profile-delete "$TRUSTED_PROFILE_ID" --force 2>/dev/null || \
    log_warn "Failed to delete trusted profile (may already be gone)"
fi

require_cmd govc

# govc environment for VMware cleanup
export GOVC_URL="https://${vCenter_IP_address}"
export GOVC_USERNAME="${vCenter_username}"
export GOVC_PASSWORD="${vCenter_password}"
export GOVC_INSECURE=1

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

# ── VMware cleanup ──
log_info "Cleaning up VMware VMs"

delete_vmware_vm() {
  local vm_name="$1"
  if govc vm.info "$vm_name" &>/dev/null; then
    log_info "Powering off and deleting VMware VM: $vm_name"
    govc vm.power -off -force "$vm_name" 2>/dev/null || true
    govc vm.destroy "$vm_name" 2>/dev/null || true
    log_info "Deleted VMware VM: $vm_name"
  else
    log_warn "VMware VM '$vm_name' not found — skipping"
  fi
}

delete_vmware_vm "${VMWARE_L2VPN_HOST_NAME:-l2vpn-host}"
delete_vmware_vm "${VMWARE_VM_A_NAME:-vm-a}"
delete_vmware_vm "${VMWARE_VM_B_NAME:-vm-b}"

# Keep template for faster re-deploys — uncomment to remove it
# TEMPLATE_NAME="ubuntu-2204-template"
# if govc vm.info "$TEMPLATE_NAME" &>/dev/null; then
#   log_info "Deleting template: $TEMPLATE_NAME"
#   govc vm.destroy "$TEMPLATE_NAME" 2>/dev/null || true
#   log_info "Deleted template: $TEMPLATE_NAME"
# else
#   log_warn "Template '$TEMPLATE_NAME' not found — skipping"
# fi

# NSX cleanup helper
NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
nsx_delete() {
  local path="$1" name="$2"
  log_info "Deleting NSX $name"
  local http_code
  http_code=$(curl -sk --connect-timeout 10 --max-time 30 -o /dev/null -w "%{http_code}" -X DELETE "https://${NSX_Manager_IP_address}${path}" \
    -H "Authorization: Basic $NSX_AUTH" \
    -H "Content-Type: application/json" 2>/dev/null) || true
  if [[ "$http_code" == "404" ]]; then
    log_info "NSX $name already deleted"
  elif [[ "$http_code" != "200" ]]; then
    log_warn "Failed to delete NSX $name (HTTP $http_code)"
  fi
}

# Helper: delete all ports on an NSX segment (required before segment deletion)
nsx_delete_segment_ports() {
  local seg_name="$1"
  log_info "Cleaning up ports on segment '$seg_name'"
  local ports
  local ports_json
  ports_json=$(curl -sk --connect-timeout 10 --max-time 30 "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/${seg_name}/ports" \
    -H "Authorization: Basic $NSX_AUTH" 2>/dev/null) || true
  ports=$(echo "$ports_json" | jq -r '.results[].id // empty' 2>/dev/null) || true
  for port_id in $ports; do
    nsx_delete "/policy/api/v1/infra/segments/${seg_name}/ports/${port_id}" "segment port ${port_id}"
  done
}

# Delete NSX segments (ports first, then segments)
if [[ -n "${NSX_SEGMENT_WORKLOAD:-}" ]]; then
  # Remove MAC discovery profile binding first
  nsx_delete "/policy/api/v1/infra/segments/${NSX_SEGMENT_WORKLOAD}/segment-discovery-profile-binding-maps/l2ext-binding" "MAC discovery binding"
  sleep 2
  nsx_delete_segment_ports "$NSX_SEGMENT_WORKLOAD"
  nsx_delete "/policy/api/v1/infra/segments/${NSX_SEGMENT_WORKLOAD}" "workload segment ${NSX_SEGMENT_WORKLOAD}"
  sleep 5
fi

# Delete MAC discovery profile
nsx_delete "/policy/api/v1/infra/mac-discovery-profiles/l2ext-mac-profile" "MAC discovery profile"

# Delete classic transport port group
if command -v govc &>/dev/null; then
  log_info "Deleting classic transport port group"
  govc dvs.portgroup.remove "l2ext-classic-transport" 2>/dev/null || true
fi

# Delete T0 SNAT rules for l2ext segments
for rule_id in l2ext-workload-private-10-snat l2ext-workload-private-snat l2ext-workload-public-snat; do
  nsx_delete "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY:-T0-workload-vcsvsan}/nat/USER/nat-rules/${rule_id}" "SNAT rule ${rule_id}"
done

# Delete T1 gateway firewall policy
if [[ -n "${NSX_T1_GATEWAY:-}" ]]; then
  nsx_delete "/policy/api/v1/infra/domains/default/gateway-policies/${NSX_T1_GATEWAY}-allow" "T1 firewall policy"
fi

# Delete T1 locale service (must be before T1 deletion)
if [[ -n "${NSX_T1_GATEWAY:-}" ]]; then
  nsx_delete "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}/locale-services/${NSX_T1_GATEWAY}-SR" "T1 locale service"
  sleep 3
fi

# Delete T1 gateway (must be after segment + locale service deletion)
if [[ -n "${NSX_T1_GATEWAY:-}" ]]; then
  nsx_delete "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}" "T1 gateway ${NSX_T1_GATEWAY}"
fi

# Delete migrated VSI if it exists (from migration test)
if [[ -n "${MIGRATED_VSI_ID:-}" ]]; then
  delete_if_exists "instance" "$MIGRATED_VSI_ID"
  log_info "Waiting for migrated VSI deletion..."
  sleep 30
fi

# Delete L2 behavior test VSIs
delete_if_exists "instance" "${L2TEST_VSI_1_ID:-}"
delete_if_exists "instance" "${L2TEST_VSI_2_ID:-}"

# Delete test VSIs
delete_if_exists "instance" "${TEST_VSI_2_ID:-}"
delete_if_exists "instance" "${TEST_VSI_1_ID:-}"

# Delete ALL secondary VNIs (Subnet A) before deleting L2VPN VSI.
# The daemon may have auto-created additional VNIs beyond SECONDARY_VNI_ID.
# Discover all secondary attachments from the VSI's network attachments.
if [[ -n "${L2VPN_VSI_ID:-}" ]]; then
  log_info "Cleaning up all Subnet A VNIs"
  ALL_SECONDARY=$(vpc_api GET "/v1/instances/${L2VPN_VSI_ID}/network_attachments" 2>/dev/null | \
    jq -r '.network_attachments[] | select(.type=="secondary") | "\(.id)\t\(.virtual_network_interface.id)"' 2>/dev/null) || true

  while IFS=$'\t' read -r attach_id vni_id; do
    [[ -z "$attach_id" ]] && continue
    log_info "Cleaning up VNI: $vni_id (attachment: $attach_id)"

    # Release all reserved IPs from VNI
    RIPS=$(vpc_api GET "/v1/virtual_network_interfaces/${vni_id}/ips" 2>/dev/null | jq -r '.ips[].id' 2>/dev/null) || true
    for rip_id in $RIPS; do
      vpc_api DELETE "/v1/virtual_network_interfaces/${vni_id}/ips/${rip_id}" 2>/dev/null || true
    done

    # Detach from VSI
    vpc_api DELETE "/v1/instances/${L2VPN_VSI_ID}/network_attachments/${attach_id}" 2>/dev/null || true
  done <<< "$ALL_SECONDARY"

  # Wait for detachments
  sleep 10

  # Delete the VNIs (now detached)
  while IFS=$'\t' read -r attach_id vni_id; do
    [[ -z "$vni_id" ]] && continue
    vpc_api DELETE "/v1/virtual_network_interfaces/${vni_id}" 2>/dev/null || true
  done <<< "$ALL_SECONDARY"

  # Clean up any remaining l2ext-* reserved IPs on Subnet A
  sleep 10
  if [[ -n "${SUBNET_A_ID:-}" ]]; then
    for rip in $(vpc_api GET "/v1/subnets/${SUBNET_A_ID}/reserved_ips" 2>/dev/null | \
      jq -r '.reserved_ips[] | select(.name | test("^l2ext-")) | .id' 2>/dev/null); do
      vpc_api DELETE "/v1/subnets/${SUBNET_A_ID}/reserved_ips/${rip}" 2>/dev/null || true
    done
  fi
  log_info "All Subnet A VNIs and reserved IPs cleaned up"
fi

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

# Delete TGW connection for l2ext-vpc (must be before subnet/VPC deletion)
if [[ -n "${VPC_ID:-}" && -n "${TGW_NAME:-}" ]]; then
  TGW_ID=$(ibmcloud tg gateways --output json 2>/dev/null | jq -r ".[] | select(.name==\"${TGW_NAME}\") | .id")
  if [[ -n "$TGW_ID" ]]; then
    TGW_CONN_ID=$(ibmcloud tg connections "$TGW_ID" --output json 2>/dev/null | jq -r ".[] | select(.name==\"${VPC_NAME}\") | .id")
    if [[ -n "$TGW_CONN_ID" ]]; then
      log_info "Deleting TGW connection: $TGW_CONN_ID"
      ibmcloud tg connection-delete "$TGW_ID" "$TGW_CONN_ID" --force 2>/dev/null || true
      log_info "Waiting for TGW connection deletion..."
      sleep 30
    fi
  fi
fi

# Delete named security group
if [[ -n "${SG_ID:-}" ]]; then
  log_info "Deleting security group: $SG_ID"
  ibmcloud is security-group-delete "$SG_ID" --force 2>/dev/null || \
    log_warn "Failed to delete security group (may already be gone)"
fi

# Delete named network ACL
if [[ -n "${ACL_ID:-}" ]]; then
  log_info "Deleting network ACL: $ACL_ID"
  ibmcloud is network-acl-delete "$ACL_ID" --force 2>/dev/null || \
    log_warn "Failed to delete network ACL (may already be gone)"
fi

# Detach public gateway from Subnet B before subnet deletion
if [[ -n "${SUBNET_B_ID:-}" ]]; then
  log_info "Detaching public gateway from Subnet B"
  ibmcloud is subnet-update "$SUBNET_B_ID" --pgw "" --output json >/dev/null 2>&1 || true
fi

# Delete subnets
delete_if_exists "subnet" "${SUBNET_A_ID:-}"
delete_if_exists "subnet" "${SUBNET_B_ID:-}"

# Wait for subnet deletions
if [[ -n "${SUBNET_A_ID:-}" ]]; then
  log_info "Waiting for subnet deletions..."
  sleep 30
fi

# Delete public gateway
if [[ -n "${PGW_ID:-}" ]]; then
  delete_if_exists "public-gateway" "$PGW_ID"
fi

# Delete VPC
delete_if_exists "vpc" "${VPC_ID:-}"

# Delete SSH key (with confirmation)
if [[ -n "${SSH_KEY_ID:-}" ]]; then
  log_info "Deleting SSH key from IBM Cloud"
  ibmcloud is key-delete "$SSH_KEY_ID" --force 2>/dev/null || true
fi

# Delete resource group — poll until deletion succeeds
# IBM Cloud keeps stale resource controller records for deleted VPC resources
# which block group deletion until the platform reconciles them.
log_info "Deleting resource group '$RESOURCE_GROUP'..."
RG_MAX_ATTEMPTS=20
RG_WAIT_SECS=30
rg_deleted=false
for (( i=1; i<=RG_MAX_ATTEMPTS; i++ )); do
  if ibmcloud resource group-delete "$RESOURCE_GROUP" --force 2>/dev/null; then
    log_info "Resource group deleted"
    rg_deleted=true
    break
  fi
  remaining=$(ibmcloud resource service-instances --type all -g "$RESOURCE_GROUP" --output json 2>/dev/null | jq 'length' 2>/dev/null) || true
  log_info "Resource group has ${remaining:-?} stale record(s) — waiting for IBM Cloud to reconcile (attempt $i/$RG_MAX_ATTEMPTS, ${RG_WAIT_SECS}s)"
  sleep "$RG_WAIT_SECS"
done
if [[ "$rg_deleted" != "true" ]]; then
  log_warn "Resource group '$RESOURCE_GROUP' could not be deleted after $(( RG_MAX_ATTEMPTS * RG_WAIT_SECS ))s"
  log_warn "Stale records will reconcile automatically — retry: ibmcloud resource group-delete $RESOURCE_GROUP --force"
fi

# Clean up state
log_info "Cleaning up state files"
rm -f "$STATE_FILE"

log_info "Teardown complete"
