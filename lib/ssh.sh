#!/usr/bin/env bash
# SSH and SCP helpers

SSH_KEY_PATH="${PROJECT_ROOT}/state/l2ext_key"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"
REPO_RAW_URL="https://raw.githubusercontent.com/neil1taylor/l2-unicast-stretched-network/main"

# Run command on a VPC VSI via SSH (as root via sudo)
run_on_vsi() {
  local ip="$1"
  shift
  # shellcheck disable=SC2086
  echo "set -euo pipefail; $*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$ip" "sudo bash -s"
}

# SCP file to a VPC VSI
scp_to_vsi() {
  local ip="$1" local_path="$2" remote_path="$3"
  # shellcheck disable=SC2086
  scp $SSH_OPTS -i "$SSH_KEY_PATH" "$local_path" ubuntu@"$ip":"$remote_path"
}

# Download a repo file directly to a VPC VSI
download_to_vsi() {
  local ip="$1" repo_path="$2" remote_path="$3"
  run_on_vsi "$ip" "curl -fsSL '${REPO_RAW_URL}/${repo_path}' -o '${remote_path}'"
}

# Run command on VMware L2 VPN Host (via L2 VPN VSI — Mac can't reach
# VMware classic VLAN directly, must route through VPC → TGW → VMware mgmt)
run_on_vmware() {
  local ssh_args="-J ubuntu@${L2VPN_PRIVATE_IP}"
  if [[ -n "${VMWARE_SSH_KEY:-}" ]]; then
    ssh_args="$ssh_args -i $VMWARE_SSH_KEY"
  fi
  # shellcheck disable=SC2086
  ssh $SSH_OPTS $ssh_args -i "$SSH_KEY_PATH" "${VMWARE_SSH_USER}@${VMWARE_L2VPN_HOST_IP}" "$@"
}

# Verify a VSI is reachable via SSH (single attempt, fast fail)
# Usage: require_ssh <ip> <label>
require_ssh() {
  local ip="$1"
  local label="${2:-$ip}"
  if [[ -z "${ip:-}" ]]; then
    log_error "$label IP is not set — was the VSI provisioned?"
    exit 1
  fi
  # shellcheck disable=SC2086
  if ! ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$ip" "echo ok" &>/dev/null; then
    log_error "Cannot reach $label ($ip) via SSH — is the VSI running?"
    exit 1
  fi
}

# Run command on a Subnet A VSI via L2 VPN VSI
# Subnet A (192.168.10.0/24) is only reachable through the L2 bridge —
# the L2 VPN VSI has /32 routes to Subnet A IPs via VPC gateway.
# Mac can't route there directly (TGW sends 192.168.10.0/24 to VMware).
run_on_subnet_a() {
  local ip="$1"
  shift
  # shellcheck disable=SC2086
  echo "set -euo pipefail; $*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "sudo bash -s"
}

# Verify a Subnet A VSI is reachable (via L2 VPN VSI)
require_subnet_a_ssh() {
  local ip="$1"
  local label="${2:-$ip}"
  if [[ -z "${ip:-}" ]]; then
    log_error "$label IP is not set — was the VSI provisioned?"
    exit 1
  fi
  # shellcheck disable=SC2086
  if ! ssh $SSH_OPTS -i "$SSH_KEY_PATH" -J ubuntu@"$L2VPN_PRIVATE_IP" ubuntu@"$ip" "echo ok" &>/dev/null; then
    log_error "Cannot reach $label ($ip) via L2 VPN VSI — is the VSI running and /32 route added?"
    exit 1
  fi
}

# Wait for SSH to become available
wait_for_ssh() {
  local ip="$1"
  local key="${2:-$SSH_KEY_PATH}"
  local timeout="${3:-300}"
  local interval=10
  local elapsed=0

  log_info "Waiting for SSH on $ip (timeout: ${timeout}s)"
  while (( elapsed < timeout )); do
    # shellcheck disable=SC2086
    if ssh $SSH_OPTS -i "$key" ubuntu@"$ip" "echo ok" &>/dev/null; then
      log_info "SSH available on $ip"
      return 0
    fi
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  log_error "SSH not available on $ip within ${timeout}s"
  exit 1
}
