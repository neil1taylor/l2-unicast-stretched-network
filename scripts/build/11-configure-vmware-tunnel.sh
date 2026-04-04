#!/usr/bin/env bash
# Configure VMware L2 VPN Host: WireGuard tunnel + VXLAN over WireGuard + Linux bridge
#
# L2 VPN Host has two NICs:
#   ens192: classic VLAN (10.134.159.122) — carries WireGuard-encrypted VXLAN via BCR/TGW
#   ens224: workload segment (192.168.10.0/24) — bridged with vxlan0
#
# Architecture:
#   ens224 (workload, 192.168.10.253) ──┐
#                                       ├── br0 (carries 192.168.10.253/24)
#   vxlan0 (172.16.255.2→.1) ─────────┘
#     └── over wg0 (VMWARE_L2VPN_HOST_IP → L2VPN_PRIVATE_IP, encrypted UDP via BCR/TGW)
#
# Must run AFTER script 10 (needs VPC WireGuard public key from state).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ssh.sh"
load_env
load_config
load_state

require_state L2VPN_PRIVATE_IP VPC_WG_PUBKEY

VMW_HOST="${VMWARE_L2VPN_HOST_IP}"
SSH_USER="${VMWARE_SSH_USER:-ubuntu}"

# govc environment for VMware VM guest operations (static ARP on vm-a, vm-b)
if command -v govc &>/dev/null; then
  export GOVC_URL="https://${vCenter_IP_address}"
  export GOVC_USERNAME="${vCenter_username}"
  export GOVC_PASSWORD="${vCenter_password}"
  export GOVC_INSECURE=1
  export GOVC_DATACENTER=""
  GOVC_DATACENTER=$(govc ls / 2>/dev/null | head -1 | sed 's|/||')
  export GOVC_DATACENTER
fi

# SSH to VMware via L2 VPN VSI — Mac can't reach VMware classic VLAN directly,
# must go through VPC (which routes via TGW to VMware management segment)
run_on_vmware() {
  local attempt
  for attempt in 1 2 3 4 5; do
    if ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" "${SSH_USER}@${VMW_HOST}" "sudo bash -s"; then
      return 0
    fi
    log_warn "SSH to VMware failed (attempt $attempt/5), retrying in 10s..."
    sleep 10
  done
  log_error "SSH to VMware failed after 5 attempts"
  return 1
}

log_info "Configuring WireGuard + VXLAN bridge on VMware L2 VPN Host ($VMW_HOST)"

# ── Step 1: Install packages ──
log_info "Installing packages"
run_on_vmware <<'REMOTE'
echo "nameserver 8.8.8.8" > /etc/resolv.conf
DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>/dev/null
apt-get install -y -qq net-tools tcpdump arping bridge-utils wireguard-tools 2>/dev/null
REMOTE

if ! ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" "${SSH_USER}@${VMW_HOST}" "which wg" &>/dev/null; then
  log_info "Direct install failed, transferring packages via VPC VSI"
  run_on_vsi "$L2VPN_PRIVATE_IP" "apt-get download -qq wireguard-tools bridge-utils 2>/dev/null"
  for deb in wireguard-tools bridge-utils; do
    ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$L2VPN_PRIVATE_IP" "cat ${deb}*.deb" | \
      ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" "${SSH_USER}@${VMW_HOST}" \
        "sudo bash -c 'cat > /tmp/${deb}.deb && dpkg -i /tmp/${deb}.deb'" 2>/dev/null
  done
fi

# ── Step 2: WireGuard tunnel ──
log_info "Configuring WireGuard tunnel to VPC (${L2VPN_PRIVATE_IP})"
run_on_vmware <<REMOTE
if [[ ! -f /etc/wireguard/private.key ]]; then
  wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
  chmod 600 /etc/wireguard/private.key
fi

ip link del wg0 2>/dev/null || true
ip link add wg0 type wireguard
wg set wg0 listen-port ${WG_PORT} private-key /etc/wireguard/private.key
ip addr add ${WG_VMW_IP} dev wg0
ip link set wg0 mtu ${WG_MTU}
ip link set wg0 up

wg set wg0 peer ${VPC_WG_PUBKEY} endpoint ${L2VPN_PRIVATE_IP}:${WG_PORT} \
  allowed-ips ${WG_VPC_IP_PLAIN}/32,192.168.10.0/24,${SUBNET_B_CIDR} \
  persistent-keepalive 25

sysctl -w net.ipv4.ip_forward=1
cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
REMOTE

# Get VMware pubkey and add as peer on VPC side
VMW_PUBKEY=""
for _attempt in 1 2 3 4 5; do
  VMW_PUBKEY=$(ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" "${SSH_USER}@${VMW_HOST}" "sudo cat /etc/wireguard/public.key" 2>/dev/null) || true
  [[ -n "$VMW_PUBKEY" ]] && break
  log_warn "Failed to retrieve VMware pubkey (attempt $_attempt/5), retrying in 10s..."
  sleep 10
done
if [[ -z "$VMW_PUBKEY" ]]; then
  log_error "Could not retrieve VMware WireGuard public key after 5 attempts"
  exit 1
fi
log_info "VMware WireGuard public key: ${VMW_PUBKEY}"
save_state "VMW_WG_PUBKEY" "$VMW_PUBKEY"

run_on_vsi "$L2VPN_PRIVATE_IP" "
  wg set wg0 peer ${VMW_PUBKEY} endpoint ${VMWARE_L2VPN_HOST_IP}:${WG_PORT} \
    allowed-ips ${WG_VMW_IP_PLAIN}/32,192.168.10.0/24,${SUBNET_B_CIDR} \
    persistent-keepalive 25
"

# Update persistence config with real peer info (was PENDING during script 10)
run_on_vsi "$L2VPN_PRIVATE_IP" "
  sed -i 's|^WG_PEER_PUBKEY=.*|WG_PEER_PUBKEY=${VMW_PUBKEY}|' /etc/l2ext/l2ext.conf
  sed -i 's|^WG_PEER_ENDPOINT=.*|WG_PEER_ENDPOINT=${VMWARE_L2VPN_HOST_IP}:${WG_PORT}|' /etc/l2ext/l2ext.conf
  sed -i 's|^WG_PEER_ALLOWED=.*|WG_PEER_ALLOWED=${WG_VMW_IP_PLAIN}/32,192.168.10.0/24,${SUBNET_B_CIDR}|' /etc/l2ext/l2ext.conf
"
log_info "Updated persistence config with WireGuard peer"

# Verify WireGuard tunnel
log_info "Verifying WireGuard tunnel..."
sleep 5
WG_PING=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ping -c 3 -W 5 ${WG_VMW_IP_PLAIN} 2>&1")
if echo "$WG_PING" | grep -q "0% packet loss"; then
  log_pass "WireGuard tunnel UP"
else
  log_error "WireGuard tunnel failed"
  echo "$WG_PING"
  exit 1
fi

# ── Step 3: VXLAN over WireGuard + bridge ──
log_info "Configuring VXLAN bridge on VMware L2 VPN Host"

VMW_IFACE="ens224"

run_on_vmware <<REMOTE
IFACE=${VMW_IFACE}

# Get workload NIC MAC — br0 MUST use this MAC or NSX drops frames
IFACE_MAC=\$(cat /sys/class/net/\$IFACE/address)

ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del vxlan0 2>/dev/null || true

# Set underlay MTU (before bridging)
ip link set \$IFACE mtu ${UNDERLAY_MTU}

ip link add vxlan0 type vxlan id ${VXLAN_VNI} remote ${WG_VPC_IP_PLAIN} local ${WG_VMW_IP_PLAIN} dstport ${VXLAN_PORT}
ip link set vxlan0 mtu ${VXLAN_MTU}

# Create bridge with workload NIC MAC (required by NSX — same as VPC VNI MAC requirement)
ip link add br0 type bridge
ip link set br0 address \$IFACE_MAC
ip link set br0 mtu ${UNDERLAY_MTU}

ip link set vxlan0 master br0
ip link set \$IFACE master br0
bridge link set dev vxlan0 neigh_suppress on

ip link set vxlan0 up
ip link set br0 up

ip addr flush dev \$IFACE
ip addr add 192.168.10.253/24 dev br0
ip route add default via 192.168.10.1 dev br0 2>/dev/null || true
REMOTE

log_info "Verifying VMware bridge..."
BRIDGE_CHECK=$(ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" "${SSH_USER}@${VMW_HOST}" \
  "sudo bridge link show && echo '---' && sudo ip -br addr show" 2>/dev/null)
echo "$BRIDGE_CHECK"

# ── Step 4: Static ARP entries + send_redirects on VMware side ──
# Linux proxy_arp doesn't work when ARP arrives and exits on the same interface (br0).
# VMware VMs need to know the MAC for VPC Subnet A VSIs — the VPC br0 MAC.
# Static ARP entries on the L2 VPN Host and each VM solve this.

log_info "Configuring static ARP entries for VPC Subnet A VSIs"

VPC_BR0_MAC=$(run_on_vsi "$L2VPN_PRIVATE_IP" "cat /sys/class/net/br0/address")
log_info "VPC br0 MAC: $VPC_BR0_MAC"

SUBNET_A_IPS=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip route show | grep '/32 via' | awk '{print \$1}' | sed 's|/32||'" 2>/dev/null)

# Static ARP on L2 VPN Host
for vsi_ip in $SUBNET_A_IPS; do
  run_on_vmware <<REMOTE
ip neigh replace ${vsi_ip} lladdr ${VPC_BR0_MAC} dev br0 nud permanent
REMOTE
  log_info "  L2VPN Host: static ARP ${vsi_ip} → ${VPC_BR0_MAC}"
done

# Disable ICMP redirects on L2 VPN Host
run_on_vmware <<'REMOTE'
sysctl -w net.ipv4.conf.all.send_redirects=0 >/dev/null
sysctl -w net.ipv4.conf.br0.send_redirects=0 >/dev/null
grep -q send_redirects /etc/sysctl.d/99-l2ext.conf 2>/dev/null || cat >> /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.conf.all.send_redirects=0
net.ipv4.conf.br0.send_redirects=0
SYSCTL
REMOTE

# Static ARP on VMware workload VMs (via govc if available)
if command -v govc &>/dev/null; then
  for vm_name in "${VMWARE_VM_A_NAME}" "${VMWARE_VM_B_NAME}"; do
    for vsi_ip in $SUBNET_A_IPS; do
      govc guest.run -vm "$vm_name" -l "ubuntu:Passw0rd!" \
        "sudo ip neigh replace ${vsi_ip} lladdr ${VPC_BR0_MAC} dev ens192 nud permanent" 2>/dev/null && \
        log_info "  ${vm_name}: static ARP ${vsi_ip} → ${VPC_BR0_MAC}" || \
        log_warn "  ${vm_name}: govc failed for ${vsi_ip} — add static ARP manually"
    done
  done
else
  log_warn "govc not available — add static ARP entries on VMware VMs manually"
fi

log_pass "VMware-side VXLAN bridge configured"
log_info "  WireGuard: ${VMW_HOST} → ${L2VPN_PRIVATE_IP} (port ${WG_PORT})"
log_info "  VXLAN: ${WG_VMW_IP_PLAIN} → ${WG_VPC_IP_PLAIN} (VNI ${VXLAN_VNI}, over WireGuard)"
log_info "  Bridge: br0 = ${VMW_IFACE} + vxlan0"
log_info "  ARP suppression: enabled"
log_info "  Static ARP: VPC Subnet A VSIs → VPC br0 MAC on all VMware hosts"
