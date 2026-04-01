#!/usr/bin/env bash
# SSH and SCP helpers

SSH_KEY_PATH="${PROJECT_ROOT}/state/l2ext_key"
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR"

# Run command on a VPC VSI via SSH (as root via sudo)
run_on_vsi() {
  local ip="$1"
  shift
  # shellcheck disable=SC2086
  echo "$*" | ssh $SSH_OPTS -i "$SSH_KEY_PATH" ubuntu@"$ip" "sudo bash -s"
}

# SCP file to a VPC VSI
scp_to_vsi() {
  local ip="$1" local_path="$2" remote_path="$3"
  # shellcheck disable=SC2086
  scp $SSH_OPTS -i "$SSH_KEY_PATH" "$local_path" ubuntu@"$ip":"$remote_path"
}

# Run command on VMware L2 VPN Host
run_on_vmware() {
  local ssh_args=""
  if [[ -n "${VMWARE_SSH_KEY:-}" ]]; then
    ssh_args="-i $VMWARE_SSH_KEY"
  fi
  # shellcheck disable=SC2086
  ssh $SSH_OPTS $ssh_args "${VMWARE_SSH_USER}@${VMWARE_L2VPN_HOST_IP}" "$@"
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
