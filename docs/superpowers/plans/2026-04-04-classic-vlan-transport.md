# Classic VLAN Transport Migration — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Move L2 VPN Host transport NIC (ens192) from NSX overlay segment to classic VLAN, bypassing T1 SR delivery issue and T0 SNAT problem.

**Architecture:** Replace NSX overlay transport path (ens192 → T1 → T0 → SNAT → BCR → TGW) with direct classic path (ens192 on vDS VLAN 832 → BCR → TGW). Workload NIC (ens224) stays on NSX overlay unchanged.

**New subnet:** `10.134.159.120/29` on VLAN 832, gateway `10.134.159.121`, host IP `10.134.159.122`

---

### Task 1: Create vDS port group for VLAN 832

**Files:** None (infrastructure only)

- [ ] **Step 1: Identify the vDS name**

```bash
source .env
export GOVC_URL="https://${vCenter_IP_address}" GOVC_USERNAME="${vCenter_username}" GOVC_PASSWORD="${vCenter_password}" GOVC_INSECURE=1
# The dpg-vsan port group is already on VLAN 832 — find its parent switch
govc object.collect -json "/IBMCloud/network/vcsvsan-vcsvsan-dpg-vsan" config.distributedVirtualSwitch 2>/dev/null | jq -r '.[0].val'
```

- [ ] **Step 2: Create the port group**

```bash
# Use the vDS name from step 1 (likely "vcsvsan-vcsvsan")
govc dvs.portgroup.add -dvs vcsvsan-vcsvsan -vlan 832 -type earlyBinding "l2ext-classic-transport"
```

- [ ] **Step 3: Verify it appears**

```bash
govc ls network/ | grep l2ext-classic-transport
```

Expected: `/IBMCloud/network/l2ext-classic-transport`

---

### Task 2: Update config — `scripts/build/00-vpc.conf`

**Files:**
- Modify: `scripts/build/00-vpc.conf`

- [ ] **Step 1: Update VMWARE_L2VPN_HOST_IP and add classic transport params**

Replace lines 52-55:
```bash
# Before:
VMWARE_L2VPN_HOST_IP="192.168.2.12"
VMWARE_L2VPN_HOST_NAME="l2vpn-host"
VMWARE_L2VPN_TRANSPORT_SEGMENT="l2ext-transport"

# After:
VMWARE_L2VPN_HOST_IP="10.134.159.122"
VMWARE_L2VPN_HOST_NAME="l2vpn-host"
CLASSIC_TRANSPORT_PORTGROUP="l2ext-classic-transport"
CLASSIC_TRANSPORT_SUBNET="10.134.159.120/29"
CLASSIC_TRANSPORT_GATEWAY="10.134.159.121"
```

- [ ] **Step 2: Remove NSX transport segment vars**

Remove or comment out lines 75-76:
```bash
# Before:
NSX_SEGMENT_TRANSPORT="l2ext-transport"
NSX_SEGMENT_TRANSPORT_GW="192.168.2.1/24"

# After: (delete both lines)
```

- [ ] **Step 3: Commit**

```bash
git add scripts/build/00-vpc.conf
git commit -m "config: update transport NIC to classic VLAN 832 (10.134.159.122)"
```

---

### Task 3: Modify VMware setup — `scripts/build/01-setup-vmware.sh`

**Files:**
- Modify: `scripts/build/01-setup-vmware.sh`

- [ ] **Step 1: Remove transport from SNAT loop (line 172)**

```bash
# Before:
  for seg_name in "transport" "workload"; do

# After:
  for seg_name in "workload"; do
```

This removes creation of 3 transport SNAT rules. Workload SNAT rules remain.

- [ ] **Step 2: Remove transport segment creation (line 289)**

Delete:
```bash
create_segment "$NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_TRANSPORT_GW"
```

Keep line 292 (`create_segment "$NSX_SEGMENT_WORKLOAD" ...`) unchanged.

- [ ] **Step 3: Remove save_state for transport segment (line 311)**

Delete:
```bash
save_state "NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_TRANSPORT"
```

- [ ] **Step 4: Remove transport segment from vCenter network wait (lines 315-329)**

Change the wait loop to only wait for the workload segment:
```bash
# Before:
for seg in "$NSX_SEGMENT_TRANSPORT" "$NSX_SEGMENT_WORKLOAD"; do

# After:
for seg in "$NSX_SEGMENT_WORKLOAD"; do
```

- [ ] **Step 5: Update deploy_l2vpn_host() — NIC 1 port group (line 456)**

```bash
# Before:
    -net "$NSX_SEGMENT_TRANSPORT" \

# After:
    -net "$CLASSIC_TRANSPORT_PORTGROUP" \
```

- [ ] **Step 6: Update deploy_l2vpn_host() — cloud-init netplan (lines 491-500)**

```yaml
# Before:
          ens192:
            addresses:
              - ${mgmt_ip}/24
            routes:
              - to: default
                via: 192.168.2.1
              - to: ${SUBNET_B_CIDR}
                via: 192.168.2.1
            nameservers:
              addresses: [161.26.0.10, 161.26.0.11]

# After:
          ens192:
            addresses:
              - ${mgmt_ip}/29
            routes:
              - to: default
                via: ${CLASSIC_TRANSPORT_GATEWAY}
            nameservers:
              addresses: [161.26.0.10, 161.26.0.11]
```

Key changes: `/24` → `/29`, gateway from `192.168.2.1` to `${CLASSIC_TRANSPORT_GATEWAY}`, remove explicit `${SUBNET_B_CIDR}` route (default route via BCR handles it through TGW).

- [ ] **Step 7: Update deploy_l2vpn_host() — log message (line 530)**

```bash
# Before:
  log_pass "L2 VPN Host '$vm_name' cloned (transport: $NSX_SEGMENT_TRANSPORT, workload: $NSX_SEGMENT_WORKLOAD)"

# After:
  log_pass "L2 VPN Host '$vm_name' cloned (transport: classic VLAN $CLASSIC_TRANSPORT_PORTGROUP, workload: $NSX_SEGMENT_WORKLOAD)"
```

- [ ] **Step 8: Commit**

```bash
git add scripts/build/01-setup-vmware.sh
git commit -m "feat: migrate L2 VPN Host transport NIC from NSX overlay to classic VLAN"
```

---

### Task 4: Update security groups — `scripts/build/05-security-groups.sh`

**Files:**
- Modify: `scripts/build/05-security-groups.sh`

- [ ] **Step 1: Remove the 192.168.2.0/24 inbound rule (line 41)**

Delete:
```bash
# Allow all from VMware management subnet (WG outer transport, diagnostics)
ic_ensure_sg_rule "$SG_ID" inbound icmp_tcp_udp "192.168.2.0/24"
```

The `10.0.0.0/8` rule on line 38 already covers all classic IPs including the new `10.134.159.122`.

Line 23 (`${VMWARE_L2VPN_HOST_IP}/32`) needs no change — it auto-uses the new IP from config.

- [ ] **Step 2: Commit**

```bash
git add scripts/build/05-security-groups.sh
git commit -m "fix: remove NSX transport segment SG rule, classic IPs covered by 10.0.0.0/8"
```

---

### Task 5: Update teardown — `scripts/build/99-teardown.sh`

**Files:**
- Modify: `scripts/build/99-teardown.sh`

- [ ] **Step 1: Remove NSX transport segment deletion block (lines 110-114)**

Delete:
```bash
if [[ -n "${NSX_SEGMENT_TRANSPORT:-}" ]]; then
  nsx_delete_segment_ports "$NSX_SEGMENT_TRANSPORT"
  nsx_delete "/policy/api/v1/infra/segments/${NSX_SEGMENT_TRANSPORT}" "transport segment ${NSX_SEGMENT_TRANSPORT}"
  sleep 5
fi
```

- [ ] **Step 2: Remove transport SNAT rules from teardown loop (line 120)**

```bash
# Before:
for rule_id in l2ext-transport-private-10-snat l2ext-transport-private-snat l2ext-transport-public-snat l2ext-workload-private-10-snat l2ext-workload-private-snat l2ext-workload-public-snat; do

# After:
for rule_id in l2ext-workload-private-10-snat l2ext-workload-private-snat l2ext-workload-public-snat; do
```

- [ ] **Step 3: Add vDS port group cleanup (after NSX cleanup section)**

Add after the MAC discovery profile deletion:
```bash
# Delete classic transport port group
if command -v govc &>/dev/null; then
  log_info "Deleting classic transport port group"
  govc dvs.portgroup.remove "l2ext-classic-transport" 2>/dev/null || true
fi
```

- [ ] **Step 4: Commit**

```bash
git add scripts/build/99-teardown.sh
git commit -m "fix: update teardown for classic VLAN transport (remove NSX transport refs)"
```

---

### Task 6: Clean up existing NSX transport objects

**Files:** None (runtime cleanup)

This task removes the existing NSX transport segment and SNAT rules from the live environment, since they'll no longer be recreated by the scripts.

- [ ] **Step 1: Delete transport SNAT rules**

```bash
source .env
NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
for rule_id in l2ext-transport-private-10-snat l2ext-transport-private-snat l2ext-transport-public-snat; do
  curl -sk -X DELETE "https://${NSX_Manager_IP_address}/policy/api/v1/infra/tier-0s/T0-workload-vcsvsan/nat/USER/nat-rules/${rule_id}" \
    -H "Authorization: Basic $NSX_AUTH" -w "\n${rule_id}: HTTP %{http_code}\n"
done
```

- [ ] **Step 2: Delete transport segment ports, then segment**

```bash
# Delete ports first
curl -sk "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/l2ext-transport/ports" \
  -H "Authorization: Basic $NSX_AUTH" | jq -r '.results[].id' | while read port_id; do
  curl -sk -X DELETE "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/l2ext-transport/ports/${port_id}" \
    -H "Authorization: Basic $NSX_AUTH"
  echo "Deleted port: $port_id"
done

sleep 5

# Delete segment
curl -sk -X DELETE "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/l2ext-transport" \
  -H "Authorization: Basic $NSX_AUTH" -w "\nSegment delete: HTTP %{http_code}\n"
```

- [ ] **Step 3: Delete l2ext-t1 locale service (remove SR — no longer needed for transport)**

The T1 still hosts the workload segment, so we keep the T1 itself. But consider whether the locale service (SR) is still needed — it IS needed if workload VMs need to route through T0 (SNAT to internet). Keep the locale service.

No action needed — locale service stays.

---

### Task 7: Redeploy L2 VPN Host with classic transport NIC

**Files:** None (runtime operation using updated scripts)

- [ ] **Step 1: Power off and delete existing l2vpn-host**

```bash
source .env
export GOVC_URL="https://${vCenter_IP_address}" GOVC_USERNAME="${vCenter_username}" GOVC_PASSWORD="${vCenter_password}" GOVC_INSECURE=1
govc vm.power -off -force l2vpn-host 2>/dev/null || true
govc vm.destroy l2vpn-host 2>/dev/null || true
```

- [ ] **Step 2: Run script 01 to redeploy with classic transport NIC**

```bash
bash scripts/build/01-setup-vmware.sh
```

This will skip existing objects (T1, workload segment, template, workload VMs) and only recreate the l2vpn-host with the new classic VLAN port group.

- [ ] **Step 3: Verify l2vpn-host networking**

```bash
export GOVC_DATACENTER=$(govc ls / | head -1 | sed 's|/||')
govc guest.run -vm l2vpn-host -l "ubuntu:Passw0rd!" "ip addr show ens192; echo; ip route show"
```

Expected: ens192 has `10.134.159.122/29`, default route via `10.134.159.121`

- [ ] **Step 4: Test connectivity from VPC to new transport IP**

```bash
ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR \
  -i state/l2ext_key ubuntu@192.168.20.5 "sudo ping -c3 -W3 10.134.159.122"
```

Expected: 0% packet loss — traffic goes VPC → TGW → classic VLAN → host (no NSX T1 in path)

---

### Task 8: Run tunnel configuration scripts

**Files:** None (runtime)

- [ ] **Step 1: Configure L2 VPN VSI (WireGuard + bridge)**

```bash
bash scripts/build/10-configure-l2vpn-vsi.sh
```

This uses `${VMWARE_L2VPN_HOST_IP}` (now `10.134.159.122`) as the WireGuard peer endpoint.

- [ ] **Step 2: Configure VMware tunnel**

```bash
bash scripts/build/11-configure-vmware-tunnel.sh
```

SSH now goes: Mac → VPN → VPC VSI → TGW → classic VLAN → host (no T1 SR involved).

- [ ] **Step 3: Verify WireGuard tunnel**

```bash
ssh -i state/l2ext_key ubuntu@192.168.20.5 "sudo wg show wg0; sudo ping -c3 172.16.255.2"
```

Expected: peer connected, 0% loss on WireGuard tunnel IPs

---

### Task 9: Update documentation

**Files:**
- Modify: `CLAUDE.md`
- Modify: `FUTURE.md`

- [ ] **Step 1: Update CLAUDE.md architecture diagram**

Replace transport segment references:
- `ens192 (192.168.2.12)` → `ens192 (10.134.159.122, classic VLAN)`
- Remove or update T1 description to mention only workload segment
- Remove T0 SNAT issue paragraph (no longer applies to transport path)
- Update Network Details section: remove `VMware transport segment: 192.168.2.0/24`, add `Classic transport: 10.134.159.120/29 on VLAN 832`

- [ ] **Step 2: Update FUTURE.md status**

Change status from `Proposed` to `Implemented` and add completion date.

- [ ] **Step 3: Commit**

```bash
git add CLAUDE.md FUTURE.md
git commit -m "docs: update for classic VLAN transport migration"
```

---

### Task 10: Full verification

- [ ] **Step 1: Run test suite**

```bash
bash scripts/test/run-all.sh
```

- [ ] **Step 2: Verify NSX cleanup**

```bash
source .env
NSX_AUTH=$(echo -n "${NSX_Manager_username}:${NSX_Manager_password}" | base64)
# Transport segment should be gone
curl -sk "https://${NSX_Manager_IP_address}/policy/api/v1/infra/segments/l2ext-transport" \
  -H "Authorization: Basic $NSX_AUTH" | jq '.httpStatus'
# Should return 404

# Only workload SNAT rules remain
curl -sk "https://${NSX_Manager_IP_address}/policy/api/v1/infra/tier-0s/T0-workload-vcsvsan/nat/USER/nat-rules" \
  -H "Authorization: Basic $NSX_AUTH" | jq -r '.results[] | select(.id | test("l2ext")) | .id'
# Should show only 3 workload rules
```

- [ ] **Step 3: Verify end-to-end L2 bridge**

```bash
# From VPC VSI, ping VMware VMs through the bridge
ssh -i state/l2ext_key ubuntu@192.168.20.5 "sudo ping -c3 192.168.10.253; sudo ping -c3 192.168.10.50"
```
