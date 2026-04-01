# Simulated L2 Extension over L3 — Test Guide
## VMware to IBM Cloud VPC using VXLAN Bridge with ARP Suppression

---

## Overview

This guide covers how to simulate an HCX-style L2 extension between VMware on-premises and IBM Cloud VPC without native L2 bridging. The approach uses:

- A **Linux VSI in VPC** acting as a VXLAN bridge endpoint (L2 VPN VSI)
- A **Linux VM on VMware** acting as the on-premises VXLAN bridge endpoint (L2 VPN Host)
- A **VXLAN tunnel** (VNI 100, UDP 4789) between the two endpoints
- **Dual-NIC L2 VPN Host** with management NIC (192.168.2.x, VXLAN underlay) and workload NIC (192.168.10.0/24, bridged with vxlan0)
- **Linux bridges** (br0) on both sides bridging vxlan0 with local NIC
- **ARP suppression** (neigh_suppress) to prevent broadcast flooding at scale
- **VPC custom routes** (egress CRs) to steer traffic through the L2 VPN VSI

ARP suppression (neigh_suppress) prevents broadcast flooding at scale. Initial unknown traffic floods once for MAC learning, then subsequent ARP is answered locally from the bridge's neighbor cache.

---

## How It Works

The bridge on each side acts like a switch with two ports — the local NIC (eth) and the VXLAN tunnel (vxlan0). When a frame arrives on one port, the bridge learns the source MAC and forwards to the correct port based on the destination MAC.

### Normal Traffic

1. **VPC VSI sends a packet** to a VMware VM (both on 192.168.10.0/24)
2. The VPC **egress custom route** steers the packet to the L2 VPN VSI
3. The **bridge (br0)** looks up the destination MAC in its forwarding database (FDB)
4. MAC is on vxlan0 → bridge **VXLAN-encapsulates** (outer src: 10.20.0.x → dst: 192.168.2.12) and sends over TGW to VMware
5. The VMware-side bridge receives it, sees the MAC is on eth → **forwards locally** to the VM

### ARP Suppression (the scaling trick)

Without suppression, every ARP broadcast floods across the tunnel. With hundreds of VMs, that's a lot of noise. With `neigh_suppress on`, the bridge **caches ARP answers** it has seen. Next time someone ARPs for the same IP, the bridge answers locally — the request never crosses the tunnel.

### Migration

1. **Power off** VM-A on VMware
2. **Provision** a new VPC VSI with the same IP
3. New VSI sends a **gratuitous ARP** (GARP)
4. The bridge learns the MAC is now on eth (local), not vxlan0 (tunnel)
5. Traffic to that IP **stays local in VPC** — no tunnel needed anymore

No route changes, no BGP, no manual configuration. The bridge just follows the MAC.

### Transit Gateway Prefix Filters

Both the VPC (Subnet A: 192.168.10.0/24) and VMware (VLAN: 192.168.10.0/24) advertise the same prefix. Without filtering, the TGW would see a routing conflict. To resolve this:

| TGW Connection | Default Filter | Explicit Permits |
|---|---|---|
| `l2ext-vpc` (VPC) | **deny** | 10.20.0.0/24 only (transit subnet for VXLAN underlay) |
| VMware/classic + GRE edges | permit | all (includes 192.168.10.0/24) |

The VPC connection denies all prefixes by default, then permits only Subnet B (10.20.0.0/24). This means:
- The TGW sees 192.168.10.0/24 **only from VMware** — no conflict
- The TGW sees 10.20.0.0/24 from VPC — the VXLAN tunnel underlay routes correctly
- All L2 forwarding between the overlapping subnets is handled by the VXLAN bridge, not TGW routing

The VXLAN underlay uses 192.168.2.12 (management segment) as the VMware endpoint — this avoids the overlapping 192.168.10.0/24 prefix. The management segment (192.168.2.0/24) is advertised by NSX via the TGW and is reachable from VPC Subnet B.

---

## Architecture

```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    Workload Segment  192.168.10.0/24
  VSI 1   192.168.10.10                        VM-A  192.168.10.50
  VSI 2   192.168.10.20                        VM-B  192.168.10.60
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                             L2 VPN Host (Ubuntu, 2 NICs)
Subnet B  10.20.0.0/24 (transit)               ens192: 192.168.2.12 (mgmt)
  L2 VPN VSI                                   ens224: workload segment ─┐
  eth (10.20.0.x) ─┐                                                    br0
                   br0 (neigh_suppress)                            vxlan0 ─┘
  vxlan0 ──────────┘
       └────── VXLAN VNI 100 (UDP 4789) ──────┘
         10.20.0.x ↔ 192.168.2.12 over TGW

Management segment 192.168.2.0/24 — non-overlapping, routes via TGW
```


## VPC Prerequisites — IBM Cloud CLI

### Install and configure CLI

```bash
# Install IBM Cloud CLI
curl -fsSL https://clis.cloud.ibm.com/install/linux | sh

# Install VPC infrastructure plugin
ibmcloud plugin install vpc-infrastructure

# Login
ibmcloud login --sso
ibmcloud target -r eu-de -g <resource-group>
```

### Provision the L2 VPN VSI

```bash
# List available images (use Ubuntu 22.04)
ibmcloud is images --visibility public | grep ubuntu

# List profiles
ibmcloud is instance-profiles | grep cx2

# Create the L2 VPN VSI in Subnet B
ibmcloud is instance-create l2vpn-vsi \
  <vpc-id> \
  eu-de-1 \
  cx2-2x4 \
  <subnet-b-id> \
  --image <ubuntu-22-image-id> \
  --keys <ssh-key-id> \
  --name l2vpn-vsi

# Get the instance ID
ibmcloud is instances | grep l2vpn-vsi
```

### Enable IP spoofing on the L2 VPN VSI NI

**This is the most critical step. Without it VPC drops all forwarded packets.**

```bash
# Get NIC ID
ibmcloud is instance-network-interfaces <instance-id>

# Enable IP spoofing
ibmcloud is instance-network-interface-update <instance-id> <nic-id> \
  --allow-ip-spoofing true
```

### Assign a Floating IP (needed for VMware-side tunnel initiation)

```bash
# Reserve a floating IP
ibmcloud is floating-ip-reserve l2vpn-fip --zone eu-de-1

# Associate with the L2 VPN VSI NI
ibmcloud is instance-network-interface-floating-ip-add \
  <instance-id> <nic-id> <floating-ip-id>

# Confirm
ibmcloud is instance-network-interface-floating-ips <instance-id> <nic-id>
```

### Configure Security Groups

```bash
# Get security group ID attached to L2 VPN VSI
ibmcloud is instance-network-interface <instance-id> <nic-id>

# Allow VXLAN (UDP 4789) inbound from VMware L2 VPN Host
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol udp --port-min 4789 --port-max 4789 \
  --remote <vmware-l2vpn-host-ip>/32

# Allow ICMP inbound (for testing)
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol icmp \
  --remote 0.0.0.0/0

# Allow all TCP/UDP within VPC CIDR
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol tcp \
  --remote <vpc-cidr>

ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol udp \
  --remote <vpc-cidr>

# List rules to verify
ibmcloud is security-group-rules <sg-id>
```

### Create Egress Custom Routes on Subnet A

```bash
# Get the routing table ID for Subnet A
ibmcloud is vpc-routing-tables <vpc-id>

# Create egress custom route — default route via L2 VPN VSI
ibmcloud is vpc-routing-table-route-create <vpc-id> <routing-table-id> \
  eu-de-1 \
  0.0.0.0/0 \
  --next-hop <l2vpn-vsi-private-ip> \
  --name egress-via-l2vpn \
  --action deliver

# List routes to confirm
ibmcloud is vpc-routing-table-routes <vpc-id> <routing-table-id>
```

### Inject /32 Host Routes During Migration

```bash
# When a VM migrates from on-prem to VPC — add /32 pointing to new VSI
ibmcloud is vpc-routing-table-route-create <vpc-id> <routing-table-id> \
  eu-de-1 \
  192.168.10.50/32 \
  --next-hop <new-vpc-vsi-ip> \
  --name migrated-vm-a \
  --action deliver

# When on-prem route is no longer needed — delete tunnel route
ibmcloud is vpc-routing-table-route-delete <vpc-id> <routing-table-id> <route-id>

# List all routes
ibmcloud is vpc-routing-table-routes <vpc-id> <routing-table-id>
```

---

## Stage 1 — Tunnel Setup

### VPC Side (L2 VPN VSI)

```bash
# Install tools
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils

# Create VXLAN interface
ip link add vxlan0 type vxlan id 100 \
  remote <vmware-l2vpn-host-ip> \
  local <vpc-vsi-private-ip> \
  dstport 4789

# Create bridge and join interfaces
ip link add br0 type bridge
ip link set vxlan0 master br0
ip link set eth0 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 mtu 1450
ip link set vxlan0 up
ip link set br0 up
```

### VMware Side (L2 VPN Host)

```bash
# Create VXLAN interface
ip link add vxlan0 type vxlan id 100 \
  remote <vpc-vsi-private-ip> \
  local <vmware-l2vpn-host-ip> \
  dstport 4789

# Create bridge and join interfaces
ip link add br0 type bridge
ip link set vxlan0 master br0
ip link set eth0 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 mtu 1450
ip link set vxlan0 up
ip link set br0 up
```

### Test Tunnel

```bash
# From VMware side
ping -c 4 <vpc-vsi-bridge-ip>

# From VPC side
ping -c 4 <vmware-l2vpn-host-ip>

# Capture VXLAN traffic
tcpdump -i vxlan0 -n
```

---

## Stage 2 — Bridge FDB Verification

```bash
# Verify bridge is up and forwarding
bridge link show
ip link show br0
ip link show vxlan0

# Check FDB entries
bridge fdb show dev vxlan0

# Trigger MAC learning
ping -c 4 <remote-vm-ip>

# Verify FDB learned entries
bridge fdb show dev vxlan0 | grep -v permanent
```

---

## Stage 3 — Verify ARP Suppression

```bash
# On Test VSI — flush ARP cache and watch
ip neigh flush all
tcpdump -i vxlan0 arp &
ping -c 1 192.168.10.50

# Expected: ARP reply received but NO ARP packets on vxlan0 (bridge answers locally)
# Check bridge neighbor cache
bridge neigh show dev vxlan0
```

**Pass criteria:** ARP reply received by test VSI, but no ARP traffic crosses vxlan0 (bridge answers from neighbor cache).

---

## Stage 4 — End-to-End Ping

```bash
# VPC → on-prem
ping -c 10 192.168.10.50

# On-prem → VPC
ping -c 10 192.168.10.10

# Capture on L2 VPN VSI to confirm forwarding
tcpdump -i eth0 host 192.168.10.10 &
tcpdump -i vxlan0 host 192.168.10.50 &
ping -c 10 192.168.10.50
```

**Pass criteria:** Packets arrive on `eth0`, are forwarded out `vxlan0` — confirming the MAC decision engine is working.

---

## Stage 5 — VXLAN/Bridge Health Check

```bash
# Check VXLAN interface stats
ip -s link show vxlan0

# Check bridge FDB entries and health
bridge fdb show
bridge link show

# Verify neigh_suppress
bridge link show dev vxlan0 | grep neigh_suppress

# Check bridge port count
bridge link show | wc -l
```

---

## Stage 6 — Simulate VM Migration

This validates that when a VM moves from VMware to VPC, traffic follows it with no IP change.

```bash
# Step 1: Spin up new VSI in VPC with the migrated VM IP as secondary
# Or add 192.168.10.50 as a secondary IP on the NI

# Step 2: Power off VMware VM-A via vCenter API
# MAC ages out of VMware-side bridge FDB

# Step 3: Send gratuitous ARP to update bridge FDB
arping -c 3 -A -I eth0 192.168.10.50

# Step 4: Confirm traffic now reaches VPC VSI not VMware VM
ping -c 5 192.168.10.50
```

---

## VMware / NSX Commands

### vSphere PowerCLI — VM Network Verification

```powershell
# Connect to vCenter
Connect-VIServer -Server <vcenter-fqdn> -Credential (Get-Credential)

# List VMs and their network adapters
Get-VM | Get-NetworkAdapter | Select VM, NetworkName, MacAddress, ConnectionState

# Get VM IP addresses (from VMware Tools)
Get-VM | Select Name, @{N="IPs";E={$_.Guest.IPAddress}}

# Find VMs on a specific portgroup
Get-VM | Get-NetworkAdapter | Where-Object { $_.NetworkName -eq "VM-Network-192.168.10" }

# Check VM NIC MAC addresses for the ARP table
Get-VM -Name "vm-a" | Get-NetworkAdapter | Select MacAddress
```

### vSphere PowerCLI — Portgroup and vSwitch

```powershell
# List all portgroups
Get-VirtualPortGroup | Select Name, VLanId, VirtualSwitch

# Get vSwitch details
Get-VirtualSwitch | Select Name, Mtu, Nic

# Check portgroup VLAN — confirm VLAN matches expected stretch VLAN
Get-VirtualPortGroup -Name "192.168.10-PG" | Select Name, VLanId

# List VMkernel adapters (for routing verification)
Get-VMHostNetworkAdapter -VMKernel | Select Name, IP, SubnetMask, MTU
```

### vSphere PowerCLI — Guest ARP/Route Verification via VMware Tools

```powershell
# Run command inside guest (requires VMware Tools + credentials)
$cred = Get-Credential
Invoke-VMScript -VM "vm-a" -ScriptText "arp -n" -GuestCredential $cred
Invoke-VMScript -VM "vm-a" -ScriptText "ip route show" -GuestCredential $cred
Invoke-VMScript -VM "vm-a" -ScriptText "ping -c 4 192.168.10.10" -GuestCredential $cred
```

### NSX-T — Segment and Gateway Verification (API)

```powershell
# Set NSX Manager credentials
$nsxMgr = "https://<nsx-manager-ip>"
$headers = @{
    "Authorization" = "Basic " + [Convert]::ToBase64String(
        [Text.Encoding]::ASCII.GetBytes("<user>:<password>"))
    "Content-Type" = "application/json"
}

# List all segments
$segments = Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-switches" `
    -Headers $headers -Method GET
$segments.results | Select display_name, vni, transport_zone_id

# Get segment ports (find VM attachment points)
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-ports" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results |
    Select display_name, logical_switch_id, admin_state

# Get ARP table from NSX logical router
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-routers/<lr-id>/routing/arp-table" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results

# Get routing table from NSX T0/T1
Invoke-RestMethod -Uri "$nsxMgr/api/v1/logical-routers/<lr-id>/routing/forwarding-table" `
    -Headers $headers -Method GET | Select-Object -ExpandProperty results |
    Select network, next_hop, route_type
```

### NSX-T — ARP and MAC Table via CLI (on NSX Edge)

```bash
# SSH to NSX Edge node
# Get ARP table for a logical router
get logical-router <lr-uuid> arp

# Get MAC table
get logical-switch <ls-uuid> mac-table

# Get forwarding table
get logical-router <lr-uuid> forwarding-table

# Check BFD sessions (tunnel health)
get logical-router <lr-uuid> bfd-sessions
```

### ESXi Host — ARP and Route on VMkernel

```bash
# SSH to ESXi host
esxcli network ip neighbor list
esxcli network ip route ipv4 list
esxcli network vswitch standard list
esxcli network vswitch standard portgroup list

# Check MAC table on vSwitch
net-stats -l | grep <portgroup-name>

# Verify MTU
esxcli network ip interface list | grep -E "Name|MTU"
```

---

## Instrumentation Summary

| What to Check | Tool | Where to Run |
|---|---|---|
| Tunnel health | `ping <remote-bridge-ip>` | Both gateways |
| ARP suppression | `bridge neigh show dev vxlan0` | Both gateways |
| Tunnel forwarding | `tcpdump -i vxlan0` | Both gateways |
| End-to-end latency | `ping -i 0.2 -c 100` | Test VSI / Test VM |
| MAC seen by hosts | `arp -n` | Test VSI / Test VM |
| Bridge health | `bridge link show dev vxlan0` | Both gateways |
| FDB entries | `bridge fdb show dev vxlan0` | Both gateways |
| VPC custom routes | `ibmcloud is vpc-routing-table-routes` | CLI |
| IP spoofing enabled | `ibmcloud is instance-network-interface` | CLI |
| SG rules | `ibmcloud is security-group-rules <sg-id>` | CLI |
| VM MACs | `Get-VM \| Get-NetworkAdapter` | PowerCLI |
| NSX ARP table | `get logical-router <lr> arp` | NSX Edge CLI |
| NSX forwarding | NSX API `/routing/forwarding-table` | REST API |

---

## Common Failure Points

| Symptom | Likely Cause | Fix |
|---|---|---|
| Ping fails, no ARP reply | Bridge not forwarding or interface not attached to br0 | `ip link set eth0 master br0 && ip link set br0 up` |
| ARP reply has wrong MAC | Traffic bypassing L2 VPN VSI | Check egress CR is attached to correct routing table |
| Tunnel ping fails | SG blocking UDP 4789 | Add SG rule for UDP 4789 from remote IP |
| Forwarded packets dropped by VPC | IP spoofing disabled on L2 VPN VSI NI | `ibmcloud is instance-network-interface-update ... --allow-ip-spoofing true` |
| Bridge not forwarding | neigh_suppress not enabled or port not attached | `bridge link set dev vxlan0 neigh_suppress on` |
| Migration: traffic still going on-prem | Stale bridge FDB entry, no GARP sent | Send GARP with `arping -A`, wait for FDB age-out |
| MTU issues | VXLAN overhead not accounted for | Set MTU 1450 on vxlan0 (1500 - 50 byte VXLAN header) |

---

## MTU Reference

| Encapsulation | Overhead | Recommended Inner MTU |
|---|---|---|
| VXLAN | 50 bytes | 1450 |

```bash
# Set tunnel MTU
ip link set vxlan0 mtu 1450

# Test MTU path
ping -M do -s 1452 -c 4 192.168.10.50
# 1452 + 8 (ICMP) + 20 (IP) = 1480 — adjust down if fragmentation occurs
```

---

## References

- IBM Cloud VPC Custom Routes: https://cloud.ibm.com/docs/vpc?topic=vpc-create-vpc-route
- IBM Cloud VPC IP Spoofing: https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about
- NSX-T API Reference: https://developer.vmware.com/apis/nsx-t
- VMware PowerCLI Reference: https://developer.vmware.com/docs/powercli