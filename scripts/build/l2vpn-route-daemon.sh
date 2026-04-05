#!/bin/bash
# Route reconciliation daemon for L2 VPN VSI.
# Polls VPC API for Subnet A VSIs and maintains /32 return routes.
# Authenticates via IBM Cloud Trusted Profile (instance identity).
# Deployed to /usr/local/bin/l2vpn-route-daemon.sh by script 10.

set -u

CONFIG_FILE="/etc/l2vpn-route-daemon.conf"
TAG="l2ext-route-daemon"
API_VERSION="2026-03-31"

# Cached IAM token and expiry (epoch seconds)
IAM_TOKEN=""
IAM_EXPIRY=0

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
  local desired current added removed

  desired=$(get_desired_ips)
  if [[ $? -ne 0 ]]; then
    log "Skipping reconciliation — API query failed (keeping existing routes)"
    return
  fi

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
    log "Reconciled: +${added} -${removed} (${desired_count} desired, was ${current_count})"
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

  log "Starting (subnet=${SUBNET_A_ID}, iface=${SUBNET_A_IFACE}, interval=${POLL_INTERVAL}s)"

  # Immediate first reconciliation
  if ensure_iam_token; then
    reconcile_routes
  else
    log "Initial token acquisition failed — will retry"
  fi

  while true; do
    sleep "$POLL_INTERVAL"
    if ensure_iam_token; then
      reconcile_routes
    else
      log "Token refresh failed — skipping cycle"
    fi
  done
}

main "$@"
