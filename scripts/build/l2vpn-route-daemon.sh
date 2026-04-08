#!/bin/bash
# Route and VMware IP reconciliation daemon for L2 VPN VSI.
# Polls VPC API for Subnet A VSIs and maintains /32 return routes.
# Discovers VMware VMs from bridge neighbor table and auto-manages
# VNI reserved IPs + TEE+DROP iptables rules across multiple VNIs.
# When all VNIs are full, creates new VNIs automatically (up to MAX_SUBNET_A_VNIS).
# Authenticates via IBM Cloud Trusted Profile (instance identity).
# Deployed to /usr/local/bin/l2vpn-route-daemon.sh by script 10.

set -u

CONFIG_FILE="/etc/l2vpn-route-daemon.conf"
TAG="l2ext-route-daemon"
API_VERSION="2026-03-31"
STATE_DIR="/var/lib/l2ext"
VNI_LIST_FILE="${STATE_DIR}/vni-list.state"
VMWARE_STATE_FILE="${STATE_DIR}/vmware-ips.state"

# Cached IAM token and expiry (epoch seconds)
IAM_TOKEN=""
IAM_EXPIRY=0

# Stale counters: associative array of ip -> consecutive stale cycles
declare -A STALE_COUNTERS

# VNI registry: parallel arrays (bash 4 associative arrays keyed by VNI ID)
# Populated at startup and when new VNIs are created
declare -A VNI_IFACE    # vni_id -> interface name (e.g., ens9)
declare -a VNI_IDS      # ordered list of VNI IDs

# IP-to-VNI mapping: tracks which VNI each auto-managed IP is on
declare -A IP_VNI       # ip -> vni_id
declare -A IP_IFACE     # ip -> interface name

log() { logger -t "$TAG" "$*"; }

# ── Authentication ──

get_instance_token() {
  curl -sf -X PUT "http://169.254.169.254/instance_identity/v1/token?version=2022-08-08" \
    -H "Metadata-Flavor: ibm" \
    -H "Accept: application/json" \
    -d '{"expires_in": 300}' | jq -r '.access_token // empty'
}

get_iam_token() {
  local instance_token="$1"
  curl -sf -X POST "http://169.254.169.254/instance_identity/v1/iam_token?version=2022-08-08" \
    -H "Metadata-Flavor: ibm" \
    -H "Accept: application/json" \
    -H "Authorization: Bearer ${instance_token}" \
    -d "{\"trusted_profile\": {\"id\": \"${TRUSTED_PROFILE_ID}\"}}"
}

ensure_iam_token() {
  local now
  now=$(date +%s)

  if [[ -n "$IAM_TOKEN" && "$now" -lt "$IAM_EXPIRY" ]]; then
    return 0
  fi

  log "Refreshing IAM token"
  local instance_token iam_response expires_in

  instance_token=$(get_instance_token)
  if [[ -z "$instance_token" ]]; then
    log "ERROR: Failed to get instance identity token from metadata service"
    return 1
  fi

  iam_response=$(get_iam_token "$instance_token")
  if [[ -z "$iam_response" ]]; then
    log "ERROR: Failed to exchange instance token for IAM token"
    return 1
  fi

  IAM_TOKEN=$(echo "$iam_response" | jq -r '.access_token // empty')
  expires_in=$(echo "$iam_response" | jq -r '.expires_in // 3600')

  if [[ -z "$IAM_TOKEN" ]]; then
    log "ERROR: IAM token response missing access_token"
    return 1
  fi

  IAM_EXPIRY=$(( now + expires_in - 60 ))
  log "IAM token refreshed (expires in ${expires_in}s)"
  return 0
}

# ── VPC API helper ──

vpc_api() {
  local method="$1" path="$2" body="${3:-}"
  local url="https://${REGION}.iaas.cloud.ibm.com${path}"

  if [[ "$url" != *"version="* ]]; then
    local sep="?"
    [[ "$url" == *"?"* ]] && sep="&"
    url="${url}${sep}version=${API_VERSION}&generation=2"
  fi

  local args=(-sf -X "$method" "$url" -H "Authorization: Bearer $IAM_TOKEN")
  if [[ -n "$body" ]]; then
    args+=(-H "Content-Type: application/json" -d "$body")
  fi

  curl "${args[@]}"
}

# ── VNI registry management ──

# Load VNI list from state file. If no file exists, initialize from legacy
# single-VNI config (SECONDARY_VNI_ID / SUBNET_A_IFACE).
load_vni_list() {
  VNI_IDS=()

  if [[ -f "$VNI_LIST_FILE" ]]; then
    while IFS=: read -r vni_id iface; do
      [[ -z "$vni_id" ]] && continue
      VNI_IDS+=("$vni_id")
      VNI_IFACE["$vni_id"]="$iface"
    done < "$VNI_LIST_FILE"
  fi

  # Backward-compatible: if no VNI list file but legacy config exists, seed it
  if [[ ${#VNI_IDS[@]} -eq 0 && -n "${SECONDARY_VNI_ID:-}" ]]; then
    VNI_IDS+=("$SECONDARY_VNI_ID")
    VNI_IFACE["$SECONDARY_VNI_ID"]="$SUBNET_A_IFACE"
    save_vni_list
    log "Initialized VNI list from legacy config: ${SECONDARY_VNI_ID}:${SUBNET_A_IFACE}"
  fi
}

save_vni_list() {
  local tmp="${VNI_LIST_FILE}.tmp"
  : > "$tmp"
  for vni_id in "${VNI_IDS[@]}"; do
    echo "${vni_id}:${VNI_IFACE[$vni_id]}" >> "$tmp"
  done
  mv -f "$tmp" "$VNI_LIST_FILE"
}

# Re-map VNI IDs to interface names by matching MACs. Handles interface name
# changes across reboots (ens9 could become ens10 if attachment order changes).
remap_vni_interfaces() {
  local changed=0
  for vni_id in "${VNI_IDS[@]}"; do
    local api_mac stored_iface current_iface
    stored_iface="${VNI_IFACE[$vni_id]}"

    # Get MAC from VPC API
    api_mac=$(vpc_api GET "/v1/virtual_network_interfaces/${vni_id}" | jq -r '.mac_address // empty')
    if [[ -z "$api_mac" ]]; then
      log "WARNING: Could not get MAC for VNI ${vni_id} — keeping stored interface ${stored_iface}"
      continue
    fi
    # Normalize MAC to lowercase
    api_mac=$(echo "$api_mac" | tr '[:upper:]' '[:lower:]')

    # Find local interface with this MAC
    current_iface=""
    for iface_path in /sys/class/net/ens*/address; do
      [[ -f "$iface_path" ]] || continue
      local local_mac
      local_mac=$(cat "$iface_path" | tr '[:upper:]' '[:lower:]')
      if [[ "$local_mac" == "$api_mac" ]]; then
        current_iface=$(basename "$(dirname "$iface_path")")
        break
      fi
    done

    if [[ -z "$current_iface" ]]; then
      log "WARNING: No local interface found for VNI ${vni_id} MAC ${api_mac}"
      continue
    fi

    if [[ "$current_iface" != "$stored_iface" ]]; then
      log "VNI ${vni_id} interface changed: ${stored_iface} → ${current_iface}"
      VNI_IFACE["$vni_id"]="$current_iface"
      changed=1
    fi
  done

  if [[ "$changed" -eq 1 ]]; then
    save_vni_list
  fi
}

# Exclude VNI primary IPs from auto-management. Each VNI's primary IP is
# auto-assigned by VPC and must never be removed.
exclude_vni_primary_ips() {
  for vni_id in "${VNI_IDS[@]}"; do
    local iface="${VNI_IFACE[$vni_id]}"
    local primary_ip
    primary_ip=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]}')
    if [[ -n "$primary_ip" ]]; then
      STATIC_RESERVED_IPS="${STATIC_RESERVED_IPS} ${primary_ip}"
      log "VNI primary IP detected on ${iface}: ${primary_ip} (excluded)"
    fi
  done
}

# Ensure all VNI interfaces are UP and have /24 routes removed.
prepare_vni_interfaces() {
  for vni_id in "${VNI_IDS[@]}"; do
    local iface="${VNI_IFACE[$vni_id]}"
    # Bring up if down
    if [[ "$(cat /sys/class/net/${iface}/operstate 2>/dev/null)" != "up" ]]; then
      ip link set "$iface" up 2>/dev/null || true
      log "Brought up interface ${iface}"
    fi
    # Remove conflicting /24 route
    ip route del 192.168.10.0/24 dev "$iface" 2>/dev/null || true
  done
}

# ── Auto-VNI creation ──

# Get instance ID from metadata service
get_instance_id() {
  curl -sf "http://169.254.169.254/metadata/v1/instance/initialization?version=2022-08-08" \
    -H "Metadata-Flavor: ibm" | jq -r '.keys[0].id // empty' 2>/dev/null
  # Fallback: parse from instance identity
  if [[ -z "${INSTANCE_ID:-}" ]]; then
    INSTANCE_ID=$(curl -sf "http://169.254.169.254/metadata/v1/instance?version=2022-08-08" \
      -H "Metadata-Flavor: ibm" | jq -r '.id // empty' 2>/dev/null)
  fi
}

# Create a new VNI on Subnet A, attach to this VSI, and register it.
# Returns 0 on success (new VNI ID and interface available in VNI_IDS/VNI_IFACE).
create_and_attach_vni() {
  local vni_index=${#VNI_IDS[@]}
  local vni_name="l2ext-subnet-a-vni-${vni_index}"

  log "Creating new VNI: ${vni_name}"

  # Snapshot current interfaces
  local before
  before=$(ls /sys/class/net/ 2>/dev/null | grep ^ens | sort)

  # Create VNI. IP spoofing is not enabled — it's not required on auto-created
  # VNIs because TEE+DROP operates in netfilter before routing decisions, so the
  # VPC fabric's source IP validation is never triggered on these interfaces.
  local vni_response vni_id
  vni_response=$(vpc_api POST "/v1/virtual_network_interfaces" "{
    \"name\": \"${vni_name}\",
    \"subnet\": {\"id\": \"${SUBNET_A_ID}\"},
    \"security_groups\": [{\"id\": \"${SG_ID}\"}],
    \"enable_infrastructure_nat\": true,
    \"resource_group\": {\"id\": \"${RESOURCE_GROUP_ID}\"}
  }")

  vni_id=$(echo "$vni_response" | jq -r '.id // empty')
  if [[ -z "$vni_id" ]]; then
    local err_msg
    err_msg=$(echo "$vni_response" | jq -r '.errors[0].message // "unknown error"')
    log "ERROR: Failed to create VNI ${vni_name}: ${err_msg}"
    return 1
  fi
  log "Created VNI ${vni_name}: ${vni_id}"

  # Attach to VSI
  local attach_response attach_id
  attach_response=$(vpc_api POST "/v1/instances/${INSTANCE_ID}/network_attachments" \
    "{\"name\": \"${vni_name}-attachment\", \"virtual_network_interface\": {\"id\": \"${vni_id}\"}}")

  attach_id=$(echo "$attach_response" | jq -r '.id // empty')
  if [[ -z "$attach_id" ]]; then
    local err_msg
    err_msg=$(echo "$attach_response" | jq -r '.errors[0].message // "unknown error"')
    log "ERROR: Failed to attach VNI ${vni_id}: ${err_msg}"
    # Cleanup orphaned VNI
    vpc_api DELETE "/v1/virtual_network_interfaces/${vni_id}" 2>/dev/null || true
    return 1
  fi
  log "Attached VNI ${vni_id} to instance (attachment: ${attach_id})"

  # Wait for new interface to appear (up to 30s)
  local new_iface=""
  for i in $(seq 1 30); do
    local after
    after=$(ls /sys/class/net/ 2>/dev/null | grep ^ens | sort)
    new_iface=$(comm -13 <(echo "$before") <(echo "$after") | head -1)
    if [[ -n "$new_iface" ]]; then
      log "New interface detected: ${new_iface} (after ${i}s)"
      break
    fi
    sleep 1
  done

  if [[ -z "$new_iface" ]]; then
    log "ERROR: No new interface appeared after 30s for VNI ${vni_id}"
    return 1
  fi

  # Bring up and remove /24 route
  ip link set "$new_iface" up
  ip route del 192.168.10.0/24 dev "$new_iface" 2>/dev/null || true

  # Exclude the new VNI's primary IP (read from API response — the interface
  # won't have an IP assigned since we don't run DHCP on auto-created VNIs)
  local primary_ip
  primary_ip=$(echo "$vni_response" | jq -r '.primary_ip.address // empty')
  if [[ -z "$primary_ip" ]]; then
    # Fallback to interface IP if DHCP ran
    primary_ip=$(ip -4 addr show "$new_iface" 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]}')
  fi
  if [[ -n "$primary_ip" ]]; then
    STATIC_RESERVED_IPS="${STATIC_RESERVED_IPS} ${primary_ip}"
    log "New VNI primary IP: ${primary_ip} (excluded)"
  fi

  # Register in VNI list
  VNI_IDS+=("$vni_id")
  VNI_IFACE["$vni_id"]="$new_iface"
  save_vni_list

  log "VNI ${vni_name} ready: ${vni_id} on ${new_iface}"
  return 0
}

# ── Route reconciliation ──

get_desired_ips() {
  local response next_url ips page_ips
  ips=""
  next_url="https://${REGION}.iaas.cloud.ibm.com/v1/instances?version=${API_VERSION}&generation=2&limit=100"

  while [[ -n "$next_url" ]]; do
    response=$(curl -sf "$next_url" -H "Authorization: Bearer $IAM_TOKEN")
    if [[ -z "$response" ]]; then
      log "ERROR: VPC API request failed"
      return 1
    fi

    page_ips=$(echo "$response" | jq -r \
      ".instances[] |
       select(.primary_network_interface.subnet.id==\"${SUBNET_A_ID}\") |
       .primary_network_interface.primary_ip.address")
    ips="${ips}${ips:+$'\n'}${page_ips}"

    next_url=$(echo "$response" | jq -r '.next.href // empty')
  done

  echo "$ips" | sort -u | grep -v '^$' || true
}

get_current_ips() {
  ip route show | awk -v iface="$SUBNET_A_IFACE" \
    '/^192\.168\.10\.[0-9]+/ && $0 ~ "dev " iface { split($1,a,"/"); print a[1] }' | sort -u
}

reconcile_routes() {
  local desired="$1"
  local current added removed

  current=$(get_current_ips)

  added=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$current" | grep -qx "$ip"; then
      ip route replace "${ip}/32" dev "$SUBNET_A_IFACE"
      log "Added route: ${ip}/32 dev ${SUBNET_A_IFACE}"
      added=$((added + 1))
    fi
  done <<< "$desired"

  removed=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$desired" | grep -qx "$ip"; then
      ip route del "${ip}/32" dev "$SUBNET_A_IFACE" 2>/dev/null
      log "Removed stale route: ${ip}/32"
      removed=$((removed + 1))
    fi
  done <<< "$current"

  if [[ "$added" -gt 0 || "$removed" -gt 0 ]]; then
    local desired_count current_count
    desired_count=$(echo "$desired" | grep -c . || true)
    current_count=$(echo "$current" | grep -c . || true)
    log "Routes reconciled: +${added} -${removed} (${desired_count} desired, was ${current_count})"
  fi
}

# ── VMware IP auto-management (multi-VNI) ──

get_vmware_candidate_ips() {
  local vpc_ips="$1"
  local candidates=""

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    local ip state
    ip=$(echo "$line" | awk '{print $1}')
    state=$(echo "$line" | awk '{for(i=1;i<=NF;i++) if($i~/REACHABLE|STALE|DELAY|PROBE|NOARP|PERMANENT/) print $i}')

    [[ -z "$state" ]] && continue
    [[ "$ip" != 192.168.10.* ]] && continue
    [[ "$ip" == "$BRIDGE_OVERLAY_IP" ]] && continue
    [[ "$ip" == "$VMWARE_BRIDGE_IP" ]] && continue
    [[ "$ip" == "192.168.10.1" ]] && continue
    echo "$STATIC_RESERVED_IPS" | grep -qw "$ip" && continue
    echo "$vpc_ips" | grep -qx "$ip" && continue

    candidates="${candidates}${candidates:+$'\n'}${ip}"
  done < <(ip neigh show dev "$BRIDGE_IFACE" 2>/dev/null)

  echo "$candidates" | sort -u | grep -v '^$' || true
}

# Query ALL VNIs for their reserved IPs. Returns: address\trip_id\tvni_id
get_all_vni_ips() {
  local all_ips=""
  for vni_id in "${VNI_IDS[@]}"; do
    local response
    response=$(vpc_api GET "/v1/virtual_network_interfaces/${vni_id}/ips")
    if [[ -z "$response" ]]; then
      log "WARNING: Failed to query IPs for VNI ${vni_id}"
      continue
    fi
    local vni_ips
    vni_ips=$(echo "$response" | jq -r ".ips[] | \"\(.address)\t\(.id)\t${vni_id}\"")
    all_ips="${all_ips}${all_ips:+$'\n'}${vni_ips}"
  done
  echo "$all_ips"
}

# Find a VNI with available IP capacity. Returns "vni_id:iface" or empty.
get_vni_with_capacity() {
  for vni_id in "${VNI_IDS[@]}"; do
    local ip_count
    ip_count=$(vpc_api GET "/v1/virtual_network_interfaces/${vni_id}/ips" | jq '.ips | length')
    if [[ "$ip_count" -lt "$MAX_VNI_SECONDARY_IPS" ]]; then
      echo "${vni_id}:${VNI_IFACE[$vni_id]}"
      return 0
    fi
  done
  return 1
}

# Reserve a VMware IP on a specific VNI
reserve_vmware_ip() {
  local ip="$1" vni_id="$2"
  local rip_name="l2ext-auto-${ip##*.}"
  local rip_response rip_id

  rip_response=$(vpc_api POST "/v1/subnets/${SUBNET_A_ID}/reserved_ips" \
    "{\"name\": \"${rip_name}\", \"address\": \"${ip}\"}")

  rip_id=$(echo "$rip_response" | jq -r '.id // empty')
  if [[ -z "$rip_id" ]]; then
    local err_msg
    err_msg=$(echo "$rip_response" | jq -r '.errors[0].message // "unknown error"')
    log "ERROR: Failed to reserve IP ${ip}: ${err_msg}"
    return 1
  fi

  vpc_api PUT "/v1/virtual_network_interfaces/${vni_id}/ips/${rip_id}" >/dev/null
  log "Reserved and bound ${ip} on VNI ${vni_id} (${rip_name}, id=${rip_id})"

  # Track mapping
  IP_VNI["$ip"]="$vni_id"
  IP_IFACE["$ip"]="${VNI_IFACE[$vni_id]}"
  return 0
}

# Remove a reserved IP from a specific VNI
remove_reserved_ip() {
  local ip="$1" rip_id="$2" vni_id="$3"

  vpc_api DELETE "/v1/virtual_network_interfaces/${vni_id}/ips/${rip_id}" 2>/dev/null || true
  vpc_api DELETE "/v1/subnets/${SUBNET_A_ID}/reserved_ips/${rip_id}" 2>/dev/null || true
  log "Removed reserved IP ${ip} from VNI ${vni_id} (${rip_id})"

  unset IP_VNI["$ip"]
  unset IP_IFACE["$ip"]
}

# Add TEE+DROP iptables rules on the correct interface for an IP
add_tee_drop_rules() {
  local ip="$1" iface="$2"
  iptables -t mangle -C PREROUTING -i "$iface" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP" 2>/dev/null || \
    iptables -t mangle -A PREROUTING -i "$iface" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP"
  iptables -t mangle -C PREROUTING -i "$iface" -d "$ip" -j DROP 2>/dev/null || \
    iptables -t mangle -A PREROUTING -i "$iface" -d "$ip" -j DROP
  log "Added TEE+DROP for ${ip} on ${iface}"
}

# Remove TEE+DROP iptables rules from the correct interface
remove_tee_drop_rules() {
  local ip="$1" iface="$2"
  iptables -t mangle -D PREROUTING -i "$iface" -d "$ip" -j DROP 2>/dev/null || true
  iptables -t mangle -D PREROUTING -i "$iface" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP" 2>/dev/null || true
  log "Removed TEE+DROP for ${ip} on ${iface}"
}

# Write auto-managed IP state (IP:VNI_ID:IFACE per line)
save_vmware_state() {
  local tmp="${VMWARE_STATE_FILE}.tmp"
  : > "$tmp"
  for ip in "${!IP_VNI[@]}"; do
    echo "${ip}:${IP_VNI[$ip]}:${IP_IFACE[$ip]}" >> "$tmp"
  done
  mv -f "$tmp" "$VMWARE_STATE_FILE"
}

# Load IP-to-VNI mappings from state file (for boot persistence)
load_vmware_state() {
  [[ -f "$VMWARE_STATE_FILE" ]] || return
  while IFS=: read -r ip vni_id iface; do
    [[ -z "$ip" ]] && continue
    if [[ -z "$vni_id" ]]; then
      # Backward-compatible: old format (IP only) — assume first VNI
      vni_id="${VNI_IDS[0]:-}"
      iface="${VNI_IFACE[$vni_id]:-}"
    fi
    if [[ -n "$vni_id" && -n "$iface" ]]; then
      IP_VNI["$ip"]="$vni_id"
      IP_IFACE["$ip"]="$iface"
    fi
  done < "$VMWARE_STATE_FILE"
}

# Reconcile VMware VNI reserved IPs and TEE+DROP rules across all VNIs
reconcile_vmware_ips() {
  local vpc_ips="$1"

  local candidates
  candidates=$(get_vmware_candidate_ips "$vpc_ips")

  local all_vni_ips
  all_vni_ips=$(get_all_vni_ips) || return

  # Build list of auto-managed IPs from all VNIs (exclude static and VPC VSI IPs)
  local current_auto_ips=""
  while IFS=$'\t' read -r addr rip_id vni_id; do
    [[ -z "$addr" ]] && continue
    echo "$STATIC_RESERVED_IPS" | grep -qw "$addr" && continue
    echo "$vpc_ips" | grep -qx "$addr" && continue
    current_auto_ips="${current_auto_ips}${current_auto_ips:+$'\n'}${addr}"
    # Update IP-to-VNI mapping from API truth
    IP_VNI["$addr"]="$vni_id"
    IP_IFACE["$addr"]="${VNI_IFACE[$vni_id]:-}"
  done <<< "$all_vni_ips"

  # ADD: candidates not yet reserved on any VNI
  local added=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$current_auto_ips" | grep -qx "$ip"; then
      # Find a VNI with capacity
      local target
      target=$(get_vni_with_capacity) || target=""

      # No capacity — try creating a new VNI
      if [[ -z "$target" ]]; then
        if [[ ${#VNI_IDS[@]} -lt "$MAX_SUBNET_A_VNIS" ]]; then
          if create_and_attach_vni; then
            local new_vni="${VNI_IDS[-1]}"
            target="${new_vni}:${VNI_IFACE[$new_vni]}"
          fi
        else
          log "WARNING: All VNI slots exhausted (${#VNI_IDS[@]}/${MAX_SUBNET_A_VNIS}) — cannot reserve ${ip}"
          continue
        fi
      fi

      if [[ -z "$target" ]]; then
        log "WARNING: No VNI available for ${ip}"
        continue
      fi

      local target_vni="${target%%:*}"
      local target_iface="${target##*:}"

      if reserve_vmware_ip "$ip" "$target_vni"; then
        add_tee_drop_rules "$ip" "$target_iface"
        added=$((added + 1))
        STALE_COUNTERS["$ip"]=0
      fi
    else
      STALE_COUNTERS["$ip"]=0
    fi
  done <<< "$candidates"

  # CLEANUP: auto-managed IPs no longer seen as candidates
  local removed=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$candidates" | grep -qx "$ip"; then
      STALE_COUNTERS["$ip"]=$(( ${STALE_COUNTERS["$ip"]:-0} + 1 ))
      if [[ "${STALE_COUNTERS["$ip"]}" -ge "$STALE_CYCLES_BEFORE_CLEANUP" ]]; then
        local rip_id vni_id iface
        vni_id="${IP_VNI[$ip]:-}"
        iface="${IP_IFACE[$ip]:-}"
        rip_id=$(echo "$all_vni_ips" | awk -F'\t' -v addr="$ip" '$1==addr {print $2}')
        if [[ -n "$rip_id" && -n "$vni_id" && -n "$iface" ]]; then
          remove_tee_drop_rules "$ip" "$iface"
          remove_reserved_ip "$ip" "$rip_id" "$vni_id"
          removed=$((removed + 1))
          unset STALE_COUNTERS["$ip"]
        fi
      else
        log "VMware IP ${ip} stale cycle ${STALE_COUNTERS["$ip"]}/${STALE_CYCLES_BEFORE_CLEANUP}"
      fi
    fi
  done <<< "$current_auto_ips"

  if [[ "$added" -gt 0 || "$removed" -gt 0 ]]; then
    log "VMware IPs reconciled: +${added} -${removed} (${#IP_VNI[@]} managed across ${#VNI_IDS[@]} VNIs)"
  fi

  save_vmware_state
}

# ── Combined reconciliation ──

reconcile_all() {
  local desired_vpc_ips
  if ! desired_vpc_ips=$(get_desired_ips); then
    log "Skipping reconciliation — API query failed (keeping existing state)"
    return
  fi

  reconcile_routes "$desired_vpc_ips"

  if [[ ${#VNI_IDS[@]} -gt 0 ]]; then
    reconcile_vmware_ips "$desired_vpc_ips"
  fi
}

# ── Main ──

main() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    log "ERROR: Config file not found: $CONFIG_FILE"
    exit 1
  fi

  # shellcheck disable=SC1090
  source "$CONFIG_FILE"

  for var in SUBNET_A_ID SUBNET_A_IFACE REGION POLL_INTERVAL TRUSTED_PROFILE_ID; do
    if [[ -z "${!var:-}" ]]; then
      log "ERROR: Required config variable $var is not set"
      exit 1
    fi
  done

  # Defaults for optional config
  BRIDGE_IFACE="${BRIDGE_IFACE:-br0}"
  VMWARE_BRIDGE_IP="${VMWARE_BRIDGE_IP:-192.168.10.253}"
  BRIDGE_OVERLAY_IP="${BRIDGE_OVERLAY_IP:-192.168.10.254}"
  MAX_VNI_SECONDARY_IPS="${MAX_VNI_SECONDARY_IPS:-7}"
  STATIC_RESERVED_IPS="${STATIC_RESERVED_IPS:-192.168.10.253 192.168.10.254}"
  STALE_CYCLES_BEFORE_CLEANUP="${STALE_CYCLES_BEFORE_CLEANUP:-5}"
  MAX_SUBNET_A_VNIS="${MAX_SUBNET_A_VNIS:-4}"
  SG_ID="${SG_ID:-}"
  RESOURCE_GROUP_ID="${RESOURCE_GROUP_ID:-}"

  mkdir -p "$STATE_DIR"

  # Load or initialize VNI list
  load_vni_list

  # Get instance ID for VNI creation (from metadata service — requires instance identity token)
  local meta_token
  meta_token=$(get_instance_token)
  if [[ -n "$meta_token" ]]; then
    INSTANCE_ID=$(curl -sf "http://169.254.169.254/metadata/v1/instance?version=2022-08-08" \
      -H "Metadata-Flavor: ibm" \
      -H "Authorization: Bearer ${meta_token}" | jq -r '.id // empty' 2>/dev/null)
  fi
  if [[ -z "${INSTANCE_ID:-}" ]]; then
    log "WARNING: Could not get instance ID from metadata — VNI auto-creation disabled"
  else
    log "Instance ID: ${INSTANCE_ID}"
  fi

  log "Starting (subnet=${SUBNET_A_ID}, iface=${SUBNET_A_IFACE}, interval=${POLL_INTERVAL}s, vnis=${#VNI_IDS[@]})"

  # Re-map VNI interfaces (handles name changes across reboots)
  if ensure_iam_token; then
    remap_vni_interfaces
  fi

  # Exclude VNI primary IPs and prepare interfaces
  exclude_vni_primary_ips
  prepare_vni_interfaces

  # Load persisted IP-to-VNI mappings
  load_vmware_state

  # Immediate first reconciliation
  if ensure_iam_token; then
    reconcile_all
  else
    log "Initial token acquisition failed — will retry"
  fi

  while true; do
    sleep "$POLL_INTERVAL"
    if ensure_iam_token; then
      reconcile_all
    else
      log "Token refresh failed — skipping cycle"
    fi
  done
}

main "$@"
