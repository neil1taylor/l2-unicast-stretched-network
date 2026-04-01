#!/usr/bin/env bash
# Configure VXLAN bridge on VMware L2 VPN Host (must run AFTER VPC provisioning)
# Requires: L2VPN_PRIVATE_IP from VPC side in state/resources.env
#
# L2 VPN Host has two NICs:
#   ens192 — management (192.168.2.x, VXLAN underlay, SSH access)
#   ens224 — workload (192.168.10.0/24 segment, bridged with vxlan0)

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

# Management NIC (ens192) — VXLAN underlay endpoint
MGMT_IFACE="ens192"
# Workload NIC (ens224) — bridged with vxlan0 into 192.168.10.0/24
WORKLOAD_IFACE="ens224"

log_info "Configuring VXLAN bridge on VMware L2 VPN Host ($L2VPN_HOST_IP)"
log_info "  VXLAN endpoint: $L2VPN_HOST_IP (${MGMT_IFACE}) → $L2VPN_PRIVATE_IP"
log_info "  Workload bridge: ${WORKLOAD_IFACE} + vxlan0"

ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "sudo bash -s" <<REMOTE
set -e

# Clean up existing bridge/vxlan if present
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del vxlan0 2>/dev/null || true

# Ensure workload NIC is up (no IP — it's just a bridge port)
ip link set ${WORKLOAD_IFACE} up

# Create VXLAN interface — binds to management IP (non-overlapping, routable via TGW)
ip link add vxlan0 type vxlan \
  id ${VXLAN_VNI} \
  remote ${L2VPN_PRIVATE_IP} \
  local ${L2VPN_HOST_IP} \
  dstport ${VXLAN_PORT}

# Create bridge — joins workload NIC + VXLAN (NOT the management NIC)
ip link add br0 type bridge
ip link set vxlan0 master br0
ip link set ${WORKLOAD_IFACE} master br0

# Enable ARP suppression on VXLAN interface
bridge link set dev vxlan0 neigh_suppress on

# Set MTU
ip link set vxlan0 mtu ${VXLAN_MTU}

# Bring everything up
ip link set vxlan0 up
ip link set br0 up

echo "VXLAN bridge configured successfully"
echo "  Management: ${MGMT_IFACE} (${L2VPN_HOST_IP}) — not bridged"
echo "  Bridge: br0 = ${WORKLOAD_IFACE} + vxlan0"
REMOTE

# Persist VXLAN+bridge across reboots
log_info "Persisting VXLAN bridge configuration on VMware host"
ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "sudo bash -s" <<PERSIST
cat > /etc/network/if-up.d/vxlan-bridge <<'SCRIPT'
#!/bin/bash
if ! ip link show br0 &>/dev/null; then
  ip link set ens224 up 2>/dev/null || true
  ip link add vxlan0 type vxlan id ${VXLAN_VNI} remote ${L2VPN_PRIVATE_IP} local ${L2VPN_HOST_IP} dstport ${VXLAN_PORT} 2>/dev/null || true
  ip link add br0 type bridge 2>/dev/null || true
  ip link set vxlan0 master br0 2>/dev/null || true
  ip link set ens224 master br0 2>/dev/null || true
  bridge link set dev vxlan0 neigh_suppress on 2>/dev/null || true
  ip link set vxlan0 mtu ${VXLAN_MTU} 2>/dev/null || true
  ip link set vxlan0 up 2>/dev/null || true
  ip link set br0 up 2>/dev/null || true
fi
SCRIPT
chmod +x /etc/network/if-up.d/vxlan-bridge
PERSIST

# Verify bridge
log_info "Verifying VXLAN bridge on VMware side..."
BRIDGE_CHECK=$(ssh $SSH_OPTS_VM -i "$SSH_KEY_PATH" "${SSH_USER}@${L2VPN_HOST_IP}" "bridge link show && ip link show vxlan0 | grep -E 'state|vxlan'")
echo "$BRIDGE_CHECK"

log_pass "VMware-side VXLAN bridge configured"
log_info "  Management: ${MGMT_IFACE} ($L2VPN_HOST_IP) — VXLAN underlay"
log_info "  Bridge: br0 (${WORKLOAD_IFACE} + vxlan0) — workload L2 extension"
log_info "  VXLAN: VNI ${VXLAN_VNI}, ${L2VPN_HOST_IP} → ${L2VPN_PRIVATE_IP}"
log_info "  ARP suppression: enabled"
log_info "  MTU: ${VXLAN_MTU}"
