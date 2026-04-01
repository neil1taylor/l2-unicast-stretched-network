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

# Install required packages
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
# NOTE: Adding ens3 to a bridge disrupts SSH. We write a script and run it
# via nohup so it executes atomically without depending on the SSH session.
log_info "Creating VXLAN bridge setup script on L2 VPN VSI"

VSI_GW=$(echo "${VSI_LOCAL_IP}" | sed 's/\.[0-9]*$/.1/')

run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /usr/local/bin/setup-vxlan-bridge.sh <<'BRIDGESCRIPT'
#!/bin/bash
set -e
IFACE=${VSI_IFACE}
LOCAL_IP=${VSI_LOCAL_IP}
REMOTE_IP=${VMWARE_L2VPN_HOST_IP}
GW=${VSI_GW}
VNI=${VXLAN_VNI}
PORT=${VXLAN_PORT}
MTU=${VXLAN_MTU}

# Get the VNI MAC from ens3 — br0 MUST use this MAC or VPC fabric drops traffic
VNI_MAC=\$(cat /sys/class/net/\$IFACE/address)

# Clean up existing bridge/vxlan if present
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del vxlan0 2>/dev/null || true

# Create VXLAN interface
ip link add vxlan0 type vxlan id \$VNI remote \$REMOTE_IP local \$LOCAL_IP dstport \$PORT

# Create bridge with the SAME MAC as ens3 (VPC VNI MAC)
ip link add br0 type bridge
ip link set br0 address \$VNI_MAC
ip link set vxlan0 master br0
ip link set \$IFACE master br0

# Enable ARP suppression on VXLAN interface
bridge link set dev vxlan0 neigh_suppress on

# Set MTU
ip link set vxlan0 mtu \$MTU

# Bring everything up
ip link set vxlan0 up
ip link set br0 up

# Atomically move IP: flush + add + route in rapid succession
ip addr flush dev \$IFACE
ip addr add \$LOCAL_IP/24 dev br0
ip route add default via \$GW dev br0 2>/dev/null || true

echo 'Bridge setup complete' > /tmp/vxlan-bridge-done
BRIDGESCRIPT
  chmod +x /usr/local/bin/setup-vxlan-bridge.sh
"

log_info "Running bridge setup via nohup (SSH will briefly disconnect)"
# Run the bridge script in background — SSH will drop but the script completes
ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$L2VPN_PRIVATE_IP" \
  "sudo nohup /usr/local/bin/setup-vxlan-bridge.sh > /tmp/vxlan-bridge.log 2>&1 &" 2>/dev/null || true

# Wait for bridge to complete and SSH to come back
log_info "Waiting for bridge setup to complete and SSH to recover..."
sleep 15
wait_for_ssh "$L2VPN_PRIVATE_IP"

# Verify bridge is up
BRIDGE_OK=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /tmp/vxlan-bridge-done 2>/dev/null || echo 'not done'")
if [[ "$BRIDGE_OK" == "Bridge setup complete" ]]; then
  log_pass "VXLAN bridge configured successfully"
else
  log_error "Bridge setup may have failed. Check /tmp/vxlan-bridge.log on the VSI"
  run_on_vsi "$L2VPN_PRIVATE_IP" "cat /tmp/vxlan-bridge.log"
  exit 1
fi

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
