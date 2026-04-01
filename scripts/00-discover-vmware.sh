#!/usr/bin/env bash
# Discover VMware VM details from vCenter API and populate config/vpc.conf

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"
source "${SCRIPT_DIR}/../lib/vcenter.sh"

load_env
load_config
check_prereqs

CONF_FILE="${PROJECT_ROOT}/config/vpc.conf"

log_info "Connecting to vCenter at ${vCenter_IP_address}"
vc_get_session

# List all VMs
log_info "Discovering VMs..."
ALL_VMS=$(vc_api GET "/rest/vcenter/vm" | jq -r '.value[] | "\(.vm)\t\(.name)\t\(.power_state)"')

echo ""
echo "Available VMs:"
echo "──────────────────────────────────────────────────"
printf "%-12s %-30s %s\n" "ID" "NAME" "STATE"
echo "──────────────────────────────────────────────────"
echo "$ALL_VMS" | while IFS=$'\t' read -r vm_id vm_name vm_state; do
  printf "%-12s %-30s %s\n" "$vm_id" "$vm_name" "$vm_state"
done
echo ""

# Get detailed network info for each VM
log_info "Fetching network details for all VMs..."
echo ""
echo "VM Network Details:"
echo "══════════════════════════════════════════════════════════════"

DISCOVERED=()

echo "$ALL_VMS" | while IFS=$'\t' read -r vm_id vm_name vm_state; do
  # Get NICs
  NICS=$(vc_api GET "/rest/vcenter/vm/${vm_id}/hardware/ethernet" | jq -r '.value[]?.nic // empty' 2>/dev/null)

  if [[ -z "$NICS" ]]; then
    continue
  fi

  echo ""
  echo "VM: $vm_name ($vm_id) — $vm_state"

  for nic in $NICS; do
    NIC_INFO=$(vc_api GET "/rest/vcenter/vm/${vm_id}/hardware/ethernet/${nic}")
    MAC=$(echo "$NIC_INFO" | jq -r '.value.mac_address // "unknown"')
    BACKING=$(echo "$NIC_INFO" | jq -r '.value.backing.network // .value.backing.network_name // "unknown"')
    echo "  NIC $nic: MAC=$MAC  Network=$BACKING"
  done

  # Get guest IP (requires VMware Tools running)
  GUEST_INFO=$(vc_api GET "/rest/vcenter/vm/${vm_id}/guest/identity" 2>/dev/null)
  GUEST_IP=$(echo "$GUEST_INFO" | jq -r '.value.ip_address // "n/a"' 2>/dev/null)
  GUEST_HOST=$(echo "$GUEST_INFO" | jq -r '.value.host_name // "n/a"' 2>/dev/null)
  echo "  Guest IP: $GUEST_IP  Hostname: $GUEST_HOST"
done

echo ""
echo "══════════════════════════════════════════════════════════════"
echo ""

# Interactive: ask user to identify VMs
echo "Now let's identify which VMs are which."
echo ""

# VM-A (first on-prem workload VM, e.g. 192.168.10.50)
read -rp "Enter the vCenter VM name for VM-A (on-prem workload, ${VMWARE_VM_A_IP}): " INPUT_VM_A_NAME
if [[ -n "$INPUT_VM_A_NAME" ]]; then
  VM_A_ID=$(vc_find_vm "$INPUT_VM_A_NAME")
  VM_A_MAC=$(vc_api GET "/rest/vcenter/vm/${VM_A_ID}/hardware/ethernet" | \
    jq -r '.value[0].nic' | xargs -I{} sh -c "curl -sk -H 'vmware-api-session-id: ${VC_SESSION_ID}' '${VC_BASE_URL}/rest/vcenter/vm/${VM_A_ID}/hardware/ethernet/{}'" | \
    jq -r '.value.mac_address')
  log_info "VM-A: $INPUT_VM_A_NAME → MAC: $VM_A_MAC"

  sed -i.bak "s|^VMWARE_VM_A_NAME=.*|VMWARE_VM_A_NAME=\"${INPUT_VM_A_NAME}\"|" "$CONF_FILE"
  sed -i.bak "s|^VMWARE_VM_A_MAC=.*|VMWARE_VM_A_MAC=\"${VM_A_MAC}\"|" "$CONF_FILE"
fi

# VM-B (second on-prem workload VM, e.g. 192.168.10.60)
read -rp "Enter the vCenter VM name for VM-B (on-prem workload, ${VMWARE_VM_B_IP}): " INPUT_VM_B_NAME
if [[ -n "$INPUT_VM_B_NAME" ]]; then
  VM_B_ID=$(vc_find_vm "$INPUT_VM_B_NAME")
  VM_B_MAC=$(vc_api GET "/rest/vcenter/vm/${VM_B_ID}/hardware/ethernet" | \
    jq -r '.value[0].nic' | xargs -I{} sh -c "curl -sk -H 'vmware-api-session-id: ${VC_SESSION_ID}' '${VC_BASE_URL}/rest/vcenter/vm/${VM_B_ID}/hardware/ethernet/{}'" | \
    jq -r '.value.mac_address')
  log_info "VM-B: $INPUT_VM_B_NAME → MAC: $VM_B_MAC"

  sed -i.bak "s|^VMWARE_VM_B_NAME=.*|VMWARE_VM_B_NAME=\"${INPUT_VM_B_NAME}\"|" "$CONF_FILE"
  sed -i.bak "s|^VMWARE_VM_B_MAC=.*|VMWARE_VM_B_MAC=\"${VM_B_MAC}\"|" "$CONF_FILE"
fi

# L2 VPN Host
read -rp "Enter the private IP of the VMware L2 VPN Host (reachable via TGW): " INPUT_L2VPN_IP
if [[ -n "$INPUT_L2VPN_IP" ]]; then
  sed -i.bak "s|^VMWARE_L2VPN_HOST_IP=.*|VMWARE_L2VPN_HOST_IP=\"${INPUT_L2VPN_IP}\"|" "$CONF_FILE"
  log_info "L2 VPN Host IP set to: $INPUT_L2VPN_IP"
fi

# Clean up sed backup files
rm -f "${CONF_FILE}.bak"

echo ""
log_info "config/vpc.conf updated with discovered values"
echo ""
echo "Updated values:"
grep -E "^VMWARE_" "$CONF_FILE"
