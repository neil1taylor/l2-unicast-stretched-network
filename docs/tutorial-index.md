# Stretch a VMware L2 network to IBM Cloud VPC in two parts

<!-- evidence: none -->

Follow two tutorial pages that stretch one VMware layer 2 segment into IBM Cloud VPC so VMs keep their IP addresses: build the VPC side, then connect and test.

![A VMware segment 192.168.10.0/24 reaches an IBM Cloud VPC through an L2 VPN host, a WireGuard and VXLAN tunnel, a Transit Gateway and an L2 VPN VSI. Part 1 builds the VPC side. Part 2 adds the test VSIs and configures both tunnel ends.](images/tutorial-index.drawio.svg)

[Download the editable diagram](images/tutorial-index.drawio.svg) to open it in draw.io. Bold labels are what the two parts build. Grey labels show the existing VMware segment. Each number matches a line of the key.

Key to the diagram:

1. Part 1, steps 1 to 6, builds the VPC side up to the L2 VPN VSI.
1. Part 2, steps 7 to 12, adds the routes and test VSIs, configures both tunnel ends and runs the tests.

## Terms used in this page

- **Stretched network:** one layer 2 subnet that exists in VMware and in VPC at the same time.
- **L2 VPN VSI:** the VPC virtual server instance (VSI) that holds the VPC end of the tunnel.
- **WireGuard and VXLAN tunnel:** the encrypted tunnel that carries the layer 2 frames between VMware and the VPC.
- **Transit Gateway:** the IBM Cloud router that connects VMware to the VPC over private addresses.

## Reading order

1. [Deploy a stretched L2 network from VMware to IBM Cloud VPC](tutorial.md). Part 1 of 2: steps 1 to 6 build the VPC side.
1. [Connect and test a stretched L2 network from VMware to VPC](tutorial-part-2.md). Part 2 of 2: steps 7 to 12 create the trusted profile, routes and test VSIs, configure both tunnel ends and run the tests.

## Next steps

For traffic flows, VPC fabric behaviour and troubleshooting, read the design pages in the L2 stretched network guides.
