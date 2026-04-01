#!/usr/bin/env bash
# Configure security group rules for L2 VPN VSI

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
init

ic_login

# Get default security group for the VPC
SG_ID=$(ic_get_default_sg "$VPC_ID")
save_state "SG_ID" "$SG_ID"
log_info "Using security group: $SG_ID"

if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in config/vpc.conf"
  exit 1
fi

# Allow all protocols from VMware side (includes VXLAN UDP 4789)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "${VMWARE_L2VPN_HOST_IP}/32"

# Allow VXLAN (UDP 4789) from VMware L2 VPN Host
ic_ensure_sg_rule "$SG_ID" inbound udp "${VMWARE_L2VPN_HOST_IP}/32"

# Allow all from 192.168.10.0/24 (the overlapping subnet — traffic from on-prem via tunnel)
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

log_info "Security group rules configured"
ibmcloud is security-group-rules "$SG_ID" --output json | jq -r '.[] | "\(.direction) \(.protocol) \(.remote.cidr_block // .remote.address // "any")"'
