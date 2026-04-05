#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

source "${PROJECT_ROOT}/lib/common.sh"
source "${PROJECT_ROOT}/lib/ssh.sh"

load_env
load_config
load_state

HEALTH_DIR="${PROJECT_ROOT}/l2vpn-health"

log_info "=== Stage 12: Deploy L2 VPN Health Server ==="

# --- VPC VSI ---
log_info "Deploying health server to VPC VSI (${L2VPN_PRIVATE_IP})..."

# Copy health app to VSI
scp_to_vsi "${L2VPN_PRIVATE_IP}" "${HEALTH_DIR}" "/tmp/l2vpn-health"

# Run install on VPC VSI
run_on_vsi "${L2VPN_PRIVATE_IP}" "
    cd /tmp/l2vpn-health
    bash install.sh vpc https://172.16.255.2
    rm -rf /tmp/l2vpn-health
"

# Capture VPC auth credentials
VPC_HEALTH_PASS=$(run_on_vsi "${L2VPN_PRIVATE_IP}" "cat /etc/l2ext/health-auth.conf | cut -d: -f2")
save_state "VPC_HEALTH_PASS" "$VPC_HEALTH_PASS"

log_info "VPC VSI health server deployed."

# --- VMware Host ---
log_info "Deploying health server to VMware host (${VMWARE_L2VPN_HOST_IP})..."

# Copy via jump host: first to VPC VSI, then to VMware
scp_to_vsi "${L2VPN_PRIVATE_IP}" "${HEALTH_DIR}" "/tmp/l2vpn-health-vmware"

run_on_vsi "${L2VPN_PRIVATE_IP}" "
    scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR /tmp/l2vpn-health-vmware ${VMWARE_SSH_USER}@${VMWARE_L2VPN_HOST_IP}:/tmp/l2vpn-health
    rm -rf /tmp/l2vpn-health-vmware
"

# Run install on VMware host
run_on_vmware "
    cd /tmp/l2vpn-health
    sudo bash install.sh vmware
    rm -rf /tmp/l2vpn-health
"

log_info "VMware host health server deployed."

# --- Verify ---
log_info "Verifying health endpoints..."
sleep 3

VPC_HEALTH=$(run_on_vsi "${L2VPN_PRIVATE_IP}" "curl -sk https://localhost/api/health -u admin:${VPC_HEALTH_PASS}")
VPC_STATUS=$(echo "$VPC_HEALTH" | jq -r '.overall')
log_info "VPC health: ${VPC_STATUS}"

log_info "=== Stage 12 complete ==="
