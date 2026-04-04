#!/usr/bin/env bash
# Create NSX-T segment, upload Ubuntu cloud OVA, deploy L2 VPN Host + test VMs (VXLAN bridge)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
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
  local response http_code body
  response=$(curl -sk --connect-timeout 15 --max-time 60 \
    -w '\n%{http_code}' \
    -X "$method" "${NSX_URL}${path}" \
    -H "Authorization: Basic $NSX_AUTH" \
    -H "Content-Type: application/json" \
    "$@") || { log_error "curl failed for NSX $method $path"; return 1; }

  http_code=$(echo "$response" | tail -1)
  body=$(echo "$response" | sed '$d')

  if [[ "$http_code" -ge 400 ]]; then
    local err_msg
    err_msg=$(echo "$body" | jq -r '.error_message // .httpStatus // "unknown error"' 2>/dev/null)
    log_error "NSX API $method $path → HTTP $http_code: $err_msg"
    return 1
  fi

  echo "$body"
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
# Step 1a-ii: Add locale service (edge cluster) to T1
# ═══════════════════════════════════════════════════
# The T1 needs a locale service pointing to the workload edge cluster
# so the T0 SR on the edge can route north-south traffic to the T1's segments.
# Without this, the T1 is distributed-only and traffic from TGW cannot reach VMs.
log_info "Ensuring locale service on T1 '$NSX_T1_GATEWAY'"
T1_LS_EXISTS=$(nsx_api GET "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}/locale-services/${NSX_T1_GATEWAY}-SR" 2>/dev/null | jq -r '.id // empty')

if [[ -n "$T1_LS_EXISTS" ]]; then
  log_info "Locale service '${NSX_T1_GATEWAY}-SR' already exists"
else
  # Discover the edge cluster from the T0's locale service
  EDGE_CLUSTER_PATH=$(nsx_api GET "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/locale-services" | \
    jq -r '.results[0].edge_cluster_path // empty')

  if [[ -z "$EDGE_CLUSTER_PATH" ]]; then
    log_error "Could not discover edge cluster from T0 locale service"
    exit 1
  fi

  log_info "Creating locale service: ${NSX_T1_GATEWAY}-SR (edge cluster: $EDGE_CLUSTER_PATH)"
  nsx_api PUT "/policy/api/v1/infra/tier-1s/${NSX_T1_GATEWAY}/locale-services/${NSX_T1_GATEWAY}-SR" -d "{
    \"edge_cluster_path\": \"${EDGE_CLUSTER_PATH}\"
  }" > /dev/null
  sleep 3
  log_pass "Locale service created for $NSX_T1_GATEWAY"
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
# Step 1b-ii: SNAT rules on T0 for l2ext segments
# ═══════════════════════════════════════════════════
# VMs on the custom T1 segments (192.168.2.0/24, 192.168.10.0/24) need SNAT
# on the T0 to reach the IBM Cloud service network (DNS, mirrors) and public
# internet (apt repos). The BCR has no return route for these overlay subnets.
#
# Rules are scoped to the BCR uplink interfaces so they only apply to traffic
# exiting via BCR — TGW/GRE traffic is unaffected (no SNAT on GRE path).

T0_LS="T0-workload-vcsvsan-SR"
T0_IFACE_BASE="/infra/tier-0s/${NSX_T0_GATEWAY}/locale-services/${T0_LS}/interfaces"

# Discover T0 interface paths and IPs
T0_INTERFACES=$(nsx_api GET "/policy/api/v1${T0_IFACE_BASE}")

T0_PRIVATE_IP=$(echo "$T0_INTERFACES" | \
  jq -r '.results[] | select(.display_name | test("private-uplink-01")) | .subnets[0].ip_addresses[0] // empty')

# Discover public SNAT IP from existing T0 NAT rules (dedicated IP, not the uplink interface IP)
T0_PUBLIC_SNAT_IP=$(nsx_api GET "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules" | \
  jq -r '[.results[] | select(.action=="SNAT" and (.id | startswith("l2ext") | not)) | .translated_network] | map(select(test("^158\\."))) | first // empty')

# Build scope arrays (JSON) for private and public uplinks
T0_PRIVATE_SCOPE=$(echo "$T0_INTERFACES" | \
  jq -c '[.results[] | select(.display_name | test("private-uplink")) | .path]')

T0_PUBLIC_SCOPE=$(echo "$T0_INTERFACES" | \
  jq -c '[.results[] | select(.display_name | test("public-uplink")) | .path]')

if [[ -z "$T0_PRIVATE_IP" ]]; then
  log_warn "Could not discover T0 private uplink IP — skipping SNAT rules"
elif [[ -z "$T0_PUBLIC_SNAT_IP" ]]; then
  log_warn "Could not discover T0 public SNAT IP — skipping public SNAT"
else
  for seg_name in "transport" "workload"; do
    if [[ "$seg_name" == "transport" ]]; then
      seg_cidr="192.168.2.0/24"
    else
      seg_cidr="192.168.10.0/24"
    fi

    # Private SNAT: segment → IBM private network (10.0.0.0/8) via BCR private uplinks
    # Scoped to private uplinks so TGW/GRE traffic is not SNATed
    RULE_ID="l2ext-${seg_name}-private-10-snat"
    RULE_EXISTS=$(nsx_api GET "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" 2>/dev/null | jq -r '.id // empty')
    if [[ -n "$RULE_EXISTS" ]]; then
      log_info "SNAT rule '$RULE_ID' already exists"
    else
      log_info "Creating SNAT: $seg_cidr → $T0_PRIVATE_IP (dest 10.0.0.0/8, scope: private uplinks)"
      nsx_api PATCH "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" -d "{
        \"display_name\": \"${RULE_ID}\",
        \"action\": \"SNAT\",
        \"source_network\": \"${seg_cidr}\",
        \"destination_network\": \"10.0.0.0/8\",
        \"translated_network\": \"${T0_PRIVATE_IP}\",
        \"scope\": ${T0_PRIVATE_SCOPE},
        \"enabled\": true,
        \"logging\": false,
        \"sequence_number\": 99
      }" >/dev/null
      log_pass "SNAT created: $RULE_ID"
    fi

    # Private SNAT: segment → IBM service network (161.26.0.0/16) via BCR private uplinks
    RULE_ID="l2ext-${seg_name}-private-snat"
    RULE_EXISTS=$(nsx_api GET "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" 2>/dev/null | jq -r '.id // empty')
    if [[ -n "$RULE_EXISTS" ]]; then
      log_info "SNAT rule '$RULE_ID' already exists"
    else
      log_info "Creating SNAT: $seg_cidr → $T0_PRIVATE_IP (dest 161.26.0.0/16, scope: private uplinks)"
      nsx_api PATCH "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" -d "{
        \"display_name\": \"${RULE_ID}\",
        \"action\": \"SNAT\",
        \"source_network\": \"${seg_cidr}\",
        \"destination_network\": \"161.26.0.0/16\",
        \"translated_network\": \"${T0_PRIVATE_IP}\",
        \"scope\": ${T0_PRIVATE_SCOPE},
        \"enabled\": true,
        \"logging\": false,
        \"sequence_number\": 100
      }" >/dev/null
      log_pass "SNAT created: $RULE_ID"
    fi

    # Public SNAT: segment → internet via BCR public uplinks
    # No destination_network — NSX does not accept 0.0.0.0/0
    # Scoped to public uplinks so TGW/GRE traffic is not SNATed
    RULE_ID="l2ext-${seg_name}-public-snat"
    RULE_EXISTS=$(nsx_api GET "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" 2>/dev/null | jq -r '.id // empty')
    if [[ -n "$RULE_EXISTS" ]]; then
      log_info "SNAT rule '$RULE_ID' already exists"
    else
      log_info "Creating SNAT: $seg_cidr → $T0_PUBLIC_SNAT_IP (internet, scope: public uplinks)"
      nsx_api PATCH "/policy/api/v1/infra/tier-0s/${NSX_T0_GATEWAY}/nat/USER/nat-rules/${RULE_ID}" -d "{
        \"display_name\": \"${RULE_ID}\",
        \"action\": \"SNAT\",
        \"source_network\": \"${seg_cidr}\",
        \"translated_network\": \"${T0_PUBLIC_SNAT_IP}\",
        \"scope\": ${T0_PUBLIC_SCOPE},
        \"enabled\": true,
        \"logging\": false,
        \"sequence_number\": 101
      }" >/dev/null
      log_pass "SNAT created: $RULE_ID"
    fi
  done
fi

# ═══════════════════════════════════════════════════
# Step 1c: Create NSX-T overlay segments on the T1
# ═══════════════════════════════════════════════════

# Get overlay transport zone path (shared by both segments)
TZ_PATH=$(nsx_api GET "/policy/api/v1/infra/sites/default/enforcement-points/default/transport-zones" | \
  jq -r ".results[] | select(.display_name==\"$NSX_OVERLAY_TZ\") | .path")

if [[ -z "$TZ_PATH" ]]; then
  log_error "Transport zone '$NSX_OVERLAY_TZ' not found"
  exit 1
fi

# Helper: create segment idempotently
create_segment() {
  local seg_name="$1" seg_gw="$2"
  local existing
  existing=$(nsx_api GET "/policy/api/v1/infra/segments/${seg_name}" 2>/dev/null | jq -r '.id // empty')
  if [[ -n "$existing" ]]; then
    log_info "Segment '$seg_name' already exists"
  else
    log_info "Creating NSX-T overlay segment: $seg_name ($seg_gw)"
    nsx_api PATCH "/policy/api/v1/infra/segments/${seg_name}" -d "{
      \"display_name\": \"${seg_name}\",
      \"connectivity_path\": \"/infra/tier-1s/${NSX_T1_GATEWAY}\",
      \"transport_zone_path\": \"${TZ_PATH}\",
      \"subnets\": [{
        \"gateway_address\": \"${seg_gw}\"
      }]
    }"
    sleep 5
    local verify
    verify=$(nsx_api GET "/policy/api/v1/infra/segments/${seg_name}" | jq -r '.id // empty')
    if [[ -n "$verify" ]]; then
      log_pass "Segment created: $seg_name"
    else
      log_error "Failed to create segment $seg_name"
      exit 1
    fi
  fi
}

# Management segment (non-overlapping — VXLAN underlay, SSH access)
create_segment "$NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_TRANSPORT_GW"

# Workload segment (overlapping 192.168.10.0/24 — bridged with vxlan0)
create_segment "$NSX_SEGMENT_WORKLOAD" "$NSX_SEGMENT_WORKLOAD_GW"

# Enable MAC learning + unknown unicast flooding on workload segment
# Required so the bridge can forward frames with VPC MACs that NSX hasn't learned
log_info "Configuring MAC discovery profile for workload segment"
MAC_PROFILE="l2ext-mac-profile"
nsx_api PATCH "/policy/api/v1/infra/mac-discovery-profiles/${MAC_PROFILE}" -d '{
  "display_name": "'"${MAC_PROFILE}"'",
  "mac_change_enabled": true,
  "mac_learning_enabled": true,
  "unknown_unicast_flooding_enabled": true
}' >/dev/null

nsx_api PATCH "/policy/api/v1/infra/segments/${NSX_SEGMENT_WORKLOAD}/segment-discovery-profile-binding-maps/l2ext-binding" -d '{
  "mac_discovery_profile_path": "/infra/mac-discovery-profiles/'"${MAC_PROFILE}"'"
}' >/dev/null
log_pass "MAC learning + unknown unicast flooding enabled on ${NSX_SEGMENT_WORKLOAD}"

save_state "NSX_SEGMENT_WORKLOAD" "$NSX_SEGMENT_WORKLOAD"
save_state "NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_TRANSPORT"

# Wait for segments to appear in vCenter as networks
log_info "Waiting for segments to appear as vCenter networks..."
for seg in "$NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_WORKLOAD"; do
  NETWORK_FOUND=false
  for i in $(seq 1 30); do
    if govc ls network/ 2>/dev/null | grep -q "$seg"; then
      NETWORK_FOUND=true
      break
    fi
    sleep 5
  done
  if [[ "$NETWORK_FOUND" == "true" ]]; then
    log_pass "Segment '$seg' visible in vCenter"
  else
    log_warn "Segment '$seg' not yet visible — may need more time"
  fi
done

# ═══════════════════════════════════════════════════
# Step 2: Upload OVA as template (once), clone VMs from it
# ═══════════════════════════════════════════════════
OVA_URL="https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-amd64.ova"
OVA_FILE="${STATE_DIR}/ubuntu-22.04-cloud.ova"
TEMPLATE_NAME="ubuntu-2204-template"

if [[ -f "$OVA_FILE" ]]; then
  log_info "Ubuntu OVA already downloaded"
else
  log_info "Downloading Ubuntu 22.04 cloud OVA (~600MB)..."
  curl -L -o "$OVA_FILE" "$OVA_URL"
  log_pass "OVA downloaded to $OVA_FILE"
fi

# Import OVA as a template VM (single upload, all VMs clone from this)
TEMPLATE_CHECK=$(govc vm.info "$TEMPLATE_NAME" 2>/dev/null)
if [[ -n "$TEMPLATE_CHECK" ]]; then
  log_info "Template '$TEMPLATE_NAME' already exists"
else
  log_info "Importing OVA as template '$TEMPLATE_NAME' (one-time upload)..."
  govc import.ova \
    -name "$TEMPLATE_NAME" \
    -net "$NSX_SEGMENT_WORKLOAD" \
    "$OVA_FILE"
  govc vm.markastemplate "$TEMPLATE_NAME"
  log_pass "Template '$TEMPLATE_NAME' created"
fi

# ═══════════════════════════════════════════════════
# Step 3: Clone VMs from template
# ═══════════════════════════════════════════════════

deploy_workload_vm() {
  local vm_name="$1" vm_ip="$2"

  local vm_check
  vm_check=$(govc vm.info "$vm_name" 2>/dev/null)
  if [[ -n "$vm_check" ]]; then
    log_info "VM '$vm_name' already exists"
    return
  fi

  log_info "Cloning workload VM: $vm_name (IP: $vm_ip)"

  govc vm.clone \
    -vm "$TEMPLATE_NAME" \
    -net "$NSX_SEGMENT_WORKLOAD" \
    -on=false \
    "$vm_name"

  govc vm.change -vm "$vm_name" -c 2 -m 4096

  local userdata
  userdata=$(cat <<CLOUDINIT
#cloud-config
hostname: ${vm_name}
users:
  - name: root
    lock_passwd: false
    plain_text_passwd: 'Passw0rd!'
    ssh_authorized_keys:
      - $(cat "${STATE_DIR}/l2ext_key.pub" 2>/dev/null || echo "ssh-ed25519 PLACEHOLDER")
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    plain_text_passwd: 'Passw0rd!'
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
              addresses: [161.26.0.10, 161.26.0.11]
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

  govc vm.power -on "$vm_name"
  log_pass "VM '$vm_name' cloned and powered on"
}

deploy_l2vpn_host() {
  local vm_name="$1" mgmt_ip="$2"

  local vm_check
  vm_check=$(govc vm.info "$vm_name" 2>/dev/null)
  if [[ -n "$vm_check" ]]; then
    log_info "VM '$vm_name' already exists"
    return
  fi

  log_info "Cloning L2 VPN Host: $vm_name (mgmt IP: $mgmt_ip)"

  # Clone with NIC 1 on management segment
  govc vm.clone \
    -vm "$TEMPLATE_NAME" \
    -net "$NSX_SEGMENT_TRANSPORT" \
    -on=false \
    "$vm_name"

  govc vm.change -vm "$vm_name" -c 2 -m 4096

  # Add NIC 2 on workload segment (will be bridged with vxlan0)
  govc vm.network.add -vm "$vm_name" \
    -net "$NSX_SEGMENT_WORKLOAD" \
    -net.adapter vmxnet3

  # Cloud-init: configure NIC 1 (ens192) for management, leave NIC 2 (ens224) unconfigured
  # NIC 2 will be bridged by the VXLAN bridge script — no IP needed
  local userdata
  userdata=$(cat <<CLOUDINIT
#cloud-config
hostname: ${vm_name}
users:
  - name: root
    lock_passwd: false
    plain_text_passwd: 'Passw0rd!'
    ssh_authorized_keys:
      - $(cat "${STATE_DIR}/l2ext_key.pub" 2>/dev/null || echo "ssh-ed25519 PLACEHOLDER")
  - name: ubuntu
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    plain_text_passwd: 'Passw0rd!'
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
              - ${mgmt_ip}/24
            routes:
              - to: default
                via: 192.168.2.1
              - to: ${SUBNET_B_CIDR}
                via: 192.168.2.1
            nameservers:
              addresses: [161.26.0.10, 161.26.0.11]
          ens224:
            dhcp4: false
            dhcp6: false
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

  govc vm.power -on "$vm_name"
  log_pass "L2 VPN Host '$vm_name' cloned (transport: $NSX_SEGMENT_TRANSPORT, workload: $NSX_SEGMENT_WORKLOAD)"
}

# Deploy L2 VPN Host (two NICs: management + workload)
L2VPN_HOST_NAME="${VMWARE_L2VPN_HOST_NAME}"
L2VPN_HOST_IP="${VMWARE_L2VPN_HOST_IP}"
deploy_l2vpn_host "$L2VPN_HOST_NAME" "$L2VPN_HOST_IP"

# Deploy workload VMs (single NIC on workload segment)
deploy_workload_vm "vm-a" "$VMWARE_VM_A_IP"
deploy_workload_vm "vm-b" "$VMWARE_VM_B_IP"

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
# Step 5: Update scripts/build/00-vpc.conf with discovered values
# ═══════════════════════════════════════════════════
CONF_FILE="${PROJECT_ROOT}/scripts/build/00-vpc.conf"

sed -i.bak "s|^VMWARE_L2VPN_HOST_IP=.*|VMWARE_L2VPN_HOST_IP=\"${L2VPN_HOST_IP}\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_A_NAME=.*|VMWARE_VM_A_NAME=\"vm-a\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_VM_B_NAME=.*|VMWARE_VM_B_NAME=\"vm-b\"|" "$CONF_FILE"
sed -i.bak "s|^VMWARE_SSH_USER=.*|VMWARE_SSH_USER=\"ubuntu\"|" "$CONF_FILE"
rm -f "${CONF_FILE}.bak"

save_state "L2VPN_HOST_NAME" "$L2VPN_HOST_NAME"
save_state "L2VPN_HOST_VMWARE_IP" "$L2VPN_HOST_IP"
save_state "VM_A_VMWARE_NAME" "vm-a"
save_state "VM_B_VMWARE_NAME" "vm-b"

log_info "scripts/build/00-vpc.conf updated with VMware details"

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
  log_error "SSH not available on L2 VPN Host after 300s — cannot continue"
  log_error "VMware segments + VMs created, but L2 VPN Host configuration incomplete"
  exit 1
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
log_info "  NSX segment: $NSX_SEGMENT_WORKLOAD (192.168.10.0/24)"
log_info "  L2 VPN Host: $L2VPN_HOST_NAME ($L2VPN_HOST_IP) — MAC: $L2VPN_HOST_MAC"
log_info "  VM-A: vm-a ($VMWARE_VM_A_IP) — MAC: $VM_A_MAC"
log_info "  VM-B: vm-b ($VMWARE_VM_B_IP) — MAC: $VM_B_MAC"
log_info ""
log_info "Next: run VPC provisioning scripts (01-06), then configure VXLAN bridge on L2 VPN Host"
