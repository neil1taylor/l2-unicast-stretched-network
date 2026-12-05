# Evidence: design.md, design-glossary.md, design-vpc-fabric.md, design-traffic-flows.md, vpc-l2-behavior.md and README.md

Grade: partly executed. The design pages restate the design that the scripts in `scripts/build/` implement and the behaviour measured in `vpc-l2-behavior.md`. The layer 2 measurements are the record in that page (one run, one subnet, Ubuntu 22.04). The design statements were carried over from the former `design.md` ("Test Guide") and not re-run.

## Where the old design.md went
- The former `design.md` was split. Overview and architecture stayed in `design.md`; the glossary, the fabric internals and the traffic flows became `docs/design-glossary.md`, `docs/design-vpc-fabric.md` and `docs/design-traffic-flows.md`.
- The manual CLI prerequisites, test stages, VMware and NSX command lists, performance notes, failure points and MTU reference moved unchanged to `docs/test-guide.md`. That file is a lab test guide and is not a reader page. Its commands were not run again for this change, so the reader pages do not repeat them. Performance, MTU and failure-point content is a gap: it has no reader page yet.

## fabric-behaviour
- **Statement:** proxy-ARP, delivery to the VNI that owns a reserved IP, and the kernel dropping packets for IPs it does not own.
- **Source:** `vpc-l2-behavior.md` categories 06, 07 and 11; `CLAUDE.md` Key Design Decisions.

## secondary-ip-approach
- **Statement:** secondary reserved IPs on a Subnet A VNI cannot forward, because the kernel must own the address to accept it.
- **Source:** the table and tcpdump results in `design-vpc-fabric.md`, carried over from the former design page. The wording "the earlier theory ... was incorrect" and the test number were removed from the page.

## diagrams
- **Layouts:** `diagrams/design.json`, `design-glossary.json`, `design-vpc-fabric.json`, `design-traffic-flows.json`, `vpc-l2-behavior.json`, `tutorial-part-2.json` in `docs/diagrams/`.
- **Source:** addresses and component names from `CLAUDE.md` Architecture.
