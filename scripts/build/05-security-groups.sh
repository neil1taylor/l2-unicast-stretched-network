#!/usr/bin/env bash
# Configure security group rules for L2 VPN VSI

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

require_state VPC_ID

# Use named security group (created in 03-vpc-provision.sh)
SG_ID=$(ic_ensure_sg "$SG_NAME" "$VPC_ID")
log_info "Using security group: $SG_ID ($SG_NAME)"

if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in scripts/build/00-vpc.conf"
  exit 1
fi

# Allow all protocols from VMware L2 VPN Host management IP (WireGuard + tunneled traffic)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "${VMWARE_L2VPN_HOST_IP}/32"

# Allow all from 192.168.10.0/24 (bridged traffic arriving from on-prem via tunnel)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "192.168.10.0/24"

# ICMP from anywhere (for testing)
ic_ensure_sg_rule "$SG_ID" inbound icmp "0.0.0.0/0"

# TCP/UDP within VPC CIDRs
ic_ensure_sg_rule "$SG_ID" inbound tcp "$SUBNET_A_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound tcp "$SUBNET_B_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound udp "$SUBNET_A_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound udp "$SUBNET_B_CIDR"

# Allow all from 10.0.0.0/8 (covers TGW-routed VMware traffic)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "10.0.0.0/8"

# Allow all from VMware management subnet (WG outer transport, diagnostics)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "192.168.2.0/24"

# SSH from anywhere (management access via VPN)
# ic_ensure_sg_rule doesn't support port ranges, add directly
EXISTING_SSH=$(ibmcloud is security-group-rules "$SG_ID" --output json 2>/dev/null | \
  jq '[.[] | select(.direction=="inbound" and .protocol=="tcp" and .port_min==22 and .remote.cidr_block=="0.0.0.0/0")] | length') || EXISTING_SSH="0"
if [[ "${EXISTING_SSH:-0}" -eq 0 ]]; then
  log_info "Adding SG rule: inbound tcp 22 from 0.0.0.0/0"
  ibmcloud is security-group-rule-add "$SG_ID" inbound tcp --remote "0.0.0.0/0" --port-min 22 --port-max 22 --output json >/dev/null
fi

log_info "Security group rules configured"
ibmcloud is security-group-rules "$SG_ID" --output json | jq -r '.[] | "\(.direction) \(.protocol) \(.remote.cidr_block // .remote.address // "any")"'
