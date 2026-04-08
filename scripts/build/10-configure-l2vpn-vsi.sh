#!/usr/bin/env bash
# Configure the L2 VPN VSI: WireGuard tunnel + VXLAN over WireGuard + Linux bridge
#
# Architecture:
#   ens3 (Subnet B) ─────────────┐
#                                 ├── br0 (VNI MAC, carries Subnet B IP)
#   vxlan0 (172.16.255.1→.2) ────┘
#     └── over wg0 (L2VPN_PRIVATE_IP → VMWARE_L2VPN_HOST_IP, encrypted UDP via TGW/classic)
#
# The VXLAN runs inside the WireGuard tunnel so the VPC fabric's
# source validation and unknown unicast rules don't apply to bridged frames.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
init

require_state L2VPN_VSI_ID L2VPN_PRIVATE_IP SECONDARY_VNI_ID VPC_ID SG_ID
if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in scripts/build/00-vpc.conf"
  exit 1
fi

# Wait for SSH access to L2 VPN VSI
wait_for_ssh "$L2VPN_PRIVATE_IP"

# Wait for cloud-init and any background apt processes to release the lock
log_info "Waiting for cloud-init and apt lock on L2 VPN VSI"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cloud-init status --wait >/dev/null 2>&1 || true
  # Kill any stale apt-get from previous runs, then wait for remaining locks
  for stale_pid in \$(fuser /var/lib/apt/lists/lock 2>/dev/null); do
    kill \"\$stale_pid\" 2>/dev/null || true
  done
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do
    sleep 2
  done
"

# Install required packages
log_info "Installing packages on L2 VPN VSI"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
    apt-get install -y -qq net-tools tcpdump arping bridge-utils wireguard-tools
"

# Get the VSI's primary interface name
VSI_IFACE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1")
log_info "VSI interface: $VSI_IFACE"

# Enable IP forwarding
log_info "Enabling IP forwarding"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  sysctl -w net.ipv4.ip_forward=1
  cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
"

# ── Step 1: WireGuard tunnel ──
log_info "Configuring WireGuard tunnel to ${VMWARE_L2VPN_HOST_IP}"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  # Generate keys if they don't exist
  if [[ ! -f /etc/wireguard/private.key ]]; then
    wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
    chmod 600 /etc/wireguard/private.key
  fi

  # Create WireGuard interface
  ip link del wg0 2>/dev/null || true
  ip link add wg0 type wireguard
  wg set wg0 listen-port ${WG_PORT} private-key /etc/wireguard/private.key
  ip addr add ${WG_VPC_IP} dev wg0
  ip link set wg0 mtu ${WG_MTU}
  ip link set wg0 up
"

VPC_PUBKEY=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /etc/wireguard/public.key")
log_info "VPC WireGuard public key: ${VPC_PUBKEY}"
save_state "VPC_WG_PUBKEY" "$VPC_PUBKEY"

# ── Step 2: VXLAN over WireGuard + bridge ──
# Write a setup script that runs via nohup (bridging ens3 drops SSH briefly)
log_info "Creating VXLAN bridge setup script"

run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /usr/local/bin/setup-vxlan-bridge.sh <<'BRIDGESCRIPT'
#!/bin/bash
set -e
IFACE=${VSI_IFACE}
VNI_MAC=\$(cat /sys/class/net/\$IFACE/address)

# Clean up
ip link del vxlan0 2>/dev/null || true
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true

# Set underlay MTU (before bridging)
ip link set \$IFACE mtu ${UNDERLAY_MTU}

# Create VXLAN over WireGuard tunnel IPs
ip link add vxlan0 type vxlan id ${VXLAN_VNI} remote ${WG_VMW_IP_PLAIN} local ${WG_VPC_IP_PLAIN} dstport ${VXLAN_PORT}
ip link set vxlan0 mtu ${VXLAN_MTU}

# Create bridge with VNI MAC (required by VPC fabric)
ip link add br0 type bridge
ip link set br0 address \$VNI_MAC
ip link set br0 mtu ${UNDERLAY_MTU}

# Bridge ens3 + vxlan0
ip link set vxlan0 master br0
ip link set \$IFACE master br0

# Enable ARP suppression on VXLAN
bridge link set dev vxlan0 neigh_suppress on

# Bring up
ip link set vxlan0 up
ip link set br0 up

# Move IP from ens3 to br0
ip addr flush dev \$IFACE
ip addr add ${L2VPN_PRIVATE_IP}/24 dev br0
ip route add default via \$(echo ${L2VPN_PRIVATE_IP} | sed 's/\\.[0-9]*\$/.1/') dev br0 2>/dev/null || true

# Overlay IP on br0 — /24 gives the kernel a source IP for ARP to VMware VMs.
# The /24 creates a connected route (192.168.10.0/24 dev br0) which is
# overridden by /32 routes maintained by the l2vpn-route-daemon service.
ip addr add 192.168.10.254/24 dev br0 2>/dev/null || true

echo 'Bridge setup complete' > /tmp/vxlan-bridge-done
BRIDGESCRIPT
  chmod +x /usr/local/bin/setup-vxlan-bridge.sh
"

log_info "Running bridge setup via nohup (SSH will briefly disconnect)"
ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$L2VPN_PRIVATE_IP" \
  "sudo nohup /usr/local/bin/setup-vxlan-bridge.sh > /tmp/vxlan-bridge.log 2>&1 &" 2>/dev/null || true

log_info "Waiting for bridge setup to complete and SSH to recover..."
sleep 15
wait_for_ssh "$L2VPN_PRIVATE_IP"

BRIDGE_OK=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /tmp/vxlan-bridge-done 2>/dev/null || echo 'not done'")
if [[ "$BRIDGE_OK" == "Bridge setup complete" ]]; then
  log_pass "VXLAN bridge configured successfully"
else
  log_error "Bridge setup may have failed. Log:"
  run_on_vsi "$L2VPN_PRIVATE_IP" "cat /tmp/vxlan-bridge.log"
  exit 1
fi

# ── Step 3: Persistence — systemd bridge service + cloud-init disable ──
# Must deploy BEFORE the route daemon, which depends on l2vpn-vsi-bridge.service.
# The bridge setup script is already at /usr/local/bin/setup-vxlan-bridge.sh (Step 2).
# Deploy the systemd unit so it runs on boot, and save the WireGuard peer config
# so setup-vxlan-bridge.sh can restore the full stack after reboot.

log_info "Deploying bridge systemd service for persistence"
GATEWAY=$(echo "${L2VPN_PRIVATE_IP}" | sed 's/\.[0-9]*$/.1/')

# Save WireGuard peer config for persistence (peer not set yet — will be updated by script 10)
run_on_vsi "$L2VPN_PRIVATE_IP" "
  mkdir -p /etc/l2ext
  cat > /etc/l2ext/l2ext.conf <<CONF
IFACE=${VSI_IFACE}
WG_PORT=${WG_PORT}
WG_LOCAL_IP=${WG_VPC_IP}
WG_REMOTE_IP_PLAIN=${WG_VMW_IP_PLAIN}
WG_LOCAL_IP_PLAIN=${WG_VPC_IP_PLAIN}
WG_MTU=${WG_MTU}
WG_PEER_PUBKEY=PENDING
WG_PEER_ENDPOINT=PENDING
WG_PEER_ALLOWED=PENDING
VXLAN_VNI=${VXLAN_VNI}
VXLAN_PORT=${VXLAN_PORT}
VXLAN_MTU=${VXLAN_MTU}
UNDERLAY_MTU=${UNDERLAY_MTU}
BRIDGE_IP=${L2VPN_PRIVATE_IP}/24
BRIDGE_OVERLAY_IP=192.168.10.254/24
GATEWAY=${GATEWAY}
VMWARE_BRIDGE_IP=192.168.10.253
TEE_DEST_IPS="192.168.10.253"
CONF
"

# Deploy persistent setup script
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /usr/local/bin/setup-vxlan-bridge.sh <<'BRIDGESCRIPT'
#!/bin/bash
set -e
source /etc/l2ext/l2ext.conf

VNI_MAC=\$(cat /sys/class/net/\$IFACE/address)

sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv4.conf.all.send_redirects=0

ip link del vxlan0 2>/dev/null || true
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del wg0 2>/dev/null || true

# WireGuard (skip if peer not configured yet)
ip link add wg0 type wireguard
wg set wg0 listen-port \$WG_PORT private-key /etc/wireguard/private.key
ip addr add \$WG_LOCAL_IP dev wg0
ip link set wg0 mtu \$WG_MTU
ip link set wg0 up
if [[ \"\$WG_PEER_PUBKEY\" != \"PENDING\" ]]; then
  wg set wg0 peer \$WG_PEER_PUBKEY endpoint \$WG_PEER_ENDPOINT \
    allowed-ips \$WG_PEER_ALLOWED persistent-keepalive 25
fi

ip link add vxlan0 type vxlan id \$VXLAN_VNI remote \$WG_REMOTE_IP_PLAIN local \$WG_LOCAL_IP_PLAIN dstport \$VXLAN_PORT
ip link set vxlan0 mtu \$VXLAN_MTU

ip link set \$IFACE mtu \$UNDERLAY_MTU
ip link add br0 type bridge
ip link set br0 address \$VNI_MAC
ip link set br0 mtu \$UNDERLAY_MTU
ip link set vxlan0 master br0
ip link set \$IFACE master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 up
ip link set br0 up

ip addr flush dev \$IFACE
ip addr add \$BRIDGE_IP dev br0
ip addr add \$BRIDGE_OVERLAY_IP dev br0 2>/dev/null || true

# ── Routing ──
# Default route via VMware bridge — all forwarded internet traffic goes through
# the tunnel to VMware T1/T0. Management traffic uses explicit routes via VPC.
ip route add default via \$VMWARE_BRIDGE_IP dev br0 2>/dev/null || true
ip route add 10.0.0.0/8 via \$GATEWAY dev br0 2>/dev/null || true
ip route add 161.26.0.0/16 via \$GATEWAY dev br0 2>/dev/null || true
ip route add 166.8.0.0/14 via \$GATEWAY dev br0 2>/dev/null || true
ip route add 169.254.169.254/32 via \$GATEWAY dev br0 2>/dev/null || true

sysctl -w net.ipv4.conf.br0.send_redirects=0

# Enable proxy ARP on br0 so VMware hosts can resolve VPC VSI IPs.
# The /32 routes via the Subnet A interface (ens9) allow proxy ARP to
# respond on br0 with the bridge MAC, enabling the return path.
sysctl -w net.ipv4.conf.br0.proxy_arp=1

# Remove the kernel's auto-created /24 route on ALL Subnet A interfaces.
# Without this, the ens9 route takes priority over br0 for 192.168.10.0/24
# and TEE'd packets loop back through VPC instead of reaching VMware.
# With multi-VNI, there may be multiple Subnet A interfaces (ens9, ens10, ...).
SUBNET_A_IFACE=\"\"
for sa_iface in \$(ip -o link show | awk -F': ' '/^[0-9]+: ens/{print \$2}' | grep -v \"\$IFACE\"); do
  ip route del 192.168.10.0/24 dev \$sa_iface 2>/dev/null || true
  ip link set \$sa_iface up 2>/dev/null || true
  # First Subnet A interface is the primary (used for /32 routes and static TEE+DROP)
  if [[ -z \"\$SUBNET_A_IFACE\" ]]; then
    SUBNET_A_IFACE=\"\$sa_iface\"
  fi
done

# ── Policy routing for internet replies ──
# Internet replies (src not in 192.168.10.0/24) arriving on br0 via the tunnel
# must return via Subnet B gateway for symmetric VPC paths. Without this, VPC
# drops TCP replies that arrive on ens9 (different interface than the request).
# VMware VM replies (src in 192.168.10.0/24) are NOT marked — they use ens9.
ip route add default via \$GATEWAY dev br0 table 200 2>/dev/null || true
ip rule add fwmark 200 table 200 priority 100 2>/dev/null || true
iptables -t mangle -C PREROUTING -i br0 ! -s 192.168.10.0/24 -d 192.168.10.0/24 -j MARK --set-mark 200 2>/dev/null || \
  iptables -t mangle -A PREROUTING -i br0 ! -s 192.168.10.0/24 -d 192.168.10.0/24 -j MARK --set-mark 200

# ── TEE+DROP for same-subnet forwarding ──
# VPC fabric delivers packets for reserved VMware IPs to the Subnet A NIC (ens9).
# TEE copies each packet to the VMware bridge via br0/vxlan0, then DROP discards
# the local copy so the kernel never accepts it.
# Static IPs (bridge gateway .253) come from TEE_DEST_IPS.
# Auto-managed VM IPs come from the daemon state file.
if [[ -n \"\$SUBNET_A_IFACE\" ]]; then
  # Pre-populate ARP for VMware bridge
  ping -c1 -W3 \$VMWARE_BRIDGE_IP >/dev/null 2>&1 || true

  # Static infrastructure IPs
  for dst_ip in \$TEE_DEST_IPS; do
    iptables -t mangle -C PREROUTING -i \$SUBNET_A_IFACE -d \$dst_ip -j TEE --gateway \$VMWARE_BRIDGE_IP 2>/dev/null || \
      iptables -t mangle -A PREROUTING -i \$SUBNET_A_IFACE -d \$dst_ip -j TEE --gateway \$VMWARE_BRIDGE_IP
    iptables -t mangle -C PREROUTING -i \$SUBNET_A_IFACE -d \$dst_ip -j DROP 2>/dev/null || \
      iptables -t mangle -A PREROUTING -i \$SUBNET_A_IFACE -d \$dst_ip -j DROP
  done

  # Auto-managed VMware VM IPs (discovered by route daemon, persisted for boot).
  # State format: IP:VNI_ID:IFACE (multi-VNI) or plain IP (legacy, uses first iface).
  if [[ -f /var/lib/l2ext/vmware-ips.state ]]; then
    while IFS=: read -r auto_ip auto_vni auto_iface; do
      [[ -z \"\$auto_ip\" ]] && continue
      # Backward-compatible: if no iface field, use primary Subnet A interface
      [[ -z \"\$auto_iface\" ]] && auto_iface=\"\$SUBNET_A_IFACE\"
      iptables -t mangle -C PREROUTING -i \$auto_iface -d \$auto_ip -j TEE --gateway \$VMWARE_BRIDGE_IP 2>/dev/null || \
        iptables -t mangle -A PREROUTING -i \$auto_iface -d \$auto_ip -j TEE --gateway \$VMWARE_BRIDGE_IP
      iptables -t mangle -C PREROUTING -i \$auto_iface -d \$auto_ip -j DROP 2>/dev/null || \
        iptables -t mangle -A PREROUTING -i \$auto_iface -d \$auto_ip -j DROP
    done < /var/lib/l2ext/vmware-ips.state
  fi
fi

echo \"L2 extension bridge setup complete at \$(date)\"
BRIDGESCRIPT
  chmod +x /usr/local/bin/setup-vxlan-bridge.sh
"

# Deploy systemd unit
download_to_vsi "$L2VPN_PRIVATE_IP" "scripts/build/l2vpn-vsi-bridge.service" "/etc/systemd/system/l2vpn-vsi-bridge.service"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  systemctl daemon-reload
  systemctl enable l2vpn-vsi-bridge.service
"
log_pass "Bridge systemd service enabled"

# Disable cloud-init network config
run_on_vsi "$L2VPN_PRIVATE_IP" "
  echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
"
log_info "Cloud-init network config disabled"

# ── Step 4: Deploy /32 route reconciliation daemon ──
# The daemon polls VPC API every 60s and maintains /32 return routes for all
# Subnet A VSIs. Authenticates via trusted profile (instance identity, no API key).
# /32 routes are more specific than the /24 dev br0, so they win for VPC IPs.
# VMware IPs (not in the /32 list) still use the /24 dev br0 → ARP via vxlan0.

log_info "Deploying route and VMware IP reconciliation daemon"
GATEWAY=$(echo "${L2VPN_PRIVATE_IP}" | sed 's/\.[0-9]*$/.1/')

# Resolve resource group ID from VPC (needed for daemon VNI creation)
RESOURCE_GROUP_ID=$(vpc_api GET "/v1/vpcs/${VPC_ID}" | jq -r '.resource_group.id')
log_info "Resource group: ${RESOURCE_GROUP_ID}"

if [[ -z "${TRUSTED_PROFILE_ID:-}" ]]; then
  log_error "TRUSTED_PROFILE_ID not set — run scripts/build/07-trusted-profile.sh first"
  exit 1
fi

# Write daemon config
run_on_vsi "$L2VPN_PRIVATE_IP" "
  mkdir -p /var/lib/l2ext
  cat > /etc/l2vpn-route-daemon.conf <<CONF
SUBNET_A_ID=${SUBNET_A_ID}
SUBNET_A_IFACE=${SECONDARY_IFACE}
REGION=${REGION}
POLL_INTERVAL=60
TRUSTED_PROFILE_ID=${TRUSTED_PROFILE_ID}
SECONDARY_VNI_ID=${SECONDARY_VNI_ID}
VMWARE_BRIDGE_IP=192.168.10.253
BRIDGE_OVERLAY_IP=192.168.10.254
BRIDGE_IFACE=br0
MAX_VNI_SECONDARY_IPS=7
STATIC_RESERVED_IPS=\"192.168.10.253 192.168.10.254\"
STALE_CYCLES_BEFORE_CLEANUP=5
SG_ID=${SG_ID}
RESOURCE_GROUP_ID=${RESOURCE_GROUP_ID}
MAX_SUBNET_A_VNIS=4
CONF
"

# Deploy daemon script
download_to_vsi "$L2VPN_PRIVATE_IP" "scripts/build/l2vpn-route-daemon.sh" "/usr/local/bin/l2vpn-route-daemon.sh"
run_on_vsi "$L2VPN_PRIVATE_IP" "chmod +x /usr/local/bin/l2vpn-route-daemon.sh"

# Deploy and enable systemd unit
download_to_vsi "$L2VPN_PRIVATE_IP" "scripts/build/l2vpn-route-daemon.service" "/etc/systemd/system/l2vpn-route-daemon.service"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  systemctl daemon-reload
  systemctl enable l2vpn-route-daemon
  systemctl restart l2vpn-route-daemon
"

# Wait for first reconciliation cycle
log_info "Waiting for initial route reconciliation..."
sleep 10

ROUTE_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show | grep -c 'dev ${SECONDARY_IFACE} scope link'" 2>/dev/null || echo "0")
DAEMON_STATUS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "systemctl is-active l2vpn-route-daemon" 2>/dev/null || echo "unknown")

if [[ "$DAEMON_STATUS" == "active" ]]; then
  log_pass "Route daemon running — ${ROUTE_COUNT} /32 routes active"
else
  log_warn "Route daemon status: ${DAEMON_STATUS} — check journalctl -u l2vpn-route-daemon"
fi

# ── Step 4: TEE+DROP for static infrastructure IPs ──
# The bridge gateway (.253) needs TEE+DROP at boot. VMware VM IPs (.50, .60, etc.)
# are auto-managed by the route daemon which discovers them from the bridge
# neighbor table and creates VNI reservations + TEE+DROP rules dynamically.

log_info "Configuring TEE+DROP iptables rules for bridge gateway"

# Detect secondary interface name (Subnet A NIC)
SECONDARY_IFACE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | grep -v '${VSI_IFACE}' | head -1")
log_info "Secondary interface (Subnet A): $SECONDARY_IFACE"

run_on_vsi "$L2VPN_PRIVATE_IP" "
  # Pre-populate ARP for VMware bridge so TEE knows the MAC
  ping -c1 -W3 192.168.10.253 >/dev/null 2>&1 || true

  # Flush existing TEE+DROP rules and rebuild
  iptables -t mangle -F PREROUTING 2>/dev/null || true

  # Restore policy routing mark rule (destroyed by flush above)
  iptables -t mangle -A PREROUTING -i br0 ! -s 192.168.10.0/24 -d 192.168.10.0/24 -j MARK --set-mark 200

  # TEE+DROP for bridge gateway only — VM IPs handled by route daemon
  iptables -t mangle -A PREROUTING -i ${SECONDARY_IFACE} -d 192.168.10.253 -j TEE --gateway 192.168.10.253
  iptables -t mangle -A PREROUTING -i ${SECONDARY_IFACE} -d 192.168.10.253 -j DROP

  # Restore auto-managed VM IP rules from daemon state file (IP:VNI_ID:IFACE format)
  if [[ -f /var/lib/l2ext/vmware-ips.state ]]; then
    while IFS=: read -r auto_ip auto_vni auto_iface; do
      [[ -z \"\$auto_ip\" ]] && continue
      [[ -z \"\$auto_iface\" ]] && auto_iface=\"${SECONDARY_IFACE}\"
      iptables -t mangle -A PREROUTING -i \${auto_iface} -d \${auto_ip} -j TEE --gateway 192.168.10.253
      iptables -t mangle -A PREROUTING -i \${auto_iface} -d \${auto_ip} -j DROP
    done < /var/lib/l2ext/vmware-ips.state
  fi

  # Disable ICMP redirects (causes first-packet loss on bridged paths)
  sysctl -w net.ipv4.conf.all.send_redirects=0 >/dev/null
  sysctl -w net.ipv4.conf.br0.send_redirects=0 >/dev/null
  grep -q send_redirects /etc/sysctl.d/99-l2ext.conf 2>/dev/null || cat >> /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.br0.send_redirects=0
SYSCTL
"

RULE_COUNT=$(run_on_vsi "$L2VPN_PRIVATE_IP" "iptables -t mangle -L PREROUTING -n 2>/dev/null | grep -c TEE" || echo "0")
log_pass "TEE+DROP configured: ${RULE_COUNT} TEE rules on ${SECONDARY_IFACE}"

log_info "L2 VPN VSI configuration complete"
log_info "  WireGuard: ${L2VPN_PRIVATE_IP} → ${VMWARE_L2VPN_HOST_IP} (port ${WG_PORT})"
log_info "  VXLAN: ${WG_VPC_IP_PLAIN} → ${WG_VMW_IP_PLAIN} (VNI ${VXLAN_VNI}, over WireGuard)"
log_info "  Bridge: br0 = ${VSI_IFACE} + vxlan0 (VNI MAC)"
log_info "  ARP suppression: enabled"
log_info "  TEE+DROP: ${SECONDARY_IFACE} → br0/vxlan0 for VMware IPs"
log_info ""
log_info "VPC WireGuard public key (needed for script 11):"
log_info "  ${VPC_PUBKEY}"
