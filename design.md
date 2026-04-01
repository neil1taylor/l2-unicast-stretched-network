# Simulated L2 Extension over L3 — Test Guide
## VMware to IBM Cloud VPC using /32 Host Routes and Proxy ARP

---

## Overview

This guide covers how to simulate an HCX-style L2 extension between VMware on-premises and IBM Cloud VPC without native L2 bridging. The approach uses:

- A **Linux VSI in VPC** acting as an ARP proxy and MAC-aware tunnel forwarder (L2 VPN VSI)
- A **Linux VM on VMware** acting as the on-premises counterpart (L2 VPN Host)
- A **GRE or VXLAN tunnel** between the two endpoints
- **VPC custom routes** (egress CRs) to steer traffic through the L2 VPN VSI
- **Proxy ARP** so VPC VSIs and VMware VMs believe they are on the same L2 segment

BUM (broadcast, unknown unicast, multicast) traffic does not flow across sites. All inter-site forwarding is unicast IP, making this an L3 simulation of L2 behaviour — the same model HCX Mobility Optimised Networking (MON) uses internally.

---

## Architecture

```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    VLAN  192.168.10.0/24
  VSI 1   192.168.10.10                        VM-A  192.168.10.50
  VSI 2   192.168.10.20                        VM-B  192.168.10.60
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                              L2 VPN Host (Linux VM)
Subnet B  10.20.0.0/24 (transit)               192.168.10.0/24 proxy
  L2 VPN VSI  ──────── GRE tunnel ──────────   bridges into VMware portgroup
  (proxy ARP + tunnel forwarder)               frr BGP peer
  frr BGP peer
```

### MAC/ARP Decision Table on L2 VPN VSI

| IP | MAC | Location | Action |
|---|---|---|---|
| 192.168.10.10 | aa:bb:cc:dd:ee:01 | VPC Subnet A | Forward direct |
| 192.168.10.20 | aa:bb:cc:dd:ee:02 | VPC Subnet A | Forward direct |
| 192.168.10.50 | ff:ee:dd:cc:bb:01 | On-premises | Encap → tunnel |
| 192.168.10.60 | ff:ee:dd:cc:bb:02 | On-premises | Encap → tunnel |

---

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

# Allow GRE (protocol 47) inbound from VMware public IP
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol 47 \
  --remote <vmware-public-ip>/32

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
apt-get update && apt-get install -y net-tools tcpdump arping frr

# Create GRE tunnel to VMware L2 VPN Host
ip tunnel add tun0 mode gre \
  remote <vmware-vm-public-ip> \
  local <vpc-vsi-private-ip> \
  ttl 255

ip link set tun0 up
ip addr add 169.254.100.1/30 dev tun0

# Persist across reboots (add to /etc/network/interfaces or netplan)
```

### VMware Side (L2 VPN Host)

```bash
# Create GRE tunnel to VPC L2 VPN VSI floating IP
ip tunnel add tun0 mode gre \
  remote <vpc-vsi-floating-ip> \
  local <vmware-vm-ip> \
  ttl 255

ip link set tun0 up
ip addr add 169.254.100.2/30 dev tun0
```

### Test Tunnel

```bash
# From VMware side
ping -c 4 169.254.100.1

# From VPC side
ping -c 4 169.254.100.2

# Capture tunnel traffic
tcpdump -i tun0 -n
```

---

## Stage 2 — Static Proxy ARP (No Control Plane)

### VPC Side (L2 VPN VSI)

```bash
# Enable proxy ARP on the VPC NI
echo 1 > /proc/sys/net/ipv4/conf/eth0/proxy_arp
echo 1 > /proc/sys/net/ipv4/conf/all/proxy_arp

# Enable IP forwarding
echo 1 > /proc/sys/net/ipv4/ip_forward

# Static ARP + route for each on-prem VM
ip neigh add 192.168.10.50 lladdr <vmware-vm-a-mac> dev tun0
ip route add 192.168.10.50/32 dev tun0

ip neigh add 192.168.10.60 lladdr <vmware-vm-b-mac> dev tun0
ip route add 192.168.10.60/32 dev tun0
```

### VMware Side (L2 VPN Host)

```bash
echo 1 > /proc/sys/net/ipv4/conf/eth0/proxy_arp
echo 1 > /proc/sys/net/ipv4/conf/all/proxy_arp
echo 1 > /proc/sys/net/ipv4/ip_forward

# Static ARP + route for each VPC VSI
ip neigh add 192.168.10.10 lladdr <vpc-vsi-1-mac> dev tun0
ip route add 192.168.10.10/32 dev tun0

ip neigh add 192.168.10.20 lladdr <vpc-vsi-2-mac> dev tun0
ip route add 192.168.10.20/32 dev tun0
```

### VPC Test VSI — Add IP

```bash
# On VSI 1 in Subnet A
ip addr add 192.168.10.10/24 dev eth0

# Verify default route points to L2 VPN VSI (from egress CR)
ip route show
```

### VMware Test VM — Add IP and Default Route

```bash
ip addr add 192.168.10.50/24 dev ens192
ip route add default via <l2vpn-host-ip>
```

---

## Stage 3 — Verify ARP Proxy

```bash
# On Test VSI — flush ARP cache and watch
ip neigh flush all
tcpdump -i eth0 arp &
ping -c 1 192.168.10.50

# Expected: ARP reply for 192.168.10.50 shows L2 VPN VSI MAC, not VMware VM MAC
arp -n | grep 192.168.10.50

# On L2 VPN VSI simultaneously
tcpdump -i eth0 arp
tcpdump -i tun0 icmp
```

**Pass criteria:** ARP reply for the on-prem IP contains the L2 VPN VSI's MAC address.

---

## Stage 4 — End-to-End Ping

```bash
# VPC → on-prem
ping -c 10 192.168.10.50

# On-prem → VPC
ping -c 10 192.168.10.10

# Capture on L2 VPN VSI to confirm forwarding
tcpdump -i eth0 host 192.168.10.10 &
tcpdump -i tun0 host 192.168.10.50 &
ping -c 10 192.168.10.50
```

**Pass criteria:** Packets arrive on `eth0`, are forwarded out `tun0` — confirming the MAC decision engine is working.

---

## Stage 5 — Dynamic Control Plane with frr BGP

Replace static ARP/route entries with a BGP control plane so that host routes are advertised and withdrawn automatically as VMs migrate.

### Install frr

```bash
apt-get install -y frr
# Enable BGP daemon
sed -i 's/bgpd=no/bgpd=yes/' /etc/frr/daemons
systemctl restart frr
```

### VPC Side frr config (`/etc/frr/frr.conf`)

```
router bgp 65001
 bgp router-id 169.254.100.1
 neighbor 169.254.100.2 remote-as 65002
 neighbor 169.254.100.2 description vmware-l2vpn-host
 !
 address-family ipv4 unicast
  network 192.168.10.10/32
  network 192.168.10.20/32
  neighbor 169.254.100.2 activate
  neighbor 169.254.100.2 soft-reconfiguration inbound
 exit-address-family
!
```

### VMware Side frr config (`/etc/frr/frr.conf`)

```
router bgp 65002
 bgp router-id 169.254.100.2
 neighbor 169.254.100.1 remote-as 65001
 neighbor 169.254.100.1 description vpc-l2vpn-vsi
 !
 address-family ipv4 unicast
  network 192.168.10.50/32
  network 192.168.10.60/32
  neighbor 169.254.100.1 activate
  neighbor 169.254.100.1 soft-reconfiguration inbound
 exit-address-family
!
```

### Verify BGP Session

```bash
vtysh -c "show bgp summary"
vtysh -c "show bgp ipv4 unicast"
vtysh -c "show ip route bgp"
```

---

## Stage 6 — Simulate VM Migration

This validates that when a VM moves from VMware to VPC, traffic follows it with no IP change.

```bash
# Step 1: Spin up new VSI in VPC with the migrated VM IP as secondary
ibmcloud is instance-network-interface-floating-ip-add <instance-id> <nic-id>
# Or add 192.168.10.50 as a secondary IP on the NI

# Step 2: On VMware side frr — withdraw the /32
vtysh
  conf t
  router bgp 65002
  address-family ipv4 unicast
  no network 192.168.10.50/32
  exit

# Step 3: On VPC side — confirm route is withdrawn
vtysh -c "show ip route 192.168.10.50"

# Step 4: Send gratuitous ARP to flush stale entries on both sides
arping -c 3 -A -I eth0 192.168.10.50

# Step 5: Confirm traffic now reaches VPC VSI not VMware VM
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
| Tunnel health | `ping 169.254.100.x` | Both gateways |
| ARP proxy firing | `tcpdump -i eth0 arp` | L2 VPN VSI |
| Tunnel forwarding | `tcpdump -i tun0` | Both gateways |
| End-to-end latency | `ping -i 0.2 -c 100` | Test VSI / Test VM |
| MAC seen by hosts | `arp -n` | Test VSI / Test VM |
| BGP session state | `vtysh -c "show bgp summary"` | Both gateways |
| /32 routes active | `vtysh -c "show ip route bgp"` | Both gateways |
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
| Ping fails, no ARP reply | Proxy ARP not enabled | `echo 1 > /proc/sys/net/ipv4/conf/eth0/proxy_arp` |
| ARP reply has wrong MAC | Traffic bypassing L2 VPN VSI | Check egress CR is attached to correct routing table |
| Tunnel ping fails | SG blocking GRE (protocol 47) | Add SG rule for protocol 47 from remote IP |
| Forwarded packets dropped by VPC | IP spoofing disabled on L2 VPN VSI NI | `ibmcloud is instance-network-interface-update ... --allow-ip-spoofing true` |
| BGP session down | Firewall blocking TCP 179 on tunnel | Check SG and host firewall rules |
| Migration: traffic still going on-prem | /32 not withdrawn, stale ARP | Withdraw BGP route, send GARP with `arping -A` |
| MTU issues | GRE overhead not accounted for | Set MTU 1476 on tun0 (1500 - 24 byte GRE header) |

---

## MTU Reference

| Encapsulation | Overhead | Recommended Inner MTU |
|---|---|---|
| GRE | 24 bytes | 1476 |
| GRE + IPSec | ~58 bytes | 1442 |
| VXLAN | 50 bytes | 1450 |

```bash
# Set tunnel MTU
ip link set tun0 mtu 1476

# Test MTU path
ping -M do -s 1452 -c 4 192.168.10.50
# 1452 + 8 (ICMP) + 20 (IP) = 1480 — adjust down if fragmentation occurs
```

---

## References

- IBM Cloud VPC Custom Routes: https://cloud.ibm.com/docs/vpc?topic=vpc-create-vpc-route
- IBM Cloud VPC IP Spoofing: https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about
- frr BGP documentation: https://docs.frrouting.org/en/latest/bgp.html
- NSX-T API Reference: https://developer.vmware.com/apis/nsx-t
- VMware PowerCLI Reference: https://developer.vmware.com/docs/powercli