#!/usr/bin/env bash
# Create VPC, Subnet A (workload), and Subnet B (transit)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

# Create VPC
VPC_ID=$(ic_ensure_vpc "$VPC_NAME")

# Add address prefixes for our CIDRs (VPC defaults don't include them)
for prefix_name_cidr in "l2ext-workload:$SUBNET_A_CIDR" "l2ext-transit:$SUBNET_B_CIDR"; do
  pname="${prefix_name_cidr%%:*}"
  pcidr="${prefix_name_cidr##*:}"
  existing=$(ibmcloud is vpc-address-prefixes "$VPC_ID" --output json 2>/dev/null | jq -r ".[] | select(.name==\"$pname\") | .id")
  if [[ -z "$existing" ]]; then
    log_info "Adding address prefix: $pname ($pcidr)"
    ibmcloud is vpc-address-prefix-create "$pname" "$VPC_ID" "$ZONE" "$pcidr" >/dev/null 2>&1
  fi
done

# Create Subnet A (workload — 192.168.10.0/24)
SUBNET_A_ID=$(ic_ensure_subnet "$SUBNET_A_NAME" "$VPC_ID" "$SUBNET_A_CIDR" "$ZONE")
save_state "SUBNET_A_ID" "$SUBNET_A_ID"

# Create Subnet B (transit)
SUBNET_B_ID=$(ic_ensure_subnet "$SUBNET_B_NAME" "$VPC_ID" "$SUBNET_B_CIDR" "$ZONE")
save_state "SUBNET_B_ID" "$SUBNET_B_ID"

# Public gateway on Subnet B — required for outbound internet (apt, GitHub)
PGW_NAME="l2ext-pgw"
PGW_ID=$(ibmcloud is public-gateways --output json 2>/dev/null | jq -r ".[] | select(.name==\"$PGW_NAME\" and .vpc.id==\"$VPC_ID\") | .id" | head -1)
if [[ -n "$PGW_ID" ]]; then
  log_info "Public gateway '$PGW_NAME' already exists: $PGW_ID"
else
  log_info "Creating public gateway '$PGW_NAME' in zone $ZONE"
  PGW_ID=$(ibmcloud is public-gateway-create "$PGW_NAME" "$VPC_ID" "$ZONE" --output json 2>/dev/null | jq -r '.id // empty')
  log_info "Public gateway created: $PGW_ID"
fi
save_state "PGW_ID" "$PGW_ID"

# Attach public gateway to Subnet B
CURRENT_PGW=$(ibmcloud is subnet "$SUBNET_B_ID" --output json 2>/dev/null | jq -r '.public_gateway.id // empty')
if [[ "$CURRENT_PGW" == "$PGW_ID" ]]; then
  log_info "Subnet B already has public gateway attached"
else
  log_info "Attaching public gateway to Subnet B"
  ibmcloud is subnet-update "$SUBNET_B_ID" --pgw "$PGW_ID" --output json >/dev/null 2>&1
  log_info "Public gateway attached to Subnet B"
fi

log_info "VPC provisioning complete"
log_info "  VPC:      $VPC_ID"
log_info "  Subnet A: $SUBNET_A_ID ($SUBNET_A_CIDR)"
log_info "  Subnet B: $SUBNET_B_ID ($SUBNET_B_CIDR)"
