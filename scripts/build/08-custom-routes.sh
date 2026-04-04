#!/usr/bin/env bash
# Create egress routing table on Subnet A with default route via L2 VPN VSI

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../../lib/common.sh"
source "${SCRIPT_DIR}/../../lib/ibmcloud.sh"
init

ic_login

require_state VPC_ID SUBNET_A_ID L2VPN_PRIVATE_IP

RT_NAME="l2ext-egress-rt"

# Check if routing table already exists
ROUTING_TABLE_ID=$(ibmcloud is vpc-routing-tables "$VPC_ID" --output json 2>/dev/null | \
  jq -r ".[] | select(.name==\"$RT_NAME\") | .id" | head -1)

if [[ -n "$ROUTING_TABLE_ID" ]]; then
  log_info "Routing table '$RT_NAME' already exists: $ROUTING_TABLE_ID"
else
  log_info "Creating routing table '$RT_NAME'"
  ROUTING_TABLE_ID=$(ibmcloud is vpc-routing-table-create "$VPC_ID" \
    --name "$RT_NAME" \
    --direct-link-ingress false \
    --transit-gateway-ingress false \
    --vpc-zone-ingress false \
    --output json | jq -r '.id')
  log_info "Routing table created: $ROUTING_TABLE_ID"
fi
save_state "ROUTING_TABLE_ID" "$ROUTING_TABLE_ID"

# Associate routing table with Subnet A
log_info "Associating routing table with Subnet A"
ibmcloud is subnet-update "$SUBNET_A_ID" --routing-table-id "$ROUTING_TABLE_ID" --output json >/dev/null
log_info "Subnet A now uses routing table $ROUTING_TABLE_ID"

# Create egress custom route: 0.0.0.0/0 → L2 VPN VSI private IP
EXISTING_ROUTE=$(ibmcloud is vpc-routing-table-routes "$VPC_ID" "$ROUTING_TABLE_ID" --output json 2>/dev/null | \
  jq -r ".[] | select(.name==\"l2ext-egress-via-l2vpn\") | .id" | head -1)

if [[ -n "$EXISTING_ROUTE" ]]; then
  log_info "Egress route 'l2ext-egress-via-l2vpn' already exists: $EXISTING_ROUTE"
  ROUTE_EGRESS_ID="$EXISTING_ROUTE"
else
  log_info "Creating egress route: 0.0.0.0/0 → ${L2VPN_PRIVATE_IP}"
  ROUTE_EGRESS_ID=$(ibmcloud is vpc-routing-table-route-create "$VPC_ID" "$ROUTING_TABLE_ID" \
    --zone "$ZONE" \
    --destination "0.0.0.0/0" \
    --next-hop "$L2VPN_PRIVATE_IP" \
    --name "l2ext-egress-via-l2vpn" \
    --action deliver \
    --output json | jq -r '.id')
  log_info "Egress route created: $ROUTE_EGRESS_ID"
fi
save_state "ROUTE_EGRESS_ID" "$ROUTE_EGRESS_ID"

# Show routes for confirmation
log_info "Routes on Subnet A routing table:"
ibmcloud is vpc-routing-table-routes "$VPC_ID" "$ROUTING_TABLE_ID" --output json | \
  jq -r '.[] | "  \(.name): \(.destination) → \(.next_hop.address)"'
