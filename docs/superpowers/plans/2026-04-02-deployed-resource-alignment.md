# Deployed Resource Alignment Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Align all deployed IBM Cloud and VMware resources with the design document and scripts, fix the WireGuard tunnel, remove test artifacts, add persistence, and clean up state.

**Architecture:** Seven sequential tasks that bring deployed resources into alignment with design.md and the provisioning scripts. Tasks 1-3 fix the L2VPN VSI (remove ens9, fix ens3/br0 duplicate, diagnose WireGuard). Task 4 cleans security group rules. Task 5 removes the orphaned routing table. Task 6 adds systemd persistence for the tunnel stack. Task 7 deduplicates state/resources.env.

**Tech Stack:** IBM Cloud CLI, VPC REST API, SSH, bash, systemd

**Key references:**
- Design: `design.md`
- Config: `config/vpc.conf`
- State: `state/resources.env`
- L2VPN VSI: `02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c` at 10.20.0.4
- Security group: `r010-1e5688b3-2c77-4be6-9cc6-19f6a5bf360d`
- SSH key: `state/l2ext_key`
- SSH base: `ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR -i state/l2ext_key ubuntu@10.20.0.4`

---

### Task 1: Detach ens9 (secondary NIC) from L2VPN VSI

The secondary NIC (`ens9`, VNI `02b7-8452fbdf-ffd0-4a73-83e9-5d9d47080d9e`) was added during "Secondary IP Approach" testing documented in design.md as not working. It has reserved IPs for .50 and .60 and creates a competing `192.168.10.0/24` route that interferes with the bridge.

**Files:**
- No file changes — API operations only

**Pre-state:**
- ens9 present with 192.168.10.7/24 on subnet-a-workload
- VNI has reserved IPs: .7 (primary), .50 (vmware-50), .60 (vmware-60)
- Competing route: `192.168.10.0/24 dev ens9` alongside `192.168.10.0/24 dev br0`

**Post-state:**
- ens9 gone
- Only `192.168.10.0/24 dev br0` route remains
- ARP table no longer has stale ens9 entries

- [ ] **Step 1: Release secondary reserved IPs (.50, .60) from ens9 VNI**

Reserved IPs must be released before the VNI can be detached.

```bash
source .env
TOKEN=$(ibmcloud iam oauth-tokens --output json 2>/dev/null | jq -r '.iam_token')

# Release .50
curl -s -X DELETE "https://eu-de.iaas.cloud.ibm.com/v1/virtual_network_interfaces/02b7-8452fbdf-ffd0-4a73-83e9-5d9d47080d9e/ips/02b7-ee51c343-c00b-485f-a79e-10eb4d2dfb55?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN"

# Release .60
curl -s -X DELETE "https://eu-de.iaas.cloud.ibm.com/v1/virtual_network_interfaces/02b7-8452fbdf-ffd0-4a73-83e9-5d9d47080d9e/ips/02b7-10ca106e-8968-45fc-baa0-01ba5d83d6ea?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN"
```

Verify: query the VNI IPs endpoint — should only show .7 (primary).

```bash
curl -s "https://eu-de.iaas.cloud.ibm.com/v1/virtual_network_interfaces/02b7-8452fbdf-ffd0-4a73-83e9-5d9d47080d9e/ips?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN" | jq '.ips[] | .address'
```

Expected: only `"192.168.10.7"`.

- [ ] **Step 2: Detach the secondary network attachment from the VSI**

```bash
curl -s -X DELETE "https://eu-de.iaas.cloud.ibm.com/v1/instances/02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c/network_attachments/02b7-e85e57f6-6c72-45db-93bb-0f52a2e6c403?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN"
```

Wait 10 seconds for detachment to complete.

- [ ] **Step 3: Delete the orphaned VNI**

After detachment, the VNI still exists but is unattached. Delete it.

```bash
curl -s -X DELETE "https://eu-de.iaas.cloud.ibm.com/v1/virtual_network_interfaces/02b7-8452fbdf-ffd0-4a73-83e9-5d9d47080d9e?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN"
```

- [ ] **Step 4: Verify ens9 is gone from the VSI**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 \
  "ip -br addr show && echo '---' && ip route show | grep 192.168.10"
```

Expected:
- No `ens9` in interface list
- Only one `192.168.10.0/24` route via `br0`
- /32 routes for .4, .5, .8 still present via 10.20.0.1

- [ ] **Step 5: Verify no network attachments remain except primary**

```bash
curl -s "https://eu-de.iaas.cloud.ibm.com/v1/instances/02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c/network_attachments?version=2026-03-31&generation=2" \
  -H "Authorization: $TOKEN" | jq '.network_attachments[] | {name, id, type}'
```

Expected: only the primary attachment `02b7-48079cbc-b6b6-4b9f-bd58-82248692bec3`.

---

### Task 2: Fix ens3 duplicate IP (ens3 and br0 both have 10.20.0.4/24)

Cloud-init restores ens3's IP on reboot. The bridge setup script flushes ens3 but the flush didn't persist (or didn't fully take effect). Currently both ens3 and br0 have 10.20.0.4/24, creating duplicate `10.20.0.0/24` routes.

**Files:**
- No local file changes — SSH commands on the VSI

- [ ] **Step 1: Flush ens3 IP**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 \
  "sudo ip addr flush dev ens3"
```

- [ ] **Step 2: Verify single route**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 \
  "ip -br addr show && echo '---' && ip route show | grep 10.20"
```

Expected:
- `ens3` shows UP with no IP
- `br0` shows 10.20.0.4/24 and 192.168.10.254/24
- Single `10.20.0.0/24 dev br0` route
- `default via 10.20.0.1 dev br0` still present

Note: this will be un-done on reboot until Task 6 (persistence) is completed.

---

### Task 3: Diagnose and fix WireGuard tunnel

The WireGuard tunnel shows 0 B received and 100% packet loss to 172.16.255.2. The VMware management host (192.168.2.12) is also unreachable from the L2VPN VSI. This is the root cause of the entire L2 extension being non-functional.

**Files:**
- No local file changes — diagnostic SSH commands

**Diagnostic approach:** Work from the underlay up. If 192.168.2.12 is unreachable, the WireGuard tunnel can't work. If WireGuard is down, VXLAN can't work.

- [ ] **Step 1: Check underlay connectivity (VPC → VMware management)**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'EOF'
echo "=== Ping VMware mgmt 192.168.2.12 ==="
ping -c 3 -W 3 192.168.2.12 2>&1
echo ""
echo "=== Traceroute ==="
traceroute -n -m 10 -w 3 192.168.2.12 2>&1 || tracepath -n 192.168.2.12 2>&1
echo ""
echo "=== ARP for gateway ==="
ip neigh show dev br0
EOF
```

If 192.168.2.12 is unreachable:
- The VMware L2VPN host may be powered off or its management NIC (ens192 or ens224 depending on actual mapping) may be down
- The TGW may not be routing 192.168.2.0/24 correctly
- The NSX T1 gateway `l2ext-t1` or the management segment may have an issue

- [ ] **Step 2: Check TGW advertised routes**

```bash
ibmcloud tg connection 653b327b-6e5b-4acf-b38c-4a92517bb5f5 ebee5c64-22fb-486f-b331-8c4b63f7a9fd --output json 2>/dev/null | jq '{name, status, prefix_filters_default}'

# Check if 192.168.2.0/24 is being advertised by the classic/GRE connections
# (The VMware management segment routes via the classic connection or GRE tunnels)
ibmcloud tg connections 653b327b-6e5b-4acf-b38c-4a92517bb5f5 --output json 2>/dev/null | jq '.[] | {name, network_type, status}'
```

- [ ] **Step 3: If VMware host is reachable — check its WireGuard state**

Only proceed if Step 1 shows 192.168.2.12 is reachable. SSH via jump host:

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key -J ubuntu@10.20.0.4 ubuntu@192.168.2.12 << 'EOF'
echo "=== WG STATUS ==="
sudo wg show 2>/dev/null || echo "WireGuard not running"
echo ""
echo "=== INTERFACES ==="
ip -br addr show
echo ""
echo "=== BRIDGE ==="
bridge link show 2>/dev/null || echo "no bridge"
echo ""
echo "=== ROUTES ==="
ip route show
EOF
```

If WireGuard is not running on VMware side, re-run script 07:

```bash
bash scripts/07-configure-vmware-tunnel.sh
```

- [ ] **Step 4: If VMware host is NOT reachable — check VMware side**

If 192.168.2.12 is unreachable, the issue is below the tunnel layer. Possible causes:

1. VMware L2VPN host powered off → check via vCenter/govc: `govc vm.info l2vpn-host`
2. Management NIC not configured → cloud-init may not have applied, or the VM was rebuilt
3. NSX segment `l2ext-mgmt` or T1 `l2ext-t1` has an issue
4. TGW not routing 192.168.2.0/24 → check if the prefix is advertised from classic/GRE side

This step requires vCenter/NSX access or manual investigation. Document findings and proceed to Task 4 while waiting for VMware-side resolution.

- [ ] **Step 5: Once tunnel is up — verify end-to-end**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'EOF'
echo "=== WG PING ==="
ping -c 3 -W 3 172.16.255.2 2>&1
echo ""
echo "=== WG STATS ==="
sudo wg show
echo ""
echo "=== BRIDGE PING (VMware L2VPN Host br0) ==="
ping -c 3 -W 3 192.168.10.5 2>&1
echo ""
echo "=== VM-A PING ==="
ping -c 3 -W 3 192.168.10.50 2>&1
EOF
```

Expected: all pings succeed, `wg show` shows non-zero received bytes.

---

### Task 4: Clean up security group rules

The deployed SG has rules that don't match either the design or script 03. We need to remove manually-added rules that are either redundant or overly broad, and fix the VMware host rule (currently points to 192.168.10.5/32 instead of 192.168.2.12/32).

**Files:**
- Modify: `scripts/03-security-groups.sh` — update to match the consolidated rule set

**Target rule set** (what should exist after cleanup):

| Direction | Protocol | Remote | Reason |
|-----------|----------|--------|--------|
| outbound | all | 0.0.0.0/0 | Default outbound (keep) |
| inbound | icmp_tcp_udp | 192.168.2.12/32 | VMware L2VPN host — WG + all protocols (fix from .10.5) |
| inbound | icmp_tcp_udp | 192.168.10.0/24 | Bridged traffic from on-prem |
| inbound | icmp | 0.0.0.0/0 | Testing |
| inbound | tcp | 192.168.10.0/24 | Workload subnet TCP |
| inbound | tcp | 10.20.0.0/24 | Transit subnet TCP |
| inbound | udp | 192.168.10.0/24 | Workload subnet UDP |
| inbound | udp | 10.20.0.0/24 | Transit subnet UDP |
| inbound | icmp_tcp_udp | 10.0.0.0/8 | TGW-routed traffic (covers all private) |
| inbound | icmp_tcp_udp | 192.168.2.0/24 | VMware management subnet (keep — useful) |
| inbound | tcp 22 | 0.0.0.0/0 | SSH from VPN (keep — needed for management) |

**Rules to DELETE:**

| ID | Rule | Reason |
|----|------|--------|
| r010-c6997377-5a69-4cfd-a949-06579f8cde2c | inbound all from SG self-ref | Redundant — 10.0.0.0/8 already covers VPC-to-VPC |
| r010-7876afb1-40eb-4eb8-b21a-b8d5aae8d40c | inbound all from 192.168.10.5/32 | Wrong IP — was supposed to be VMware host 192.168.2.12 |
| r010-0d51d015-7359-430b-afcf-b8b6c46eeb88 | inbound all from 192.168.0.0/24 | Unknown subnet — not in design or scripts |
| r010-b96f4961-9c16-4553-bc92-e04bcc8cad3f | inbound all UDP from 0.0.0.0/0 | Too broad — UDP from specific sources already covered |

**Rule to ADD:**

| Direction | Protocol | Remote | Reason |
|-----------|----------|--------|--------|
| inbound | icmp_tcp_udp | 192.168.2.12/32 | Correct VMware L2VPN host IP |

- [ ] **Step 1: Delete the four stale/incorrect rules**

```bash
SG_ID="r010-1e5688b3-2c77-4be6-9cc6-19f6a5bf360d"

ibmcloud is security-group-rule-delete "$SG_ID" r010-c6997377-5a69-4cfd-a949-06579f8cde2c --force
ibmcloud is security-group-rule-delete "$SG_ID" r010-7876afb1-40eb-4eb8-b21a-b8d5aae8d40c --force
ibmcloud is security-group-rule-delete "$SG_ID" r010-0d51d015-7359-430b-afcf-b8b6c46eeb88 --force
ibmcloud is security-group-rule-delete "$SG_ID" r010-b96f4961-9c16-4553-bc92-e04bcc8cad3f --force
```

- [ ] **Step 2: Add correct VMware host rule**

```bash
ibmcloud is security-group-rule-add "$SG_ID" inbound icmp_tcp_udp --remote "192.168.2.12/32" --output json
```

- [ ] **Step 3: Verify final rule set**

```bash
ibmcloud is security-group-rules "$SG_ID" --output json | \
  jq '.[] | {direction, protocol, remote: (.remote.cidr_block // .remote.address // .remote.name // "any"), port_min, port_max}'
```

Expected: 11 rules matching the target table above.

- [ ] **Step 4: Update script 03 to match deployed rules**

Add the `192.168.2.0/24` and SSH rules to `scripts/03-security-groups.sh` so re-running the script produces the same result as deployed. Also fix the VMware host rule — currently the script uses `VMWARE_L2VPN_HOST_IP` which is `192.168.2.12` (correct), but it also adds a duplicate VXLAN-specific UDP rule that is redundant with the `icmp_tcp_udp` rule. Remove the duplicate.

In `scripts/03-security-groups.sh`, replace lines 21-41 with:

```bash
# Allow all protocols from VMware L2 VPN Host management IP (WireGuard + tunneled traffic)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "${VMWARE_L2VPN_HOST_IP}/32"

# Allow all from 192.168.10.0/24 (bridged traffic arriving from on-prem via tunnel)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "192.168.10.0/24"

# ICMP from anywhere (for testing)
ic_ensure_sg_rule "$SG_ID" inbound icmp "0.0.0.0/0"

# TCP/UDP within VPC CIDRs
ic_ensure_sg_rule "$SG_ID" inbound tcp "$SUBNET_A_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound tcp "$SUBNET_B_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound udp "$SUBNET_A_CIDR"
ic_ensure_sg_rule "$SG_ID" inbound udp "$SUBNET_B_CIDR"

# Allow all from 10.0.0.0/8 (covers TGW-routed VMware traffic)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "10.0.0.0/8"

# Allow all from VMware management subnet (WG outer transport, diagnostics)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "192.168.2.0/24"

# SSH from anywhere (management via VPN)
ic_ensure_sg_rule "$SG_ID" inbound tcp "0.0.0.0/0" 22
```

Note: `ic_ensure_sg_rule` doesn't support port ranges currently. For the SSH rule, either extend the helper or add the rule directly:

```bash
# If ic_ensure_sg_rule can't handle port-specific rules, add directly:
EXISTING_SSH=$(ibmcloud is security-group-rules "$SG_ID" --output json 2>/dev/null | \
  jq '[.[] | select(.direction=="inbound" and .protocol=="tcp" and .port_min==22 and .remote.cidr_block=="0.0.0.0/0")] | length')
if [[ "$EXISTING_SSH" -eq 0 ]]; then
  ibmcloud is security-group-rule-add "$SG_ID" inbound tcp --remote "0.0.0.0/0" --port-min 22 --port-max 22 --output json >/dev/null
fi
```

- [ ] **Step 5: Commit**

```bash
git add scripts/03-security-groups.sh
git commit -m "fix: align security group script with deployed rules

Remove duplicate VXLAN UDP rule (redundant with icmp_tcp_udp from VMware host).
Add VMware management subnet (192.168.2.0/24) and SSH from anywhere rules
to match what was manually added to the deployed SG."
```

---

### Task 5: Delete orphaned routing table `l2ext-transit-rt`

The routing table `l2ext-transit-rt` (r010-c0c2b5f1-ceb1-476e-93bf-d88de57b003c) exists with a `delegate` route for 192.168.10.0/24 but is **not attached to any subnet**. It was manually created during testing and has no effect.

**Files:**
- No file changes

- [ ] **Step 1: Delete the route inside the table first**

```bash
ibmcloud is vpc-routing-table-route-delete \
  r010-8b3bc33e-7419-4fef-9dda-f3c464b74a42 \
  r010-c0c2b5f1-ceb1-476e-93bf-d88de57b003c \
  r010-71b2a585-f650-44fe-9e68-1c70c927dc98 \
  --force
```

- [ ] **Step 2: Delete the routing table**

```bash
ibmcloud is vpc-routing-table-delete \
  r010-8b3bc33e-7419-4fef-9dda-f3c464b74a42 \
  r010-c0c2b5f1-ceb1-476e-93bf-d88de57b003c \
  --force
```

- [ ] **Step 3: Verify only expected routing tables remain**

```bash
ibmcloud is vpc-routing-tables r010-8b3bc33e-7419-4fef-9dda-f3c464b74a42 2>&1
```

Expected: two tables only:
- `l2ext-egress-rt` (attached to subnet-a-workload, has egress-via-l2vpn route)
- `carve-rearrange-coffee-crumb` (default, attached to subnet-b-transit)

---

### Task 6: Add persistence for WireGuard + VXLAN + bridge on L2VPN VSI

Currently the entire tunnel stack is configured by scripts 06/07 at runtime but nothing persists across reboot. Cloud-init restores ens3's IP, and the bridge/WireGuard/VXLAN are gone. We need a systemd unit that re-establishes the stack on boot.

**Files:**
- Create: `scripts/l2vpn-vsi-bridge.service` (systemd unit template)
- Modify: `scripts/06-configure-l2vpn-vsi.sh` — add step to install the systemd unit

- [ ] **Step 1: Create the systemd unit template**

Create `scripts/l2vpn-vsi-bridge.service`:

```ini
[Unit]
Description=L2 Extension VXLAN-over-WireGuard Bridge
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/setup-vxlan-bridge.sh
ExecStop=/bin/bash -c 'ip link del br0 2>/dev/null; ip link del vxlan0 2>/dev/null; ip link del wg0 2>/dev/null'

[Install]
WantedBy=multi-user.target
```

- [ ] **Step 2: Create the persistent setup script on the VSI**

This replaces the current `/usr/local/bin/setup-vxlan-bridge.sh` with a version that also sets up WireGuard and handles the ens3 flush properly. It reads config from `/etc/l2ext/l2ext.conf`.

SSH to the VSI and create the config and script:

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'REMOTE'
sudo bash -s << 'SCRIPT'
set -e

# Save current config for persistence
mkdir -p /etc/l2ext

# Capture current WireGuard config
WG_PRIVATE_KEY=$(cat /etc/wireguard/private.key)
WG_PEER_PUBKEY=$(wg show wg0 peers 2>/dev/null)
WG_PEER_ENDPOINT=$(wg show wg0 endpoints 2>/dev/null | awk '{print $2}')
WG_PEER_ALLOWED=$(wg show wg0 allowed-ips 2>/dev/null | awk '{print $2}')

cat > /etc/l2ext/l2ext.conf << CONF
IFACE=ens3
WG_PORT=51820
WG_LOCAL_IP=172.16.255.1/30
WG_REMOTE_IP_PLAIN=172.16.255.2
WG_LOCAL_IP_PLAIN=172.16.255.1
WG_PEER_PUBKEY=${WG_PEER_PUBKEY}
WG_PEER_ENDPOINT=${WG_PEER_ENDPOINT}
WG_PEER_ALLOWED=${WG_PEER_ALLOWED}
VXLAN_VNI=100
VXLAN_PORT=4789
VXLAN_MTU=1350
BRIDGE_IP=10.20.0.4/24
BRIDGE_OVERLAY_IP=192.168.10.254/24
GATEWAY=10.20.0.1
CONF

# Create the persistent setup script
cat > /usr/local/bin/setup-vxlan-bridge.sh << 'BRIDGE'
#!/bin/bash
set -e

source /etc/l2ext/l2ext.conf

VNI_MAC=$(cat /sys/class/net/$IFACE/address)

# Enable IP forwarding
sysctl -w net.ipv4.ip_forward=1

# Clean up any existing state
ip link del vxlan0 2>/dev/null || true
ip link set br0 down 2>/dev/null || true
ip link del br0 2>/dev/null || true
ip link del wg0 2>/dev/null || true

# Step 1: WireGuard
ip link add wg0 type wireguard
wg set wg0 listen-port $WG_PORT private-key /etc/wireguard/private.key
ip addr add $WG_LOCAL_IP dev wg0
ip link set wg0 up
wg set wg0 peer $WG_PEER_PUBKEY endpoint $WG_PEER_ENDPOINT \
  allowed-ips $WG_PEER_ALLOWED \
  persistent-keepalive 25

# Step 2: VXLAN over WireGuard
ip link add vxlan0 type vxlan id $VXLAN_VNI remote $WG_REMOTE_IP_PLAIN local $WG_LOCAL_IP_PLAIN dstport $VXLAN_PORT
ip link set vxlan0 mtu $VXLAN_MTU

# Step 3: Bridge
ip link add br0 type bridge
ip link set br0 address $VNI_MAC
ip link set vxlan0 master br0
ip link set $IFACE master br0
bridge link set dev vxlan0 neigh_suppress on

ip link set vxlan0 up
ip link set br0 up

# Move IP from ens3 to br0
ip addr flush dev $IFACE
ip addr add $BRIDGE_IP dev br0
ip route add default via $GATEWAY dev br0 2>/dev/null || true
ip addr add $BRIDGE_OVERLAY_IP dev br0 2>/dev/null || true

echo "L2 extension bridge setup complete at $(date)"
BRIDGE

chmod +x /usr/local/bin/setup-vxlan-bridge.sh
SCRIPT
REMOTE
```

- [ ] **Step 3: Install and enable the systemd unit**

```bash
# Copy the unit file to the VSI
scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -i state/l2ext_key \
  scripts/l2vpn-vsi-bridge.service ubuntu@10.20.0.4:/tmp/l2vpn-vsi-bridge.service

ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'EOF'
sudo mv /tmp/l2vpn-vsi-bridge.service /etc/systemd/system/l2vpn-vsi-bridge.service
sudo systemctl daemon-reload
sudo systemctl enable l2vpn-vsi-bridge.service
echo "Service enabled:"
sudo systemctl is-enabled l2vpn-vsi-bridge.service
EOF
```

Expected: `enabled`.

- [ ] **Step 4: Disable cloud-init network config (prevents ens3 IP restoration)**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'EOF'
sudo bash -c 'echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg'
echo "Cloud-init network config disabled"
EOF
```

- [ ] **Step 5: Add /32 return routes to the persistent script**

The /32 routes for Subnet A VSIs need to be in the persistent script too. Query current routes and append them to the setup script:

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@10.20.0.4 << 'EOF'
# Append /32 routes to the setup script (before the final echo line)
sudo sed -i '/^echo "L2 extension/i \
# /32 return routes for Subnet A VSIs\
ip route replace 192.168.10.4/32 via 10.20.0.1 dev br0 2>/dev/null || true\
ip route replace 192.168.10.5/32 via 10.20.0.1 dev br0 2>/dev/null || true\
ip route replace 192.168.10.8/32 via 10.20.0.1 dev br0 2>/dev/null || true' \
  /usr/local/bin/setup-vxlan-bridge.sh

echo "Updated script:"
cat /usr/local/bin/setup-vxlan-bridge.sh
EOF
```

- [ ] **Step 6: Commit the systemd unit template**

```bash
git add scripts/l2vpn-vsi-bridge.service
git commit -m "feat: add systemd unit for persistent VXLAN-over-WireGuard bridge

Bridge, WireGuard, and VXLAN config is lost on VSI reboot because the
setup is runtime-only. This systemd unit re-establishes the full stack
on boot using /etc/l2ext/l2ext.conf for parameters."
```

---

### Task 7: Clean state/resources.env

The state file has duplicate entries from re-runs. The `save_state` function in `lib/common.sh` uses `sed` to update existing keys but the sed pattern or earlier versions appended duplicates. Clean the file to have one line per key.

**Files:**
- Modify: `state/resources.env`

- [ ] **Step 1: Read current state file and write deduplicated version**

The current file:

```
SSH_KEY_ID=r010-3c6c1c3f-0877-4cb0-8a76-56f02d9f6c92
VPC_ID=r010-8b3bc33e-7419-4fef-9dda-f3c464b74a42
SUBNET_A_ID=02b7-da71141f-4179-4558-a8fb-51aa4362b50b
SUBNET_B_ID=02b7-15c60e9d-8b34-4302-be83-d314fa5b8386
L2VPN_VSI_ID=02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c
L2VPN_NIC_ID=02b7-48079cbc-b6b6-4b9f-bd58-82248692bec3
L2VPN_PRIVATE_IP=10.20.0.4
SUBNET_A_ID=02b7-da71141f-4179-4558-a8fb-51aa4362b50b     # duplicate
SUBNET_B_ID=02b7-15c60e9d-8b34-4302-be83-d314fa5b8386     # duplicate
L2VPN_VSI_ID=02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c   # duplicate
L2VPN_NIC_ID=02b7-48079cbc-b6b6-4b9f-bd58-82248692bec3   # duplicate
L2VPN_PRIVATE_IP=10.20.0.4                                 # duplicate
SG_ID=r010-1e5688b3-2c77-4be6-9cc6-19f6a5bf360d
ROUTING_TABLE_ID=r010-667e7141-d260-4f76-b0c4-7d8004be87fd
ROUTING_TABLE_ID=r010-667e7141-d260-4f76-b0c4-7d8004be87fd # duplicate
ROUTE_EGRESS_ID=r010-502b3a9d-b50b-4363-a137-ac32732a6b06
TEST_VSI_1_ID=02b7_5882b03b-6a69-4476-8e94-f9ed1b9440c1
TEST_VSI_1_ID=02b7_5882b03b-6a69-4476-8e94-f9ed1b9440c1   # duplicate
TEST_VSI_1_IP=192.168.10.4
TEST_VSI_2_ID=                                              # empty, then overwritten
TEST_VSI_2_ID=02b7_ce2f88a6-4be4-4a16-a903-ad6c93dc9d6b
TEST_VSI_2_IP=192.168.10.5
VPC_WG_PUBKEY=c5upoyGNAZeEeCmJ6UZAF3FMne5YpFDvL/9N21Iu/hg=
L2TEST_VSI_1_ID=02b7_d662b3ea-e6c8-4154-a482-419516a42037
L2TEST_VSI_1_IP=192.168.10.8
L2TEST_VSI_2_ID=02b7_4baf2b0c-3a16-45bb-b3a2-6aff39765a3d
L2TEST_VSI_2_IP=192.168.10.9
```

Write the deduplicated version (last value wins for each key, empty values removed):

```
SSH_KEY_ID=r010-3c6c1c3f-0877-4cb0-8a76-56f02d9f6c92
VPC_ID=r010-8b3bc33e-7419-4fef-9dda-f3c464b74a42
SUBNET_A_ID=02b7-da71141f-4179-4558-a8fb-51aa4362b50b
SUBNET_B_ID=02b7-15c60e9d-8b34-4302-be83-d314fa5b8386
L2VPN_VSI_ID=02b7_02baefc9-dbe2-4365-ba8f-9f1aa5e8dd2c
L2VPN_NIC_ID=02b7-48079cbc-b6b6-4b9f-bd58-82248692bec3
L2VPN_PRIVATE_IP=10.20.0.4
SG_ID=r010-1e5688b3-2c77-4be6-9cc6-19f6a5bf360d
ROUTING_TABLE_ID=r010-667e7141-d260-4f76-b0c4-7d8004be87fd
ROUTE_EGRESS_ID=r010-502b3a9d-b50b-4363-a137-ac32732a6b06
TEST_VSI_1_ID=02b7_5882b03b-6a69-4476-8e94-f9ed1b9440c1
TEST_VSI_1_IP=192.168.10.4
TEST_VSI_2_ID=02b7_ce2f88a6-4be4-4a16-a903-ad6c93dc9d6b
TEST_VSI_2_IP=192.168.10.5
VPC_WG_PUBKEY=c5upoyGNAZeEeCmJ6UZAF3FMne5YpFDvL/9N21Iu/hg=
L2TEST_VSI_1_ID=02b7_d662b3ea-e6c8-4154-a482-419516a42037
L2TEST_VSI_1_IP=192.168.10.8
L2TEST_VSI_2_ID=02b7_4baf2b0c-3a16-45bb-b3a2-6aff39765a3d
L2TEST_VSI_2_IP=192.168.10.9
```

- [ ] **Step 2: Commit**

```bash
git add state/resources.env
git commit -m "fix: deduplicate state/resources.env

Remove duplicate KEY=VALUE lines caused by save_state appending
instead of replacing on early script runs."
```
