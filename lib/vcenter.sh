#!/usr/bin/env bash
# vCenter REST API helpers for VM power operations

VC_BASE_URL="https://${vCenter_IP_address}"
VC_SESSION_ID=""

# Get a vCenter session token
vc_get_session() {
  VC_SESSION_ID=$(curl -sk -X POST \
    "${VC_BASE_URL}/rest/com/vmware/cis/session" \
    -u "${vCenter_username}:${vCenter_password}" \
    -H "Content-Type: application/json" | jq -r '.value')

  if [[ -z "$VC_SESSION_ID" || "$VC_SESSION_ID" == "null" ]]; then
    log_error "Failed to get vCenter session"
    exit 1
  fi
  log_info "vCenter session established"
}

# Helper for authenticated vCenter API calls
vc_api() {
  local method="$1" path="$2"
  shift 2
  curl -sk -X "$method" \
    "${VC_BASE_URL}${path}" \
    -H "vmware-api-session-id: ${VC_SESSION_ID}" \
    -H "Content-Type: application/json" \
    "$@"
}

# Find VM by name, return VM ID
vc_find_vm() {
  local name="$1"
  local vm_id

  vm_id=$(vc_api GET "/rest/vcenter/vm?filter.names=${name}" | jq -r '.value[0].vm')

  if [[ -z "$vm_id" || "$vm_id" == "null" ]]; then
    log_error "VM '$name' not found in vCenter"
    exit 1
  fi

  log_info "Found VM '$name': $vm_id"
  echo "$vm_id"
}

# Get VM power state
vc_get_power_state() {
  local vm_id="$1"
  vc_api GET "/rest/vcenter/vm/${vm_id}/power" | jq -r '.value.state'
}

# Power off a VM
vc_power_off() {
  local vm_id="$1"
  local state

  state=$(vc_get_power_state "$vm_id")
  if [[ "$state" == "POWERED_OFF" ]]; then
    log_info "VM $vm_id is already powered off"
    return 0
  fi

  log_info "Powering off VM $vm_id"
  vc_api POST "/rest/vcenter/vm/${vm_id}/power/stop" >/dev/null

  # Wait for power off
  local attempts=0
  while (( attempts < 30 )); do
    state=$(vc_get_power_state "$vm_id")
    if [[ "$state" == "POWERED_OFF" ]]; then
      log_info "VM $vm_id powered off"
      return 0
    fi
    sleep 2
    attempts=$((attempts + 1))
  done

  log_error "VM $vm_id did not power off within 60s"
  exit 1
}

# Power on a VM
vc_power_on() {
  local vm_id="$1"
  local state

  state=$(vc_get_power_state "$vm_id")
  if [[ "$state" == "POWERED_ON" ]]; then
    log_info "VM $vm_id is already powered on"
    return 0
  fi

  log_info "Powering on VM $vm_id"
  vc_api POST "/rest/vcenter/vm/${vm_id}/power/start" >/dev/null

  local attempts=0
  while (( attempts < 30 )); do
    state=$(vc_get_power_state "$vm_id")
    if [[ "$state" == "POWERED_ON" ]]; then
      log_info "VM $vm_id powered on"
      return 0
    fi
    sleep 2
    attempts=$((attempts + 1))
  done

  log_error "VM $vm_id did not power on within 60s"
  exit 1
}
