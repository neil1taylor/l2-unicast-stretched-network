#!/usr/bin/env bash
# Configure the L2 VPN VSI: GRE tunnel, proxy ARP, static routes, FRR BGP

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/ibmcloud.sh"
source "${SCRIPT_DIR}/../lib/ssh.sh"
init

if [[ -z "${VMWARE_L2VPN_HOST_IP:-}" ]]; then
  log_error "VMWARE_L2VPN_HOST_IP not set in config/vpc.conf"
  exit 1
fi
if [[ -z "${VMWARE_VM_A_MAC:-}" || -z "${VMWARE_VM_B_MAC:-}" ]]; then
  log_error "VMWARE_VM_A_MAC and VMWARE_VM_B_MAC must be set in config/vpc.conf"
  exit 1
fi

# Wait for SSH access to L2 VPN VSI
wait_for_ssh "$L2VPN_PRIVATE_IP"

# Install required packages
log_info "Installing packages on L2 VPN VSI"
run_on_vsi "$L2VPN_PRIVATE_IP" "DEBIAN_FRONTEND=noninteractive apt-get update -qq && apt-get install -y -qq net-tools tcpdump arping frr"

# Get the VSI's primary interface name and private IP
VSI_IFACE=$(run_on_vsi "$L2VPN_PRIVATE_IP" "ip -o link show | awk -F': ' '/^[0-9]+: e/{print \$2}' | head -1")
VSI_LOCAL_IP=$(run_on_vsi "$L2VPN_PRIVATE_IP" "hostname -I | awk '{print \$1}'")
log_info "VSI interface: $VSI_IFACE, local IP: $VSI_LOCAL_IP"

# Create GRE tunnel
log_info "Creating GRE tunnel to ${VMWARE_L2VPN_HOST_IP}"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  # Remove existing tunnel if present
  ip tunnel del tun0 2>/dev/null || true

  # Create GRE tunnel
  ip tunnel add tun0 mode gre \
    remote ${VMWARE_L2VPN_HOST_IP} \
    local ${VSI_LOCAL_IP} \
    ttl 255

  ip link set tun0 up
  ip addr add ${TUNNEL_LOCAL_IP}/30 dev tun0
  ip link set tun0 mtu ${TUNNEL_MTU}
"

# Enable proxy ARP and IP forwarding
log_info "Enabling proxy ARP and IP forwarding"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  sysctl -w net.ipv4.conf.${VSI_IFACE}.proxy_arp=1
  sysctl -w net.ipv4.conf.all.proxy_arp=1
  sysctl -w net.ipv4.ip_forward=1

  # Persist across reboots
  cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.conf.${VSI_IFACE}.proxy_arp=1
net.ipv4.conf.all.proxy_arp=1
net.ipv4.ip_forward=1
SYSCTL
"

# Static ARP entries and /32 routes for on-prem VMs
log_info "Adding static ARP entries for on-prem VMs"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  ip neigh replace ${VMWARE_VM_A_IP} lladdr ${VMWARE_VM_A_MAC} dev tun0
  ip route replace ${VMWARE_VM_A_IP}/32 dev tun0

  ip neigh replace ${VMWARE_VM_B_IP} lladdr ${VMWARE_VM_B_MAC} dev tun0
  ip route replace ${VMWARE_VM_B_IP}/32 dev tun0
"

# Configure FRR BGP
log_info "Configuring FRR BGP"
scp_to_vsi "$L2VPN_PRIVATE_IP" "${PROJECT_ROOT}/config/frr-vpc.conf" "/tmp/frr.conf"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cp /tmp/frr.conf /etc/frr/frr.conf
  chown frr:frr /etc/frr/frr.conf
  sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons
  systemctl restart frr
  systemctl enable frr
"

# Persist GRE tunnel across reboots
log_info "Persisting GRE tunnel configuration"
run_on_vsi "$L2VPN_PRIVATE_IP" "
  cat > /etc/network/if-up.d/gre-tunnel <<'SCRIPT'
#!/bin/bash
if [ \"\$IFACE\" = \"${VSI_IFACE}\" ]; then
  ip tunnel add tun0 mode gre remote ${VMWARE_L2VPN_HOST_IP} local ${VSI_LOCAL_IP} ttl 255 2>/dev/null || true
  ip link set tun0 up 2>/dev/null || true
  ip addr add ${TUNNEL_LOCAL_IP}/30 dev tun0 2>/dev/null || true
  ip link set tun0 mtu ${TUNNEL_MTU} 2>/dev/null || true
  ip neigh replace ${VMWARE_VM_A_IP} lladdr ${VMWARE_VM_A_MAC} dev tun0 2>/dev/null || true
  ip route replace ${VMWARE_VM_A_IP}/32 dev tun0 2>/dev/null || true
  ip neigh replace ${VMWARE_VM_B_IP} lladdr ${VMWARE_VM_B_MAC} dev tun0 2>/dev/null || true
  ip route replace ${VMWARE_VM_B_IP}/32 dev tun0 2>/dev/null || true
fi
SCRIPT
  chmod +x /etc/network/if-up.d/gre-tunnel
"

log_info "L2 VPN VSI configuration complete"
log_info "  GRE tunnel: ${VSI_LOCAL_IP} → ${VMWARE_L2VPN_HOST_IP}"
log_info "  Tunnel IPs: ${TUNNEL_LOCAL_IP}/30"
log_info "  MTU: ${TUNNEL_MTU}"
log_info "  Proxy ARP: enabled"
log_info "  BGP: AS ${BGP_LOCAL_AS}, peer ${TUNNEL_REMOTE_IP} (AS ${BGP_REMOTE_AS})"
