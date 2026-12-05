# L2 unicast stretched network: manual build and test guide

Manual commands and test stages for the stretched network, kept as a lab test guide. It is not a reader page and is not published on the site.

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

# Allow WireGuard (UDP 51820) inbound from VMware L2 VPN Host
ibmcloud is security-group-rule-add <sg-id> inbound \
  --protocol udp --port-min 51820 --port-max 51820 \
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
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils wireguard-tools

# Step 1: WireGuard tunnel
wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
chmod 600 /etc/wireguard/private.key

ip link add wg0 type wireguard
wg set wg0 listen-port 51820 private-key /etc/wireguard/private.key
ip addr add 172.16.255.1/30 dev wg0
ip link set wg0 up

# Step 2: VXLAN over WireGuard IPs (not underlay IPs)
ip link add vxlan0 type vxlan id 100 \
  remote 172.16.255.2 \
  local 172.16.255.1 \
  dstport 4789
ip link set vxlan0 mtu 1350

# Step 3: Bridge ens3 + vxlan0
VNI_MAC=$(cat /sys/class/net/ens3/address)
ip link add br0 type bridge
ip link set br0 address $VNI_MAC    # br0 MAC must match VNI MAC or VPC drops frames
ip link set vxlan0 master br0
ip link set ens3 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 up
ip link set br0 up

# Move IP from ens3 to br0
ip addr flush dev ens3
ip addr add <vpc-vsi-private-ip>/24 dev br0
ip route add default via <subnet-b-gateway> dev br0
```

### VMware Side (L2 VPN Host)

```bash
# Install tools
apt-get update && apt-get install -y net-tools tcpdump arping bridge-utils wireguard-tools

# Step 1: WireGuard tunnel
wg genkey | tee /etc/wireguard/private.key | wg pubkey > /etc/wireguard/public.key
chmod 600 /etc/wireguard/private.key

ip link add wg0 type wireguard
wg set wg0 listen-port 51820 private-key /etc/wireguard/private.key
ip addr add 172.16.255.2/30 dev wg0
ip link set wg0 up

wg set wg0 peer <vpc-pubkey> endpoint <vpc-vsi-private-ip>:51820 \
  allowed-ips 172.16.255.1/32,192.168.10.0/24,192.168.20.0/24 \
  persistent-keepalive 25

# Step 2: VXLAN over WireGuard IPs
ip link add vxlan0 type vxlan id 100 \
  remote 172.16.255.1 \
  local 172.16.255.2 \
  dstport 4789
ip link set vxlan0 mtu 1350

# Step 3: Bridge ens224 (workload) + vxlan0
IFACE_MAC=$(cat /sys/class/net/ens224/address)
ip link add br0 type bridge
ip link set br0 address $IFACE_MAC   # br0 MAC must match ens224 MAC or NSX drops frames
ip link set vxlan0 master br0
ip link set ens224 master br0
bridge link set dev vxlan0 neigh_suppress on
ip link set vxlan0 up
ip link set br0 up

# Move IP from ens224 to br0
ip addr flush dev ens224
ip addr add 192.168.10.253/24 dev br0
ip route add default via 192.168.10.1 dev br0
```

### Test Tunnel

```bash
# Test WireGuard tunnel first
ping -c 4 172.16.255.2   # from VPC
ping -c 4 172.16.255.1   # from VMware

# Then test bridge connectivity
ping -c 4 192.168.10.253   # from VPC (via bridge)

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

This validates that when a VM moves from VMware to VPC, traffic follows it with no IP change. Includes iperf3 bandwidth comparison (tunnel vs local).

```bash
# Step 1: Baseline — ping VMware VMs to confirm reachability
ping -c 4 192.168.10.50   # VM-A
ping -c 4 192.168.10.60   # VM-B

# Step 1b: Pre-migration iperf3 (traffic crosses VXLAN-over-WireGuard tunnel)
# Server on VMware L2 VPN Host (192.168.10.253), client on test-vsi-1
iperf3 -s -B 192.168.10.253 -D -1   # on VMware side
iperf3 -c 192.168.10.253 -t 10 -J   # from test-vsi-1

# Step 2: Power off VMware VM-A via vCenter API
# MAC ages out of VMware-side bridge FDB

# Step 3: Provision migrated VSI with same IP (192.168.10.50)
# Send gratuitous ARP to update bridge FDB
arping -c 3 -A -I ens3 192.168.10.50

# Step 4: Confirm traffic now reaches VPC VSI not VMware VM
ping -c 5 192.168.10.50

# Step 4b: Post-migration iperf3 (traffic stays local in VPC)
# Server on migrated VSI (192.168.10.50), client on test-vsi-1
iperf3 -s -B 192.168.10.50 -D -1   # on migrated VSI
iperf3 -c 192.168.10.50 -t 10 -J   # from test-vsi-1

# Step 4c: Compare pre/post bandwidth — expect significant improvement
```

**Pass criteria:** Post-migration bandwidth is significantly higher than pre-migration (tunnel overhead eliminated). Typical: tunnel ~200-400 Mbps, VPC local ~2-5 Gbps depending on VSI profile.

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
| WireGuard tunnel | `wg show wg0` / `ping 172.16.255.x` | Both gateways |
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

## Performance Considerations

### Bottleneck: L2 VPN VSI NIC Throughput

All traffic for the stretched segment funnels through the L2 VPN VSI's single NIC (ens3 on br0). This includes VM↔VSI traffic, internet egress/ingress for VSIs, and tunnel overhead. Every cross-site byte crosses this NIC twice (in from one side, out to the other).

VPC instance bandwidth scales at **2 Gbps per vCPU**, split ~75% network / ~25% storage:

| Profile | vCPUs | Network BW (approx) |
|---------|-------|---------------------|
| **cx2-2x4** (current) | 2 | **~3 Gbps** |
| cx2-4x8 | 4 | ~6 Gbps |
| cx2-8x16 | 8 | ~12 Gbps |
| cx2-16x32 | 16 | ~24 Gbps |

Upgrading the L2 VPN VSI profile is the simplest way to increase tunnel throughput. The iperf3 tests in stage 6 measure 200-400 Mbps through the tunnel on cx2-2x4 — a larger profile would increase this proportionally.

### Bottleneck: Tunnel MTU Overhead

The VXLAN-over-WireGuard encapsulation stack consumes ~150 bytes per packet:

| Layer | Overhead |
|-------|----------|
| VXLAN (UDP + VXLAN header + inner Ethernet) | ~50 bytes |
| WireGuard (UDP + WG header + auth tag) | ~60 bytes |
| Outer IP/UDP | ~40 bytes |
| **Total** | **~150 bytes** |

With a 1500-byte underlay MTU, the inner (application) MTU is **1350** — any 1500-byte frames will fragment. TCP adjusts via path MTU discovery, but UDP-heavy workloads may see fragmentation overhead.

### Jumbo Frames (Configurable)

VPC, Transit Gateway, and VMware all support MTU 9000 (jumbo frames). With jumbo frames, the encapsulation overhead becomes negligible — the inner MTU far exceeds standard 1500-byte frames, so applications see no MTU penalty from the tunnel.

| Underlay MTU | WireGuard MTU | VXLAN (inner) MTU | Result |
|---|---|---|---|
| 1500 (default) | 1440 | **1350** | Applications must use reduced MTU |
| 9000 (jumbo) | 8940 | **8800** | No fragmentation — inner MTU exceeds 1500 |

Jumbo frames are controlled by `JUMBO_FRAMES` in `config/vpc.conf`:

```bash
# config/vpc.conf
JUMBO_FRAMES="true"   # enables MTU 9000 on all interfaces
```

When enabled, the config derives all MTU values automatically:
- Underlay (ens3, ens224, br0): 9000
- WireGuard (wg0): 8940 (9000 - 60 overhead)
- VXLAN (vxlan0): 8800 (8940 - 50 overhead, rounded down)

Scripts 06 and 07 apply these MTUs to all interfaces (ens3/ens224, wg0, vxlan0, br0). No manual MTU configuration is needed.

To verify jumbo frames work end-to-end after deployment:
```bash
# From L2 VPN VSI, test large packets to VMware host across TGW (DF bit set)
ping -M do -s 8972 10.134.159.122   # 8972 + 28 = 9000
```

---

## Common Failure Points

| Symptom | Likely Cause | Fix |
|---|---|---|
| Ping fails, no ARP reply | Bridge not forwarding or interface not attached to br0 | `ip link set ens3 master br0 && ip link set br0 up` |
| Subnet A VSI can't ping VMware VM directly | VPC fabric handles 192.168.10.x at L2 — egress CR never fires for same-subnet destinations | By design: route through L2 VPN VSI (192.168.10.254) which bridges to VMware |
| Return traffic (VMware → Subnet A) fails | Missing /32 route on L2 VPN VSI, or route daemon not running | Check `systemctl status l2vpn-route-daemon` and `journalctl -u l2vpn-route-daemon`. Manual fix: `ip route add 192.168.10.5/32 via 192.168.20.1` |
| L2 VPN VSI can't ARP for VMware VMs | Overlay IP on br0 is /32 instead of /24 — kernel has no source IP for ARP | Must use `/24` address: `ip addr add 192.168.10.254/24 dev br0`. The /32 return routes override the connected /24 route for VPC IPs |
| WireGuard tunnel ping fails | SG blocking UDP 51820 | Add SG rule for UDP 51820 from remote IP |
| VXLAN over WireGuard not working | WireGuard tunnel not up, or VXLAN endpoints not using WG IPs | Verify `wg show` on both sides; VXLAN must use 172.16.255.x not underlay IPs |
| Forwarded packets dropped by VPC | IP spoofing disabled on L2 VPN VSI NI | `ibmcloud is instance-network-interface-update ... --allow-ip-spoofing true` |
| Bridge not forwarding | neigh_suppress not enabled or port not attached | `bridge link set dev vxlan0 neigh_suppress on` |
| Migration: traffic still going on-prem | Stale bridge FDB entry, no GARP sent | Send GARP with `arping -A`, wait for FDB age-out |
| MTU issues | VXLAN + WireGuard overhead not accounted for | Set MTU 1350 on vxlan0 (1500 - 50 VXLAN - ~100 WireGuard/UDP/IP) |
| NSX drops unknown MACs | MAC discovery profile not configured | Enable `mac_learning_enabled` + `unknown_unicast_flooding_enabled` on workload segment |

---

## MTU Reference

Controlled by `JUMBO_FRAMES` in `config/vpc.conf`. All values are derived automatically.

| Setting | Underlay | WireGuard (wg0) | VXLAN (vxlan0) | Inner payload |
|---|---|---|---|---|
| `JUMBO_FRAMES="false"` | 1500 | 1440 | **1350** | Must fit in 1350 |
| `JUMBO_FRAMES="true"` | 9000 | 8940 | **8800** | Standard 1500 fits easily |

```bash
# Test inner MTU path (DF bit set — will fail if MTU is too small)
# Default (1350 inner):
ping -M do -s 1322 -c 4 192.168.10.50   # 1322 + 28 = 1350

# Jumbo (8800 inner):
ping -M do -s 8772 -c 4 192.168.10.50   # 8772 + 28 = 8800
```

---

## References

- IBM Cloud VPC Custom Routes: https://cloud.ibm.com/docs/vpc?topic=vpc-create-vpc-route
- IBM Cloud VPC IP Spoofing: https://cloud.ibm.com/docs/vpc?topic=vpc-ip-spoofing-about
- NSX-T API Reference: https://developer.vmware.com/apis/nsx-t
- VMware PowerCLI Reference: https://developer.vmware.com/docs/powercli
- IBM Cloud VPC Networking Concepts: https://cloud.ibm.com/docs/vpc?topic=vpc-about-networking-for-vpc
- IBM Cloud VPC Network Flows: https://cloud.ibm.com/docs/vpc-journey?topic=vpc-journey-vpc-network-flows
- Building a vendor-agnostic flow-based SDN for IBM Cloud: https://developer.ibm.com/articles/awb-building-vendor-agnostic-flow-based-sdn-ibm-cloud/
