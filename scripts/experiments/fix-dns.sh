#!/usr/bin/env bash
# Fix DNS on already-deployed VMware VMs — switch from 8.8.8.8 to IBM Cloud private DNS
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
load_env
load_config

# govc environment
export GOVC_URL="https://${vCenter_IP_address}"
export GOVC_USERNAME="${vCenter_username}"
export GOVC_PASSWORD="${vCenter_password}"
export GOVC_INSECURE=1
export GOVC_DATASTORE="vsanDatastore"
export GOVC_RESOURCE_POOL="/IBMCloud/host/vcsvsan/Resources"
export GOVC_DATACENTER=""
GOVC_DATACENTER=$(govc ls / | head -1 | sed 's|/||')
export GOVC_DATACENTER

DNS_SERVERS="[161.26.0.10, 161.26.0.11]"

fix_dns() {
  local vm_name="$1"
  log_info "Updating DNS on $vm_name"

  govc guest.run -vm "$vm_name" -l "root:Passw0rd!" bash -c "
    sed -i 's/addresses: \[8.8.8.8\]/addresses: [161.26.0.10, 161.26.0.11]/' /etc/netplan/99-static.yaml
    netplan apply
  "
  log_pass "DNS updated on $vm_name"
}

fix_dns "l2vpn-host"
fix_dns "vm-a"
fix_dns "vm-b"

log_pass "All VMs updated to IBM Cloud private DNS (161.26.0.10, 161.26.0.11)"
