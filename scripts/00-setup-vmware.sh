#!/usr/bin/env bash
# Create NSX-T segment, upload Ubuntu cloud OVA, deploy L2 VPN Host + test VMs

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
load_env
load_config
ensure_state_dir
check_prereqs
require_cmd govc

# ── govc environment ──
export GOVC_URL="https://${vCenter_IP_address}"
export GOVC_USERNAME="${vCenter_username}"
export GOVC_PASSWORD="${vCenter_password}"
export GOVC_INSECURE=1
export GOVC_DATASTORE="vsanDatastore"
export GOVC_RESOURCE_POOL="/IBMCloud/host/vcsvsan/Resources"
export GOVC_DATACENTER=""

# ── NSX auth ──
NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
NSX_URL="https://${NSX_Manager_IP_address}"

nsx_api() {
  local method="$1" path="$2"
  shift 2
  curl -sk -X "$method" "${NSX_URL}${path}" \
    -H "Authorization: Basic $NSX_AUTH" \
    -H "Content-Type: application/json" \
    "$@"
}

# ── Discover datacenter ──
GOVC_DATACENTER=$(govc ls / | head -1 | sed 's|/||')
export GOVC_DATACENTER
log_info "Datacenter: $GOVC_DATACENTER"

# ═══════════════════════════════════════════════════
# Step 1: Create NSX-T overlay segment (192.168.10.0/24)
# ═══════════════════════════════════════════════════
SEGMENT_NAME="l2ext-192-168-10-0"
SEGMENT_GW="192.168.10.1/24"
T1_GATEWAY="T1-workload-vcsvsan"
OVERLAY_TZ="vcsvsan-tz-vm-overlay"

log_info "Checking for existing segment '$SEGMENT_NAME'"
EXISTING=$(nsx_api GET "/policy/api/v1/infra/segments/${SEGMENT_NAME}" 2>/dev/null | jq -r '.id // empty')

if [[ -n "$EXISTING" ]]; then
  log_info "Segment '$SEGMENT_NAME' already exists"
else
  log_info "Creating NSX-T overlay segment: $SEGMENT_NAME ($SEGMENT_GW)"

  # Get overlay transport zone path
  TZ_PATH=$(nsx_api GET "/policy/api/v1/infra/sites/default/enforcement-points/default/transport-zones" | \
    jq -r ".results[] | select(.display_name==\"$OVERLAY_TZ\") | .path")

  if [[ -z "$TZ_PATH" ]]; then
    log_error "Transport zone '$OVERLAY_TZ' not found"
    exit 1
  fi

  nsx_api PATCH "/policy/api/v1/infra/segments/${SEGMENT_NAME}" -d "{
    \"display_name\": \"${SEGMENT_NAME}\",
    \"connectivity_path\": \"/infra/tier-1s/${T1_GATEWAY}\",
    \"transport_zone_path\": \"${TZ_PATH}\",
    \"subnets\": [{
      \"gateway_address\": \"${SEGMENT_GW}\"
    }]
  }"

  # Verify
  sleep 5
  VERIFY=$(nsx_api GET "/policy/api/v1/infra/segments/${SEGMENT_NAME}" | jq -r '.id // empty')
  if [[ -n "$VERIFY" ]]; then
    log_pass "Segment created: $SEGMENT_NAME"
  else
    log_error "Failed to create segment"
    exit 1
  fi
fi
save_state "NSX_SEGMENT_NAME" "$SEGMENT_NAME"

# Wait for the segment to appear in vCenter as a network
log_info "Waiting for segment to appear as a vCenter network..."
NETWORK_FOUND=false
for i in $(seq 1 30); do
  if govc ls network/ 2>/dev/null | grep -q "$SEGMENT_NAME"; then
    NETWORK_FOUND=true
    break
  fi
  sleep 5
done

if [[ "$NETWORK_FOUND" == "true" ]]; then
  log_pass "Segment visible in vCenter as network"
else
  log_warn "Segment not yet visible in vCenter — may need more time"
fi

# ═══════════════════════════════════════════════════
# Step 2: Download Ubuntu cloud OVA
# ═══════════════════════════════════════════════════
OVA_URL="https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.ova"
OVA_FILE="${STATE_DIR}/ubuntu-22.04-cloud.ova"

if [[ -f "$OVA_FILE" ]]; then
  log_info "Ubuntu OVA already downloaded"
else
  log_info "Downloading Ubuntu 22.04 cloud OVA (~600MB)..."
  curl -L -o "$OVA_FILE" "$OVA_URL"
  log_pass "OVA downloaded to $OVA_FILE"
fi

# ═══════════════════════════════════════════════════
# Step 3: Deploy VMs from OVA
# ═══════════════════════════════════════════════════

deploy_vm() {
  local vm_name="$1" vm_ip="$2" role="$3"

  # Check if VM already exists (govc returns empty output for non-existent VMs)
  local vm_check
  vm_check=$(govc vm.info "$vm_name" 2>/dev/null)
  if [[ -n "$vm_check" ]]; then
    log_info "VM '$vm_name' already exists"
    return
  fi

  log_info "Deploying VM: $vm_name (IP: $vm_ip, role: $role)"

  # Import OVA
  govc import.ova \
    -name "$vm_name" \
    -net "$SEGMENT_NAME" \
    "$OVA_FILE"

  # Resize: 2 CPU, 4GB RAM, 20GB disk
  govc vm.change -vm "$vm_name" \
    -c 2 -m 4096

  # Set cloud-init userdata via guestinfo
  local userdata
  userdata=$(cat <<CLOUDINIT
#cloud-config
hostname: ${vm_name}
users:
  - name: root
    lock_passwd: false
    hashed_passwd: '\$6\$rounds=4096\$saltsalt\$hashed'
    ssh_authorized_keys:
      - $(cat "${STATE_DIR}/l2ext_key.pub" 2>/dev/null || echo "ssh-ed25519 PLACEHOLDER")
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    ssh_authorized_keys:
      - $(cat "${STATE_DIR}/l2ext_key.pub" 2>/dev/null || echo "ssh-ed25519 PLACEHOLDER")
write_files:
  - path: /etc/netplan/99-static.yaml
    content: |
      network:
        version: 2
        ethernets:
          ens192:
            addresses:
              - ${vm_ip}/24
            gateway4: 192.168.10.1
            nameservers:
              addresses: [8.8.8.8]
runcmd:
  - netplan apply
CLOUDINIT
)

  local userdata_b64
  userdata_b64=$(echo "$userdata" | base64)

  govc vm.change -vm "$vm_name" \
    -e "guestinfo.userdata=${userdata_b64}" \
    -e "guestinfo.userdata.encoding=base64" \
    -e "guestinfo.metadata.encoding=base64"

  # Set metadata (instance-id required for cloud-init)
  local metadata
  metadata=$(cat <<META
instance-id: ${vm_name}
local-hostname: ${vm_name}
META
)
  local metadata_b64
  metadata_b64=$(echo "$metadata" | base64)

  govc vm.change -vm "$vm_name" \
    -e "guestinfo.metadata=${metadata_b64}"

  # Power on
  govc vm.power -on "$vm_name"

  log_pass "VM '$vm_name' deployed and powered on"
}

# Deploy L2 VPN Host (tunnel endpoint on VMware side)
L2VPN_HOST_NAME="l2vpn-host"
L2VPN_HOST_IP="192.168.10.5"
deploy_vm "$L2VPN_HOST_NAME" "$L2VPN_HOST_IP" "l2vpn-host"

# Deploy VM-A (test workload)
deploy_vm "vm-a" "$VMWARE_VM_A_IP" "workload"

# Deploy VM-B (test workload)
deploy_vm "vm-b" "$VMWARE_VM_B_IP" "workload"

# ═══════════════════════════════════════════════════
# Step 4: Wait for VMs to boot and get MACs
# ═══════════════════════════════════════════════════
log_info "Waiting for VMs to boot (60s for cloud-init)..."
sleep 60

# Get MAC addresses from vCenter
get_vm_mac() {
  local vm_name="$1"
  govc device.info -vm "$vm_name" -json ethernet-0 2>/dev/null | jq -r '.devices[0].macAddress // empty'
}

L2VPN_HOST_MAC=$(get_vm_mac "$L2VPN_HOST_NAME")
VM_A_MAC=$(get_vm_mac "vm-a")
VM_B_MAC=$(get_vm_mac "vm-b")

log_info "MAC addresses:"
log_info "  L2 VPN Host ($L2VPN_HOST_IP): $L2VPN_HOST_MAC"
log_info "  VM-A ($VMWARE_VM_A_IP): $VM_A_MAC"
log_info "  VM-B ($VMWARE_VM_B_IP): $VM_B_MAC"

# ═══════════════════════════════════════════════════
# Step 5: Update config/vpc.conf with discovered values
# ═══════════════════════════════════════════════════
CONF_FILE="${PROJECT_ROOT}/config/vpc.conf"

sed -i.bak "s|^VMWARE_L2VPN_HOST_IP=.*|VMWARE_L2VPN_HOST_IP=\"${L2VPN_HOST_IP}\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_A_MAC=.*|VMWARE_VM_A_MAC=\"${VM_A_MAC}\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_B_MAC=.*|VMWARE_VM_B_MAC=\"${VM_B_MAC}\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_A_NAME=.*|VMWARE_VM_A_NAME=\"vm-a\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_B_NAME=.*|VMWARE_VM_B_NAME=\"vm-b\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_SSH_USER=.*|VMWARE_SSH_USER=\"ubuntu\"|" "$CONF_FILE"
rm -f "${CONF_FILE}.bak"

save_state "L2VPN_HOST_NAME" "$L2VPN_HOST_NAME"
save_state "L2VPN_HOST_VMWARE_IP" "$L2VPN_HOST_IP"
save_state "VM_A_VMWARE_NAME" "vm-a"
save_state "VM_B_VMWARE_NAME" "vm-b"

log_info "config/vpc.conf updated with VMware details"

# ═══════════════════════════════════════════════════
# Step 6: Configure L2 VPN Host for tunnel duty
# ═══════════════════════════════════════════════════
log_info "Waiting for SSH on L2 VPN Host ($L2VPN_HOST_IP)..."

SSH_KEY="${STATE_DIR}/l2ext_key"
SSH_OPTS_VM="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"

# Wait for SSH
ELAPSED=0
while (( ELAPSED < 300 )); do
  if ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "echo ok" &>/dev/null; then
    break
  fi
  sleep 10
  ELAPSED=$((ELAPSED + 10))
done

if (( ELAPSED >= 300 )); then
  log_warn "SSH not available on L2 VPN Host yet — manual configuration may be needed"
  log_info "VMware setup complete (segment + VMs created). L2 VPN Host config deferred."
  exit 0
fi

log_info "Configuring L2 VPN Host for tunnel and BGP"

ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "sudo bash -s" <<'REMOTE_SCRIPT'
set -e

# Install packages
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq net-tools tcpdump arping frr

# Enable IP forwarding and proxy ARP
cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.conf.ens192.proxy_arp=1
net.ipv4.conf.all.proxy_arp=1
net.ipv4.ip_forward=1
SYSCTL
sysctl --system >/dev/null

# Enable BGP in FRR
sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons
REMOTE_SCRIPT

# SCP the FRR config
scp $SSH_OPTS_VM -i "$SSH_KEY" "${PROJECT_ROOT}/config/frr-vmware.conf" ubuntu@"$L2VPN_HOST_IP":/tmp/frr.conf
ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "sudo cp /tmp/frr.conf /etc/frr/frr.conf && sudo systemctl restart frr && sudo systemctl enable frr"

log_pass "L2 VPN Host configured (FRR BGP + proxy ARP)"

# Note: GRE tunnel on VMware side can only be created after VPC side is up
# (needs the L2 VPN VSI private IP as the remote endpoint)
log_info "GRE tunnel on L2 VPN Host will be created after VPC provisioning (needs VPC-side IP)"

log_pass "VMware setup complete"
echo ""
log_info "Created:"
log_info "  NSX segment: $SEGMENT_NAME (192.168.10.0/24)"
log_info "  L2 VPN Host: $L2VPN_HOST_NAME ($L2VPN_HOST_IP) — MAC: $L2VPN_HOST_MAC"
log_info "  VM-A: vm-a ($VMWARE_VM_A_IP) — MAC: $VM_A_MAC"
log_info "  VM-B: vm-b ($VMWARE_VM_B_IP) — MAC: $VM_B_MAC"
log_info ""
log_info "Next: run VPC provisioning scripts (01-06), then configure GRE tunnel on L2 VPN Host"
