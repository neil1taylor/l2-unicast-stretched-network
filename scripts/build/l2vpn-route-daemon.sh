#!/bin/bash
# Route and VMware IP reconciliation daemon for L2 VPN VSI.
# Polls VPC API for Subnet A VSIs and maintains /32 return routes.
# Discovers VMware VMs from bridge neighbor table and auto-manages
# VNI reserved IPs + TEE+DROP iptables rules.
# Authenticates via IBM Cloud Trusted Profile (instance identity).
# Deployed to /usr/local/bin/l2vpn-route-daemon.sh by script 10.

set -u

CONFIG_FILE="/etc/l2vpn-route-daemon.conf"
TAG="l2ext-route-daemon"
API_VERSION="2026-03-31"
STATE_DIR="/var/lib/l2ext"
STATE_FILE="${STATE_DIR}/vmware-ips.state"

# Cached IAM token and expiry (epoch seconds)
IAM_TOKEN=""
IAM_EXPIRY=0

# Stale counters: associative array of ip -> consecutive stale cycles
declare -A STALE_COUNTERS

log() { logger -t "$TAG" "$*"; }

# ── Authentication ──
# Uses the VPC metadata service to obtain IAM tokens in a single call.
# This avoids the external iam.cloud.ibm.com endpoint which is subject
# to account-level client ID enforcement (BXNIM0454E).

# Get instance identity token from metadata service
get_instance_token() {
  curl -sf -X PUT "http://169.254.169.254/instance_identity/v1/token?version=2022-08-08" \
    -H "Metadata-Flavor: ibm" \
    -H "Accept: application/json" \
    -d '{"expires_in": 300}' | jq -r '.access_token // empty'
}

# Exchange instance identity token for IAM token via metadata service
get_iam_token() {
  local instance_token="$1"
  curl -sf -X POST "http://169.254.169.254/instance_identity/v1/iam_token?version=2022-08-08" \
    -H "Metadata-Flavor: ibm" \
    -H "Accept: application/json" \
    -H "Authorization: Bearer ${instance_token}" \
    -d "{\"trusted_profile\": {\"id\": \"${TRUSTED_PROFILE_ID}\"}}"
}

# Refresh IAM token if expired or within 60s of expiry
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

  # Refresh 60s before actual expiry
  IAM_EXPIRY=$(( now + expires_in - 60 ))
  log "IAM token refreshed (expires in ${expires_in}s)"
  return 0
}

# ── VPC API helper ──

vpc_api() {
  local method="$1" path="$2" body="${3:-}"
  local url="https://${REGION}.iaas.cloud.ibm.com${path}"

  # Append version and generation if not already in the URL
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

# ── Route reconciliation ──

# Query VPC API for IPs of all instances on Subnet A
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

  # Return sorted, deduplicated, non-empty lines
  echo "$ips" | sort -u | grep -v '^$' || true
}

# Get current /32 routes managed by this daemon (192.168.10.X/32 dev SUBNET_A_IFACE)
get_current_ips() {
  ip route show | awk -v iface="$SUBNET_A_IFACE" \
    '/^192\.168\.10\.[0-9]+/ && $0 ~ "dev " iface { split($1,a,"/"); print a[1] }' | sort -u
}

reconcile_routes() {
  local desired="$1"
  local current added removed

  current=$(get_current_ips)

  # Add missing routes
  added=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$current" | grep -qx "$ip"; then
      ip route replace "${ip}/32" dev "$SUBNET_A_IFACE"
      log "Added route: ${ip}/32 dev ${SUBNET_A_IFACE}"
      added=$((added + 1))
    fi
  done <<< "$desired"

  # Remove stale routes
  removed=0
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$desired" | grep -qx "$ip"; then
      ip route del "${ip}/32" dev "$SUBNET_A_IFACE" 2>/dev/null
      log "Removed stale route: ${ip}/32"
      removed=$((removed + 1))
    fi
  done <<< "$current"

  local desired_count current_count
  desired_count=$(echo "$desired" | grep -c . || true)
  current_count=$(echo "$current" | grep -c . || true)

  if [[ "$added" -gt 0 || "$removed" -gt 0 ]]; then
    log "Routes reconciled: +${added} -${removed} (${desired_count} desired, was ${current_count})"
  fi
}

# ── VMware IP auto-management ──

# Discover VMware VM IPs from bridge neighbor table.
# Excludes infrastructure IPs and VPC VSI IPs.
get_vmware_candidate_ips() {
  local vpc_ips="$1"
  local candidates=""

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    local ip state
    ip=$(echo "$line" | awk '{print $1}')
    state=$(echo "$line" | awk '{for(i=1;i<=NF;i++) if($i~/REACHABLE|STALE|DELAY|PROBE|NOARP|PERMANENT/) print $i}')

    # Skip if no valid state (FAILED or incomplete)
    [[ -z "$state" ]] && continue

    # Must be in the overlay subnet
    [[ "$ip" != 192.168.10.* ]] && continue

    # Skip infrastructure IPs
    [[ "$ip" == "$BRIDGE_OVERLAY_IP" ]] && continue
    [[ "$ip" == "$VMWARE_BRIDGE_IP" ]] && continue
    [[ "$ip" == "192.168.10.1" ]] && continue
    echo "$STATIC_RESERVED_IPS" | grep -qw "$ip" && continue

    # Skip VPC VSI IPs (those are handled by route reconciliation)
    echo "$vpc_ips" | grep -qx "$ip" && continue

    candidates="${candidates}${candidates:+$'\n'}${ip}"
  done < <(ip neigh show dev "$BRIDGE_IFACE" 2>/dev/null)

  echo "$candidates" | sort -u | grep -v '^$' || true
}

# Query VPC API for IPs currently reserved on the secondary VNI.
# Returns tab-separated: address\tid
get_current_vni_ips() {
  local response
  response=$(vpc_api GET "/v1/virtual_network_interfaces/${SECONDARY_VNI_ID}/ips")
  if [[ -z "$response" ]]; then
    log "ERROR: Failed to query VNI reserved IPs"
    return 1
  fi
  echo "$response" | jq -r '.ips[] | "\(.address)\t\(.id)"'
}

# Reserve a VMware IP on the VNI: create reserved IP on subnet, then bind to VNI
reserve_vmware_ip() {
  local ip="$1"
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

  # Bind to VNI
  vpc_api PUT "/v1/virtual_network_interfaces/${SECONDARY_VNI_ID}/ips/${rip_id}" >/dev/null
  log "Reserved and bound ${ip} (${rip_name}, id=${rip_id})"
  return 0
}

# Remove a reserved IP: unbind from VNI, then delete from subnet
remove_reserved_ip() {
  local ip="$1" rip_id="$2"

  vpc_api DELETE "/v1/virtual_network_interfaces/${SECONDARY_VNI_ID}/ips/${rip_id}" 2>/dev/null || true
  vpc_api DELETE "/v1/subnets/${SUBNET_A_ID}/reserved_ips/${rip_id}" 2>/dev/null || true
  log "Removed reserved IP ${ip} (${rip_id})"
}

# Add TEE+DROP iptables rules for a VMware IP (idempotent)
add_tee_drop_rules() {
  local ip="$1"
  iptables -t mangle -C PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP" 2>/dev/null || \
    iptables -t mangle -A PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP"
  iptables -t mangle -C PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j DROP 2>/dev/null || \
    iptables -t mangle -A PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j DROP
  log "Added TEE+DROP rules for ${ip}"
}

# Remove TEE+DROP iptables rules for a VMware IP (reverse order: DROP first, then TEE)
remove_tee_drop_rules() {
  local ip="$1"
  iptables -t mangle -D PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j DROP 2>/dev/null || true
  iptables -t mangle -D PREROUTING -i "$SUBNET_A_IFACE" -d "$ip" -j TEE --gateway "$VMWARE_BRIDGE_IP" 2>/dev/null || true
  log "Removed TEE+DROP rules for ${ip}"
}

# Write auto-managed IPs to state file (atomic via temp + mv)
save_vmware_state() {
  local ips="$1"
  local tmp="${STATE_FILE}.tmp"
  echo "$ips" > "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

# Reconcile VMware VNI reserved IPs and TEE+DROP rules
reconcile_vmware_ips() {
  local vpc_ips="$1"

  local candidates
  candidates=$(get_vmware_candidate_ips "$vpc_ips")

  local current_vni_raw
  current_vni_raw=$(get_current_vni_ips) || return

  # Build list of auto-managed IPs (exclude static reservations)
  local current_auto_ips=""
  while IFS=$'\t' read -r addr rid; do
    [[ -z "$addr" ]] && continue
    echo "$STATIC_RESERVED_IPS" | grep -qw "$addr" && continue
    # Skip VPC VSI IPs (they have VNI reservations too, as the primary IP)
    echo "$vpc_ips" | grep -qx "$addr" && continue
    current_auto_ips="${current_auto_ips}${current_auto_ips:+$'\n'}${addr}"
  done <<< "$current_vni_raw"

  # Count total VNI IPs
  local total_vni_count
  total_vni_count=$(echo "$current_vni_raw" | grep -c . 2>/dev/null || echo 0)

  # ADD: candidates not yet reserved on VNI
  local added=0 newly_reserved=""
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    if ! echo "$current_auto_ips" | grep -qx "$ip"; then
      if [[ "$total_vni_count" -ge "$MAX_VNI_SECONDARY_IPS" ]]; then
        log "WARNING: VNI IP limit reached (${total_vni_count}/${MAX_VNI_SECONDARY_IPS}) — cannot reserve ${ip}"
        continue
      fi
      if reserve_vmware_ip "$ip"; then
        add_tee_drop_rules "$ip"
        total_vni_count=$((total_vni_count + 1))
        added=$((added + 1))
        newly_reserved="${newly_reserved}${newly_reserved:+$'\n'}${ip}"
        STALE_COUNTERS["$ip"]=0
      fi
    else
      # IP exists and is still a candidate — reset stale counter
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
        local rip_id
        rip_id=$(echo "$current_vni_raw" | awk -F'\t' -v addr="$ip" '$1==addr {print $2}')
        if [[ -n "$rip_id" ]]; then
          remove_tee_drop_rules "$ip"
          remove_reserved_ip "$ip" "$rip_id"
          removed=$((removed + 1))
          unset STALE_COUNTERS["$ip"]
        fi
      else
        log "VMware IP ${ip} stale cycle ${STALE_COUNTERS["$ip"]}/${STALE_CYCLES_BEFORE_CLEANUP}"
      fi
    fi
  done <<< "$current_auto_ips"

  if [[ "$added" -gt 0 || "$removed" -gt 0 ]]; then
    log "VMware IPs reconciled: +${added} -${removed} (${total_vni_count} VNI IPs total)"
  fi

  # Update state file with current auto-managed IPs (for boot persistence).
  # Include: existing auto-managed IPs still active or in stale grace period,
  # plus newly reserved IPs. Excludes IPs where reservation failed.
  local final_auto_ips=""
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    # Keep IPs that are candidates OR still within stale grace period
    if echo "$candidates" | grep -qx "$ip" || [[ -n "${STALE_COUNTERS[$ip]:-}" ]]; then
      final_auto_ips="${final_auto_ips}${final_auto_ips:+$'\n'}${ip}"
    fi
  done <<< "$current_auto_ips"
  # Add only IPs that were successfully reserved this cycle
  while IFS= read -r ip; do
    [[ -z "$ip" ]] && continue
    final_auto_ips="${final_auto_ips}${final_auto_ips:+$'\n'}${ip}"
  done <<< "$newly_reserved"
  save_vmware_state "$final_auto_ips"
}

# ── Combined reconciliation ──

reconcile_all() {
  local desired_vpc_ips
  if ! desired_vpc_ips=$(get_desired_ips); then
    log "Skipping reconciliation — API query failed (keeping existing state)"
    return
  fi

  reconcile_routes "$desired_vpc_ips"

  # VMware IP management (only if VNI config is present)
  if [[ -n "${SECONDARY_VNI_ID:-}" ]]; then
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

  # Set defaults for optional VMware IP management config
  BRIDGE_IFACE="${BRIDGE_IFACE:-br0}"
  VMWARE_BRIDGE_IP="${VMWARE_BRIDGE_IP:-192.168.10.253}"
  BRIDGE_OVERLAY_IP="${BRIDGE_OVERLAY_IP:-192.168.10.254}"
  MAX_VNI_SECONDARY_IPS="${MAX_VNI_SECONDARY_IPS:-7}"
  STATIC_RESERVED_IPS="${STATIC_RESERVED_IPS:-192.168.10.253 192.168.10.254}"
  STALE_CYCLES_BEFORE_CLEANUP="${STALE_CYCLES_BEFORE_CLEANUP:-5}"

  # Auto-detect the VNI primary IP from the Subnet A interface and add to exclusions.
  # This IP is assigned by VPC when the VNI is created — it must never be removed.
  local vni_primary_ip
  vni_primary_ip=$(ip -4 addr show "$SUBNET_A_IFACE" 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]}')
  if [[ -n "$vni_primary_ip" ]]; then
    STATIC_RESERVED_IPS="${STATIC_RESERVED_IPS} ${vni_primary_ip}"
    log "VNI primary IP detected: ${vni_primary_ip} (added to exclusions)"
  fi

  # Ensure state directory exists
  mkdir -p "$STATE_DIR"

  local vmware_msg=""
  if [[ -n "${SECONDARY_VNI_ID:-}" ]]; then
    vmware_msg=", vmware-ip-mgmt=enabled, vni=${SECONDARY_VNI_ID}"
  fi

  log "Starting (subnet=${SUBNET_A_ID}, iface=${SUBNET_A_IFACE}, interval=${POLL_INTERVAL}s${vmware_msg})"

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
