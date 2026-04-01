#!/usr/bin/env bash
# Configure the L2 VPN VSI: VXLAN tunnel + Linux bridge with ARP suppression

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in config/vpc.conf"
  exit 1
fi

# Wait for SSH access to L2 VPN VSI
wait_for_ssh "$L2VPN_PRIVATE_IP"

# Install required packages (no FRR needed)
log_info "Installing packages on L2 VPN VSI"
run_on_vsi "$L2VPN_PRIVATE_IP" "DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq net-tools tcpdump arping bridge-utils"

# Get the VSI's primary interface name and private IP
VSI_IFACE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1")
VSI_LOCAL_IP=$(run_on_vsi "$L2VPN_PRIVATE_IP" "hostname -I | awk '{print \$1}'")
log_info "VSI interface: $VSI_IFACE, local IP: $VSI_LOCAL_IP"

# Enable IP forwarding
log_info "Enabling IP forwarding"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  sysctl -w net.ipv4.ip_forward=1

  # Persist across reboots
  cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
"

# Create VXLAN interface and Linux bridge
log_info "Creating VXLAN tunnel to ${VMWARE_L2VPN_HOST_IP} (VNI: ${VXLAN_VNI})"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  # Clean up existing bridge/vxlan if present
  ip link set br0 down 2>/dev/null || true
  ip link del br0 2>/dev/null || true
  ip link del vxlan0 2>/dev/null || true

  # Create VXLAN interface
  ip link add vxlan0 type vxlan \
    id ${VXLAN_VNI} \
    remote ${VMWARE_L2VPN_HOST_IP} \
    local ${VSI_LOCAL_IP} \
    dstport ${VXLAN_PORT}

  # Create bridge
  ip link add br0 type bridge

  # Join interfaces to bridge
  ip link set vxlan0 master br0
  ip link set ${VSI_IFACE} master br0

  # Enable ARP suppression on VXLAN interface
  bridge link set dev vxlan0 neigh_suppress on

  # Set MTU
  ip link set vxlan0 mtu ${VXLAN_MTU}

  # Bring everything up
  ip link set vxlan0 up
  ip link set br0 up

  # Move IP address from eth interface to bridge
  ip addr flush dev ${VSI_IFACE}
  ip addr add ${VSI_LOCAL_IP}/24 dev br0
  ip route add default via \$(echo ${VSI_LOCAL_IP} | sed 's/\.[0-9]*$/.1/') dev br0 2>/dev/null || true
"

# Persist VXLAN+bridge across reboots
log_info "Persisting VXLAN bridge configuration"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /etc/network/if-up.d/vxlan-bridge <<'SCRIPT'
#!/bin/bash
if [ \"\$IFACE\" = \"${VSI_IFACE}\" ]; then
  # Only configure if bridge doesn't already exist
  if ! ip link show br0 &>/dev/null; then
    ip link add vxlan0 type vxlan id ${VXLAN_VNI} remote ${VMWARE_L2VPN_HOST_IP} local ${VSI_LOCAL_IP} dstport ${VXLAN_PORT} 2>/dev/null || true
    ip link add br0 type bridge 2>/dev/null || true
    ip link set vxlan0 master br0 2>/dev/null || true
    ip link set ${VSI_IFACE} master br0 2>/dev/null || true
    bridge link set dev vxlan0 neigh_suppress on 2>/dev/null || true
    ip link set vxlan0 mtu ${VXLAN_MTU} 2>/dev/null || true
    ip link set vxlan0 up 2>/dev/null || true
    ip link set br0 up 2>/dev/null || true
  fi
fi
SCRIPT
  chmod +x /etc/network/if-up.d/vxlan-bridge
"

log_info "L2 VPN VSI configuration complete"
log_info "  VXLAN: ${VSI_LOCAL_IP} → ${VMWARE_L2VPN_HOST_IP} (VNI ${VXLAN_VNI})"
log_info "  Bridge: br0 (${VSI_IFACE} + vxlan0)"
log_info "  ARP suppression: enabled"
log_info "  MTU: ${VXLAN_MTU}"
