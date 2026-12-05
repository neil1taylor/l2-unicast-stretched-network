# Evidence: tutorial.md, tutorial-part-2.md and terraform-ansible-guide.md

Statements on the pages come from the repo files below. Console output captured from the scripts is kept here, not on the pages.

## Sources

- Commands, script names, defaults: `scripts/build/*.sh`, `scripts/build/00-vpc.conf`, `CLAUDE.md` (Architecture, Network Details).
- Terraform and Ansible steps: `Makefile`, `terraform/`, `ansible/`, `gen-inventory.sh`.
- Terms and the diagram (VPC Subnet A 192.168.10.0/24, Subnet B 192.168.20.0/24, tgw-de, br0/wg0/vxlan0, NSX T1): `CLAUDE.md` Architecture and Key Design Decisions.

## Script output removed from tutorial.md

Each block below was the "expected output" of a step. Step numbers are those on the page now.

### Captured output 1

```
[PASS]  T1 gateway created: l2ext-t1
[PASS]  Segment created: l2ext-192-168-10-0
[PASS]  Segment created: l2ext-transport
[PASS]  MAC learning + unknown unicast flooding enabled on l2ext-192-168-10-0
[PASS]  VM 'vm-a' deployed and powered on
[PASS]  VM 'vm-b' deployed and powered on
[PASS]  L2 VPN Host 'l2vpn-host' deployed
[PASS]  VMware setup complete
```

### Captured output 2

```
[PASS]  Metadata service enabled
[PASS]  Trusted profile created: Profile-...
[PASS]  Compute resource rule added
[PASS]  Viewer policy attached
[INFO]  Trusted profile setup complete
```

### Captured output 3

```
[PASS]  VXLAN bridge configured successfully
[PASS]  Route daemon running — 2 /32 routes active
[PASS]  TEE+DROP configured: 3 TEE rules on <secondary-iface>
[INFO]  L2 VPN VSI configuration complete
[INFO]    WireGuard: 192.168.20.4 → 10.134.159.122 (port 51820)
[INFO]    VXLAN: 172.16.255.1 → 172.16.255.2 (VNI 100, MTU 8800, over WireGuard)
[INFO]  VPC WireGuard public key (needed for script 11):
[INFO]    c5upoyGN...
```

### Captured output 4

```
[PASS]  WireGuard tunnel UP
[PASS]  VMware-side VXLAN bridge configured
[INFO]    Proxy ARP enabled on br0 for VMware-side ARP resolution
```

### Captured output 5

```
[PASS]  Stage 1 PASSED: WireGuard tunnel healthy
[PASS]  Stage 2 PASSED: Bridge FDB has learned MACs
[PASS]  Stage 3 PASSED: ARP resolution working
[PASS]  Stage 4 PASSED: End-to-end ping working
[PASS]  Stage 5 PASSED: WireGuard, VXLAN, and bridge healthy
```


## Part 2 diagram
- **Statement:** steps 7 to 12 create the trusted profile, the egress custom route, the test VSIs, the L2 VPN VSI configuration and the VMware tunnel configuration.
- **Source:** the Step 7 to 12 headings of `tutorial-part-2.md`. Layout: `docs/diagrams/tutorial-part-2.json`.
