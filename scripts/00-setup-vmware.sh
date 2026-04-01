#!/usr/bin/env bash
# Create NSX-T segment, upload Ubuntu cloud OVA, deploy L2 VPN Host + test VMs (VXLAN bridge)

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
# Step 1a: Create NSX-T T1 gateway connected to T0
# ═══════════════════════════════════════════════════
log_info "Checking for existing T1 gateway '$NSX_T1_GATEWAY'"
T1_EXISTS=$(nsx_api GET "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}" 2>/dev/null | jq -r '.id // empty')

if [[ -n "$T1_EXISTS" ]]; then
  log_info "T1 gateway '$NSX_T1_GATEWAY' already exists"
else
  log_info "Creating T1 gateway: $NSX_T1_GATEWAY → $NSX_T0_GATEWAY"
  nsx_api PATCH "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}" -d "{
    \"display_name\": \"${NSX_T1_GATEWAY}\",
    \"tier0_path\": \"/infra/tier-0s/${NSX_T0_GATEWAY}\",
    \"route_advertisement_types\": [\"TIER1_CONNECTED\", \"TIER1_STATIC_ROUTES\"],
    \"failover_mode\": \"NON_PREEMPTIVE\"
  }"

  sleep 3
  T1_VERIFY=$(nsx_api GET "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}" | jq -r '.id // empty')
  if [[ -n "$T1_VERIFY" ]]; then
    log_pass "T1 gateway created: $NSX_T1_GATEWAY"
  else
    log_error "Failed to create T1 gateway"
    exit 1
  fi
fi

# ═══════════════════════════════════════════════════
# Step 1b: Add allow-all gateway firewall on T1
# ═══════════════════════════════════════════════════
T1_FW_POLICY="${NSX_T1_GATEWAY}-allow"
log_info "Ensuring gateway firewall policy '$T1_FW_POLICY' on T1"
T1_FW_EXISTS=$(nsx_api GET "/policy/api/v1/infra/domains/default/gateway-policies/${T1_FW_POLICY}" 2>/dev/null | jq -r '.id // empty')

if [[ -n "$T1_FW_EXISTS" ]]; then
  log_info "T1 gateway firewall policy '$T1_FW_POLICY' already exists"
else
  log_info "Creating allow-all gateway firewall on T1"
  nsx_api PATCH "/policy/api/v1/infra/domains/default/gateway-policies/${T1_FW_POLICY}" -d "{
    \"display_name\": \"${T1_FW_POLICY}\",
    \"category\": \"LocalGatewayRules\",
    \"rules\": [{
      \"display_name\": \"allow-all\",
      \"action\": \"ALLOW\",
      \"source_groups\": [\"ANY\"],
      \"destination_groups\": [\"ANY\"],
      \"services\": [\"ANY\"],
      \"scope\": [\"/infra/tier-1s/${NSX_T1_GATEWAY}\"],
      \"sequence_number\": 1
    }]
  }"
  log_pass "T1 gateway firewall allow-all created"
fi

# ═══════════════════════════════════════════════════
# Step 1c: Create NSX-T overlay segment on the T1
# ═══════════════════════════════════════════════════
log_info "Checking for existing segment '$NSX_SEGMENT_NAME'"
EXISTING=$(nsx_api GET "/policy/api/v1/infra/segments/${NSX_SEGMENT_NAME}" 2>/dev/null | jq -r '.id // empty')

if [[ -n "$EXISTING" ]]; then
  log_info "Segment '$NSX_SEGMENT_NAME' already exists"
else
  log_info "Creating NSX-T overlay segment: $NSX_SEGMENT_NAME ($NSX_SEGMENT_GW)"

  # Get overlay transport zone path
  TZ_PATH=$(nsx_api GET "/policy/api/v1/infra/sites/default/enforcement-points/default/transport-zones" | \
    jq -r ".results[] | select(.display_name==\"$NSX_OVERLAY_TZ\") | .path")

  if [[ -z "$TZ_PATH" ]]; then
    log_error "Transport zone '$NSX_OVERLAY_TZ' not found"
    exit 1
  fi

  nsx_api PATCH "/policy/api/v1/infra/segments/${NSX_SEGMENT_NAME}" -d "{
    \"display_name\": \"${NSX_SEGMENT_NAME}\",
    \"connectivity_path\": \"/infra/tier-1s/${NSX_T1_GATEWAY}\",
    \"transport_zone_path\": \"${TZ_PATH}\",
    \"subnets\": [{
      \"gateway_address\": \"${NSX_SEGMENT_GW}\"
    }]
  }"

  # Verify
  sleep 5
  VERIFY=$(nsx_api GET "/policy/api/v1/infra/segments/${NSX_SEGMENT_NAME}" | jq -r '.id // empty')
  if [[ -n "$VERIFY" ]]; then
    log_pass "Segment created: $NSX_SEGMENT_NAME"
  else
    log_error "Failed to create segment"
    exit 1
  fi
fi
save_state "NSX_SEGMENT_NAME" "$NSX_SEGMENT_NAME"

# Wait for the segment to appear in vCenter as a network
log_info "Waiting for segment to appear as a vCenter network..."
NETWORK_FOUND=false
for i in $(seq 1 30); do
  if govc ls network/ 2>/dev/null | grep -q "$NSX_SEGMENT_NAME"; then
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
    -net "$NSX_SEGMENT_NAME" \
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

log_info "Installing bridge-utils on L2 VPN Host"

ssh $SSH_OPTS_VM -i "$SSH_KEY" ubuntu@"$L2VPN_HOST_IP" "sudo bash -s" <<'REMOTE_SCRIPT'
set -e

# Install packages
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq net-tools tcpdump arping bridge-utils

# Enable IP forwarding
cat > /etc/sysctl.d/99-l2ext.conf <<SYSCTL
net.ipv4.ip_forward=1
SYSCTL
sysctl --system >/dev/null
REMOTE_SCRIPT

log_pass "L2 VPN Host base packages installed"

log_info "VXLAN bridge on L2 VPN Host will be configured after VPC provisioning (needs VPC-side IP)"

log_pass "VMware setup complete"
echo ""
log_info "Created:"
log_info "  NSX segment: $NSX_SEGMENT_NAME (192.168.10.0/24)"
log_info "  L2 VPN Host: $L2VPN_HOST_NAME ($L2VPN_HOST_IP) — MAC: $L2VPN_HOST_MAC"
log_info "  VM-A: vm-a ($VMWARE_VM_A_IP) — MAC: $VM_A_MAC"
log_info "  VM-B: vm-b ($VMWARE_VM_B_IP) — MAC: $VM_B_MAC"
log_info ""
log_info "Next: run VPC provisioning scripts (01-06), then configure VXLAN bridge on L2 VPN Host"
