# VXLAN Bridge Rework — Design Spec

## Summary

Replace the current GRE + proxy ARP + static routes + FRR BGP approach with VXLAN + Linux bridge + ARP suppression. This simplifies the L2 extension by removing the control plane entirely — MAC learning happens automatically via the bridge, and ARP suppression keeps broadcast traffic local at scale (hundreds of VMs).

Additionally, the VMware L2 VPN Host is no longer pre-configured — scripts provision it from an Ubuntu cloud image OVA via the vCenter API.

## Architecture

```
VPC (eu-de)                                  VMware On-Premises
─────────────────────────────────            ──────────────────────────────
Subnet A  192.168.10.0/24                    VLAN  192.168.10.0/24
  VSI 1   192.168.10.10                        VM-A  192.168.10.50
  VSI 2   192.168.10.20                        VM-B  192.168.10.60
  ...up to hundreds of VSIs                    ...up to hundreds of VMs
  Egress CR 0.0.0.0/0 → L2 VPN VSI
                                             L2 VPN Host (Ubuntu cloud-init VM)
Subnet B  192.168.20.0/24 (transit)               provisioned via vCenter API
  L2 VPN VSI                                   eth0 on 192.168.10.0/24 portgroup
    eth0 (192.168.20.x) ─┐                        eth0 ─┐
                      br0                            br0
    vxlan0 ───────────┘                        vxlan0 ─┘
         └────── VXLAN VNI 100 (UDP 4789) ──────┘
                  over TGW (private IPs)

Both bridges: neigh_suppress on → ARP stays local once learned
```

### What stays the same
- VPC Subnet A (192.168.10.0/24) and Subnet B (192.168.20.0/24)
- IP spoofing enabled on L2 VPN VSI NIC
- Egress custom routes on Subnet A steering traffic to L2 VPN VSI
- Connectivity via Transit Gateway (private IPs, no public internet)

### What changes
- GRE tunnel → VXLAN (VNI 100, UDP 4789)
- Proxy ARP + static ARP + /32 routes → Linux bridge with MAC learning
- FRR BGP → removed entirely
- VMware L2 VPN Host → provisioned by scripts from Ubuntu cloud image OVA

## Data Flow

### Normal traffic (VPC VSI → VMware VM)

1. VSI 1 (192.168.10.10) sends packet to VM-A (192.168.10.50)
2. VSI 1 ARPs for 192.168.10.50 — egress custom route steers it to L2 VPN VSI
3. L2 VPN VSI's bridge checks FDB — if MAC is known on vxlan0, forwards there; if unknown, floods once across VXLAN (learning happens)
4. Packet arrives at VMware L2 VPN Host's bridge, which forwards to eth0 on the portgroup
5. VM-A receives the packet

### ARP suppression (steady state)

1. VSI 2 ARPs for 192.168.10.50
2. L2 VPN VSI's bridge already has the neighbor entry from previous traffic
3. Bridge answers the ARP locally with the cached MAC — no tunnel crossing
4. VSI 2 sends directly, bridge forwards via vxlan0

### Migration (VMware VM-A → VPC VSI)

1. Power off VM-A on VMware via vCenter API
2. VM-A's MAC ages out of VMware-side bridge FDB
3. Provision new VPC VSI with 192.168.10.50 as secondary IP on Subnet A
4. New VSI sends GARP — VPC-side bridge learns MAC locally on eth0 (no longer on vxlan0)
5. Traffic to 192.168.10.50 now stays local in VPC
6. VMware VMs reaching 192.168.10.50 hit the VMware-side bridge, which floods once (unknown destination), VPC-side bridge receives and delivers locally

No BGP withdrawal needed. No route manipulation. MAC learning handles convergence.

## VMware L2 VPN Host Provisioning

New script: `scripts/00-provision-vmware-l2vpn-host.sh`

1. **Download Ubuntu 22.04 cloud image OVA** from cloud-images.ubuntu.com (if not already in vCenter content library)
2. **Upload to vCenter content library** via vCenter REST API
3. **Deploy VM from content library item** — connect NIC to 192.168.10.0/24 portgroup, set VM name `l2vpn-host`
4. **Configure networking** — static IP (192.168.10.5), reachable from VPC via TGW
5. **Configure VXLAN + bridge via SSH:**
   ```bash
   ip link add vxlan0 type vxlan id 100 remote <L2VPN_VSI_SUBNET_B_IP> dstport 4789 local 192.168.10.5
   ip link add br0 type bridge
   ip link set vxlan0 master br0
   ip link set eth0 master br0
   bridge link set dev vxlan0 neigh_suppress on
   ip link set vxlan0 up
   ip link set br0 up
   ```

## L2 VPN VSI Configuration

Reworked `scripts/06-configure-l2vpn-vsi.sh`:

1. **Enable IP forwarding**
2. **Create VXLAN interface:**
   ```bash
   ip link add vxlan0 type vxlan id 100 remote 192.168.10.5 dstport 4789 local <VSI_SUBNET_B_IP>
   ```
3. **Create bridge, join interfaces:**
   ```bash
   ip link add br0 type bridge
   ip link set vxlan0 master br0
   ip link set eth0 master br0
   bridge link set dev vxlan0 neigh_suppress on
   ip link set vxlan0 up
   ip link set br0 up
   ```
4. **Persist across reboots** via if-up script

Removed: proxy_arp sysctl, ip neigh/route entries, FRR install/config.

## Security Groups

`scripts/03-security-groups.sh` changes:
- Remove: GRE (protocol 47) inbound rule
- Add: UDP 4789 inbound from VMware L2 VPN Host IP (VXLAN encapsulation)

## Config Changes

### `config/vpc.conf` — remove
```
VMWARE_VM_A_MAC="..."
VMWARE_VM_B_MAC="..."
BGP_LOCAL_AS="65001"
BGP_REMOTE_AS="65002"
TUNNEL_LOCAL_IP="169.254.100.1"
TUNNEL_REMOTE_IP="169.254.100.2"
TUNNEL_MTU="1476"
```

### `config/vpc.conf` — add
```
VXLAN_VNI="100"
VXLAN_PORT="4789"
VXLAN_MTU="1450"
VMWARE_L2VPN_HOST_NAME="l2vpn-host"
VMWARE_OVA_URL="https://cloud-images.ubuntu.com/releases/22.04/release/ubuntu-22.04-server-cloudimg-amd64.ova"
VMWARE_PORTGROUP="VM-Network-192.168.10"
VMWARE_DATASTORE=""    # auto-discovered from vCenter API if empty
VMWARE_CLUSTER=""      # auto-discovered from vCenter API if empty
```

### `config/vpc.conf` — keep
```
VPC_NAME, REGION, ZONE, RESOURCE_GROUP
SUBNET_A_NAME, SUBNET_A_CIDR, SUBNET_B_NAME, SUBNET_B_CIDR
L2VPN_VSI_NAME, L2VPN_PROFILE, L2VPN_IMAGE_NAME
TEST_VSI_1_NAME, TEST_VSI_2_NAME
VMWARE_L2VPN_HOST_IP, VMWARE_VM_A_IP, VMWARE_VM_B_IP
VMWARE_VM_A_NAME, VMWARE_VM_B_NAME
VMWARE_SSH_USER, VMWARE_SSH_KEY
```

### Remove files
- `config/frr-vpc.conf`
- `config/frr-vmware.conf`
- `scripts/00-discover-vmware.sh`

## Script Execution Order

```bash
# 1. Provision VMware L2 VPN Host (new)
bash scripts/00-provision-vmware-l2vpn-host.sh
bash scripts/00-generate-ssh-key.sh

# 2. Provision VPC infrastructure (unchanged)
bash scripts/01-vpc-provision.sh
bash scripts/02-l2vpn-vsi-provision.sh
bash scripts/03-security-groups.sh          # modified: UDP 4789 instead of GRE
bash scripts/04-custom-routes.sh
bash scripts/05-test-vsi-provision.sh

# 3. Configure L2 extension (modified)
bash scripts/06-configure-l2vpn-vsi.sh      # VXLAN + bridge, no FRR

# 4. Test
bash tests/run-all.sh
bash tests/run-all.sh --with-migration

# 5. Teardown (modified: also deletes VMware L2 VPN Host)
bash scripts/99-teardown.sh
```

## Test Stages

| Stage | Description |
|---|---|
| 1 | VXLAN + bridge health: vxlan0 up, br0 up, neigh_suppress on, ping between L2 VPN VSI and L2 VPN Host via bridge |
| 2 | Bridge FDB verification: bridge is forwarding, FDB entries populate after traffic |
| 3 | ARP suppression verify: send ARP, confirm bridge answers locally from cache (no flood on vxlan0) |
| 4 | End-to-end ping: VPC VSI ↔ VMware VM, confirm packets traverse bridge + vxlan0 |
| 5 | Bridge/VXLAN health check: FDB entry count, neigh_suppress stats, VXLAN counters |
| 6 | Migration: power off VM-A → provision VPC VSI with same IP → GARP → verify connectivity (no BGP manipulation) |

## Teardown

`scripts/99-teardown.sh` adds:
- Delete VMware L2 VPN Host VM via vCenter API
- Remove content library item (optional)
