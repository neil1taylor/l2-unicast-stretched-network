#!/usr/bin/env bash
# Configure GRE tunnel on VMware L2 VPN Host (must run AFTER VPC provisioning)
# Requires: L2VPN_PRIVATE_IP from VPC side in state/resources.env

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
load_env
load_config
load_state

if [[ -z "${L2VPN_PRIVATE_IP:-}" ]]; then
  log_error "L2VPN_PRIVATE_IP not set — run VPC provisioning (scripts 01-06) first"
  exit 1
fi

SSH_OPTS_VM="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
L2VPN_HOST_IP="${VMWARE_L2VPN_HOST_IP}"
SSH_USER="${VMWARE_SSH_USER:-ubuntu}"

log_info "Configuring GRE tunnel on VMware L2 VPN Host ($L2VPN_HOST_IP)"
log_info "  Remote endpoint (VPC): $L2VPN_PRIVATE_IP"

ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "sudo bash -s" <<REMOTE
set -e

# Remove existing tunnel if present
ip tunnel del tun0 2>/dev/null || true

# Create GRE tunnel to VPC L2 VPN VSI
ip tunnel add tun0 mode gre \
  remote ${L2VPN_PRIVATE_IP} \
  local ${L2VPN_HOST_IP} \
  ttl 255

ip link set tun0 up
ip addr add ${TUNNEL_REMOTE_IP}/30 dev tun0
ip link set tun0 mtu ${TUNNEL_MTU}

# Add static ARP + routes for VPC-side VSIs
ip neigh replace ${TEST_VSI_1_IP:-192.168.10.10} lladdr 00:00:00:00:00:00 dev tun0 2>/dev/null || true
ip route replace ${TEST_VSI_1_IP:-192.168.10.10}/32 dev tun0 2>/dev/null || true

ip neigh replace ${TEST_VSI_2_IP:-192.168.10.20} lladdr 00:00:00:00:00:00 dev tun0 2>/dev/null || true
ip route replace ${TEST_VSI_2_IP:-192.168.10.20}/32 dev tun0 2>/dev/null || true

echo "Tunnel configured successfully"
REMOTE

# Verify tunnel
log_info "Verifying tunnel from VMware side..."
TUNNEL_CHECK=$(ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "ip tunnel show tun0 && ip addr show tun0 | grep inet")
echo "$TUNNEL_CHECK"

log_pass "VMware-side GRE tunnel configured"
log_info "  Tunnel: ${L2VPN_HOST_IP} → ${L2VPN_PRIVATE_IP}"
log_info "  Tunnel IP: ${TUNNEL_REMOTE_IP}/30"
log_info "  MTU: ${TUNNEL_MTU}"
