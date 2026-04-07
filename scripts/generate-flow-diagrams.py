#!/usr/bin/env python3
"""Generate draw.io XML for L2 unicast stretched network traffic flow diagrams."""

import html


def esc(text):
    return html.escape(text, quote=True)


def cell(id, value="", style="", parent="1", vertex=True, edge=False,
         x=None, y=None, w=None, h=None, source=None, target=None, points=None):
    attrs = [f'id="{id}"']
    if value:
        attrs.append(f'value="{esc(value)}"')
    if style:
        attrs.append(f'style="{style}"')
    if parent:
        attrs.append(f'parent="{parent}"')
    if vertex:
        attrs.append('vertex="1"')
    if edge:
        attrs.append('edge="1"')
        attrs = [a for a in attrs if 'vertex=' not in a]
    if source:
        attrs.append(f'source="{source}"')
    if target:
        attrs.append(f'target="{target}"')
    attr_str = " ".join(attrs)
    if x is not None and y is not None:
        geo = f'<mxGeometry x="{x}" y="{y}"'
        if w: geo += f' width="{w}"'
        if h: geo += f' height="{h}"'
        geo += ' as="geometry" />'
        return f'        <mxCell {attr_str}>\n          {geo}\n        </mxCell>'
    elif edge:
        if points:
            geo = '<mxGeometry relative="1" as="geometry">\n'
            geo += '            <Array as="points">\n'
            for px, py in points:
                geo += f'              <mxPoint x="{px}" y="{py}" />\n'
            geo += '            </Array>\n          </mxGeometry>'
        else:
            geo = '<mxGeometry relative="1" as="geometry" />'
        return f'        <mxCell {attr_str}>\n          {geo}\n        </mxCell>'
    else:
        return f'        <mxCell {attr_str} />'


def elabel(id, value, parent_edge):
    style = "edgeLabel;html=1;align=center;verticalAlign=middle;resizable=0;points=[];fontSize=8;fontColor=#333333;"
    return f'        <mxCell id="{id}" value="{esc(value)}" style="{style}" parent="{parent_edge}" vertex="1" connectable="0">\n          <mxGeometry relative="1" as="geometry"><mxPoint as="offset" /></mxGeometry>\n        </mxCell>'


def step_num(id, num, color, x, y):
    style = f"ellipse;whiteSpace=wrap;html=1;fillColor={color};strokeColor={color};fontSize=13;fontStyle=1;fontColor=#FFFFFF;"
    return cell(id, str(num), style, x=x, y=y, w=28, h=28)


def note(id, text, x, y, w, h, color="#999999"):
    style = f"rounded=1;whiteSpace=wrap;html=1;dashed=1;dashPattern=4 4;fillColor=#FFFDE7;strokeColor={color};fontSize=9;align=left;spacingLeft=6;spacingTop=3;verticalAlign=top;"
    return cell(id, text, style, x=x, y=y, w=w, h=h)


def arrow(id, color, source=None, target=None, points=None, dashed=False):
    d = "dashed=1;dashPattern=8 4;" if dashed else ""
    style = f"rounded=1;orthogonalLoop=1;strokeColor={color};strokeWidth=3;{d}endArrow=block;endFill=1;"
    return cell(id, "", style, vertex=False, edge=True, source=source, target=target, points=points)


# ─── Base topology (compact) ───

def topo(p):
    """Compact topology skeleton reused in flow tabs 1-4."""
    c = []
    # Containers
    c.append(cell(f"{p}100", "IBM Cloud VPC",
        "shape=mxgraph.ibm2.group;ibmNoTitle=0;ibmBorderColor=#006699;ibmBGColor=#EBF5FB;fontStyle=1;fontSize=12;fontColor=#006699;strokeColor=#006699;strokeWidth=2;fillColor=#EBF5FB;verticalAlign=top;spacingTop=5;",
        x=30, y=40, w=680, h=580))
    c.append(cell(f"{p}101", "Subnet A  192.168.10.0/24",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontStyle=1;fontSize=10;verticalAlign=top;arcSize=5;",
        x=50, y=90, w=240, h=500))
    c.append(cell(f"{p}102", "Subnet B  192.168.20.0/24",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#dae8fc;strokeColor=#6c8ebf;fontStyle=1;fontSize=10;verticalAlign=top;arcSize=5;",
        x=310, y=90, w=380, h=500))
    c.append(cell(f"{p}103", "VMware On-Premises",
        "shape=mxgraph.ibm2.group;ibmNoTitle=0;ibmBorderColor=#5D7B8A;ibmBGColor=#F2F3F4;fontStyle=1;fontSize=12;fontColor=#5D7B8A;strokeColor=#5D7B8A;strokeWidth=2;fillColor=#F2F3F4;verticalAlign=top;spacingTop=5;",
        x=870, y=40, w=540, h=580))
    c.append(cell(f"{p}104", "NSX Overlay  192.168.10.0/24",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontStyle=1;fontSize=10;verticalAlign=top;arcSize=5;",
        x=890, y=90, w=500, h=500))

    # Components — short labels
    c.append(cell(f"{p}200", "<b>test-vsi-1</b>\n.4",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontSize=10;arcSize=8;",
        x=80, y=180, w=170, h=50))
    c.append(cell(f"{p}201", "<b>test-vsi-2</b>\n.5",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontSize=10;arcSize=8;",
        x=80, y=310, w=170, h=50))
    c.append(cell(f"{p}202",
        "<b>L2 VPN VSI</b>\n\n"
        "ens9 (VNI, Subnet A)\n"
        "ens3 (Subnet B, .20.4)\n"
        "br0 = ens3 + vxlan0 (.254/24)\n"
        "wg0 (172.16.255.1)",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#dae8fc;strokeColor=#6c8ebf;fontSize=9;arcSize=8;align=left;spacingLeft=8;verticalAlign=top;spacingTop=6;",
        x=330, y=140, w=200, h=130))
    c.append(cell(f"{p}300",
        "<b>L2 VPN Host</b>\n\n"
        "ens224 (workload)\n"
        "br0 = ens224 + vxlan0 (.253/24)\n"
        "wg0 (172.16.255.2)\n"
        "ens192 (VLAN 832)",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#f2f3f4;strokeColor=#5D7B8A;fontSize=9;arcSize=8;align=left;spacingLeft=8;verticalAlign=top;spacingTop=6;",
        x=910, y=140, w=200, h=130))
    c.append(cell(f"{p}301", "<b>VM-A</b>\n.50",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontSize=10;arcSize=8;",
        x=1160, y=160, w=120, h=50))
    c.append(cell(f"{p}302", "<b>VM-B</b>\n.60",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#d5e8d4;strokeColor=#82b366;fontSize=10;arcSize=8;",
        x=1160, y=280, w=120, h=50))

    # VPC Fabric
    c.append(cell(f"{p}150", "VPC Fabric (proxy ARP)",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8F5E9;strokeColor=#82b366;fontSize=8;fontStyle=2;arcSize=20;",
        x=50, y=130, w=240, h=25))

    # TGW
    c.append(cell(f"{p}350", "TGW",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#fff2cc;strokeColor=#d6b656;fontSize=9;fontStyle=1;",
        x=740, y=190, w=60, h=30))

    # Tunnel label
    c.append(cell(f"{p}400", "VXLAN over WireGuard\nVNI 100, UDP 51820",
        "text;html=1;strokeColor=none;fillColor=none;align=center;verticalAlign=middle;whiteSpace=wrap;fontSize=8;fontColor=#666666;fontStyle=2;",
        x=720, y=225, w=140, h=30))

    # T1/T0
    c.append(cell(f"{p}T1", "<b>T1</b> .1 (GW)",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8EAF6;strokeColor=#5C6BC0;fontSize=9;arcSize=8;",
        x=1160, y=400, w=100, h=35))
    c.append(cell(f"{p}T0", "<b>T0</b> SNAT",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8EAF6;strokeColor=#5C6BC0;fontSize=9;arcSize=8;",
        x=1000, y=400, w=90, h=35))
    c.append(cell(f"{p}T1T0", "",
        "endArrow=block;endFill=1;strokeColor=#5C6BC0;strokeWidth=1;",
        vertex=False, edge=True, source=f"{p}T1", target=f"{p}T0"))

    return c


def title(p, text, color):
    return [cell(f"{p}TITLE", f"<b>{esc(text)}</b>",
        f"rounded=0;whiteSpace=wrap;html=1;fillColor={color};strokeColor={color};fontSize=14;fontColor=#FFFFFF;fontStyle=1;verticalAlign=middle;",
        x=30, y=0, w=1380, h=30)]


# ─── Flow 1: VPC → VMware VM ───

def flow1():
    p, color = "F1", "#00B050"
    c = title(p, "Flow 1: VPC VSI -> VMware VM (TEE+DROP)", color) + topo(p)

    # Step 1: ARP + delivery to ens9
    c.append(step_num(f"{p}S1", 1, color, x=70, y=245))
    c.append(arrow(f"{p}E1", color, source=f"{p}200", target=f"{p}202",
        points=[(290, 205), (290, 170)]))
    c.append(elabel(f"{p}E1L", "ARP -> fabric proxy-ARPs\n(.50 reserved on ens9 VNI)\ndelivers to ens9", f"{p}E1"))

    # Step 2: TEE+DROP
    c.append(step_num(f"{p}S2", 2, color, x=325, y=280))
    c.append(note(f"{p}N2",
        "<b>iptables mangle PREROUTING:</b>\n"
        "-i ens9 -d .50 -j TEE --gw .253\n"
        "-i ens9 -d .50 -j DROP\n\n"
        "TEE copies to .253 via br0\nDROP discards original",
        x=320, y=290, w=220, h=110, color=color))

    # Step 3: Tunnel
    c.append(step_num(f"{p}S3", 3, color, x=555, y=190))
    c.append(arrow(f"{p}E3", color, source=f"{p}202", target=f"{p}300",
        points=[(600, 205), (740, 205), (840, 205)]))
    c.append(elabel(f"{p}E3L", "br0 -> vxlan0 -> wg0\n-> TGW -> VMware", f"{p}E3"))

    # Step 4: Delivery to VM
    c.append(step_num(f"{p}S4", 4, color, x=1135, y=160))
    c.append(arrow(f"{p}E4", color, source=f"{p}300", target=f"{p}301"))
    c.append(elabel(f"{p}E4L", "br0 -> ens224\n-> VM-A", f"{p}E4"))

    # Summary
    c.append(note(f"{p}SUM",
        "<b>Key:</b> VPC fabric delivers to ens9 (reserved IP match). "
        "iptables TEE copies to VMware bridge (.253) via br0/tunnel. "
        "DROP prevents local acceptance.",
        x=50, y=470, w=620, h=50, color=color))
    return c


# ─── Flow 2: VMware VM → VPC ───

def flow2():
    p, color = "F2", "#0070C0"
    c = title(p, "Flow 2: VMware VM -> VPC VSI (Proxy ARP + /32 routes)", color) + topo(p)

    # Step 1: VM sends, ARP floods
    c.append(step_num(f"{p}S1", 1, color, x=1135, y=225))
    c.append(arrow(f"{p}E1", color, source=f"{p}301", target=f"{p}300",
        points=[(1090, 185)]))
    c.append(elabel(f"{p}E1L", "ARP floods via NSX\nunknown unicast", f"{p}E1"))

    # Step 2: Through tunnel to VPC br0
    c.append(step_num(f"{p}S2", 2, color, x=840, y=190))
    c.append(arrow(f"{p}E2", color, source=f"{p}300", target=f"{p}202",
        points=[(840, 205), (740, 205), (600, 205)]))
    c.append(elabel(f"{p}E2L", "ens224 -> br0 -> vxlan0\n-> WG -> TGW -> VPC br0", f"{p}E2"))

    # Step 3: Proxy ARP responds
    c.append(step_num(f"{p}S3", 3, color, x=325, y=280))
    c.append(note(f"{p}N3",
        "<b>Proxy ARP on br0:</b>\n"
        "ARP for .4 arrives on br0\n"
        "Route: .4/32 dev ens9 (diff iface)\n"
        "-> br0 responds with its MAC",
        x=320, y=290, w=210, h=80, color=color))

    # Step 4: /32 route -> ens9 -> fabric -> VSI
    c.append(step_num(f"{p}S4", 4, color, x=290, y=170))
    c.append(arrow(f"{p}E4", color, source=f"{p}202", target=f"{p}200",
        points=[(290, 205)]))
    c.append(elabel(f"{p}E4L", ".4/32 dev ens9\n-> VPC fabric\n-> test-vsi-1", f"{p}E4"))

    # Summary
    c.append(note(f"{p}SUM",
        "<b>Key:</b> /32 routes via ens9 enable proxy ARP (different interface condition) "
        "and route replies from br0 -> ens9 -> VPC fabric. "
        "NOT marked by fwmark 200 (source IS in 192.168.10.0/24).",
        x=50, y=470, w=620, h=50, color=color))
    return c


# ─── Flow 3: VPC → Internet ───

def flow3():
    p, color = "F3", "#FF8C00"
    c = title(p, "Flow 3: VPC VSI -> Internet (via VMware T1/T0 SNAT)", color) + topo(p)

    # Internet cloud
    c.append(cell(f"{p}INET", "<b>Internet</b>",
        "ellipse;shape=cloud;whiteSpace=wrap;html=1;fillColor=#f5f5f5;strokeColor=#666666;fontSize=10;fontStyle=1;",
        x=870, y=480, w=120, h=60))

    # Step 1: Egress CR
    c.append(step_num(f"{p}S1", 1, color, x=70, y=245))
    c.append(arrow(f"{p}E1", color, source=f"{p}200", target=f"{p}202",
        points=[(290, 205), (290, 170)]))
    c.append(elabel(f"{p}E1L", "Egress CR: 0.0.0.0/0\n-> L2 VPN VSI (ens3)", f"{p}E1"))

    # Step 2: Default route via br0 -> tunnel
    c.append(step_num(f"{p}S2", 2, color, x=555, y=190))
    c.append(arrow(f"{p}E2", color, source=f"{p}202", target=f"{p}300",
        points=[(600, 205), (740, 205), (840, 205)]))
    c.append(elabel(f"{p}E2L", "default via .253 dev br0\n-> tunnel -> VMware", f"{p}E2"))

    c.append(note(f"{p}N2", "ip route: default via 192.168.10.253 dev br0",
        x=330, y=280, w=220, h=30, color=color))

    # Step 3: T1 -> T0
    c.append(step_num(f"{p}S3", 3, color, x=1135, y=290))
    c.append(arrow(f"{p}E3", color, source=f"{p}300", target=f"{p}T1",
        points=[(1210, 280)]))
    c.append(elabel(f"{p}E3L", "br0 -> T1 (.1)", f"{p}E3"))

    # Step 4: SNAT -> internet
    c.append(step_num(f"{p}S4", 4, color, x=970, y=395))
    c.append(arrow(f"{p}E4", color, source=f"{p}T0", target=f"{p}INET"))
    c.append(elabel(f"{p}E4L", "SNAT .10.X -> 158.177.127.5\n-> internet", f"{p}E4"))

    c.append(note(f"{p}SUM",
        "<b>Key:</b> VMware T1 is default GW for all workloads. "
        "Internet traffic flows through tunnel to VMware T1/T0 for SNAT.",
        x=50, y=550, w=500, h=40, color=color))
    return c


# ─── Flow 4: Internet → VPC ───

def flow4():
    p, color = "F4", "#FF8C00"
    c = title(p, "Flow 4: Internet -> VPC VSI (MARK 200 policy routing)", color) + topo(p)

    c.append(cell(f"{p}INET", "<b>Internet</b>",
        "ellipse;shape=cloud;whiteSpace=wrap;html=1;fillColor=#f5f5f5;strokeColor=#666666;fontSize=10;fontStyle=1;",
        x=870, y=480, w=120, h=60))

    # Step 1: Internet -> T0 -> T1 -> VMware br0
    c.append(step_num(f"{p}S1", 1, color, x=970, y=395))
    c.append(arrow(f"{p}E1", color, source=f"{p}INET", target=f"{p}T0"))
    c.append(elabel(f"{p}E1L", "reverse SNAT", f"{p}E1"))
    c.append(arrow(f"{p}E1b", color, source=f"{p}T1", target=f"{p}300",
        points=[(1210, 280)]))
    c.append(elabel(f"{p}E1bL", "T1 -> br0", f"{p}E1b"))

    # Step 2: Tunnel to VPC
    c.append(step_num(f"{p}S2", 2, color, x=840, y=150))
    c.append(arrow(f"{p}E2", color, source=f"{p}300", target=f"{p}202",
        points=[(840, 205), (740, 205), (600, 205)]))
    c.append(elabel(f"{p}E2L", "br0 -> vxlan0 -> WG\n-> TGW -> VPC br0", f"{p}E2"))

    # Step 3: MARK 200
    c.append(step_num(f"{p}S3", 3, color, x=325, y=280))
    c.append(note(f"{p}N3",
        "<b>iptables mangle PREROUTING:</b>\n"
        "-i br0 ! -s .10.0/24 -d .10.0/24\n"
        "  -j MARK --set-mark 200\n\n"
        "src=1.1.1.1 NOT in .10.0/24 -> MATCH",
        x=320, y=290, w=220, h=85, color=color))

    # Step 4: Policy routing
    c.append(step_num(f"{p}S4", 4, color, x=325, y=390))
    c.append(note(f"{p}N4",
        "<b>Policy routing:</b>\n"
        "fwmark 200 -> table 200\n"
        "table 200: default via .20.1\n\n"
        "Exits via Subnet B GW (symmetric path)",
        x=320, y=400, w=220, h=80, color=color))

    # Step 5: Inter-subnet to VSI
    c.append(step_num(f"{p}S5", 5, color, x=70, y=245))
    c.append(arrow(f"{p}E5", color, source=f"{p}202", target=f"{p}200",
        points=[(290, 205)]))
    c.append(elabel(f"{p}E5L", "Subnet B GW ->\ninter-subnet -> .4", f"{p}E5"))

    c.append(note(f"{p}SUM",
        "<b>Key:</b> fwmark 200 distinguishes internet replies (non-.10.0/24 src) from VM replies (.10.0/24 src). "
        "Internet replies exit via Subnet B for symmetric TCP path. VM replies use /32 -> ens9.",
        x=50, y=500, w=620, h=50, color=color))
    return c


# ─── Flow 5: /32 Route Management ───

def flow5():
    p, color = "F5", "#7030A0"
    c = title(p, "Flow 5: Route Daemon -- /32 Route Management", color)

    # Simple horizontal flow
    c.append(cell(f"{p}HEAD",
        "Route daemon polls VPC API every 60s, maintains /32 routes for each VPC VSI on Subnet A",
        "text;html=1;strokeColor=none;fillColor=none;align=center;verticalAlign=middle;whiteSpace=wrap;fontSize=11;fontColor=#666666;fontStyle=2;",
        x=30, y=35, w=1000, h=25))

    # Step boxes in a clean horizontal flow
    c.append(step_num(f"{p}S1", 1, color, x=50, y=80))
    c.append(cell(f"{p}B1", "<b>Poll VPC API</b>\nGET /v1/instances\nfilter by Subnet A",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E3F2FD;strokeColor=#1565C0;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=90, y=75, w=160, h=60))

    c.append(step_num(f"{p}S2", 2, color, x=270, y=80))
    c.append(cell(f"{p}B2", "<b>Desired State</b>\nExtract VSI primary IPs\ne.g. [.4, .5]",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#F3E5F5;strokeColor=#7030A0;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=310, y=75, w=160, h=60))

    c.append(step_num(f"{p}S3", 3, color, x=490, y=80))
    c.append(cell(f"{p}B3", "<b>Current State</b>\nip route show\ngrep /32 dev ens9",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#F3E5F5;strokeColor=#7030A0;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=530, y=75, w=160, h=60))

    c.append(step_num(f"{p}S4a", "4a", "#2E7D32", x=730, y=70))
    c.append(cell(f"{p}B4a", "<b>Add Missing</b>\nip route replace\n  .X/32 dev ens9",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8F5E9;strokeColor=#2E7D32;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=770, y=65, w=155, h=55))

    c.append(step_num(f"{p}S4b", "4b", "#C62828", x=730, y=135))
    c.append(cell(f"{p}B4b", "<b>Remove Stale</b>\nip route del\n  .X/32 dev ens9",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#FFEBEE;strokeColor=#C62828;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=770, y=130, w=155, h=55))

    # Arrows
    c.append(cell(f"{p}A12", "", f"rounded=1;strokeColor={color};strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}B1", target=f"{p}B2"))
    c.append(cell(f"{p}A23", "", f"rounded=1;strokeColor={color};strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}B2", target=f"{p}B3"))
    c.append(cell(f"{p}A3a", "", "rounded=1;strokeColor=#2E7D32;strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}B3", target=f"{p}B4a"))
    c.append(elabel(f"{p}A3aL", "desired - current", f"{p}A3a"))
    c.append(cell(f"{p}A3b", "", "rounded=1;strokeColor=#C62828;strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}B3", target=f"{p}B4b"))
    c.append(elabel(f"{p}A3bL", "current - desired", f"{p}A3b"))

    # Routing table
    c.append(cell(f"{p}RT",
        "<b>Routing Table (L2 VPN VSI)</b>\n\n"
        ".4/32 dev ens9         <- route daemon\n"
        ".5/32 dev ens9         <- route daemon\n"
        ".10.0/24 dev br0       <- bridge setup\n"
        "default via .253 dev br0   <- bridge setup\n"
        "default via .20.1 table 200 <- policy routing",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#F5F5F5;strokeColor=#333333;fontSize=9;align=left;spacingLeft=8;verticalAlign=top;spacingTop=6;fontFamily=Courier New;",
        x=50, y=220, w=360, h=130))

    # Effects
    c.append(cell(f"{p}EFF",
        "<b>Why /32 Routes Matter</b>\n\n"
        "1. <b>Proxy ARP:</b> route to .4 via ens9, ARP arrives on br0\n"
        "   -> different interface -> proxy ARP responds\n\n"
        "2. <b>Reply routing:</b> .4/32 dev ens9 is more specific than\n"
        "   .10.0/24 dev br0 -> replies go br0 -> ens9 -> VPC fabric",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#FFF3E0;strokeColor=#E65100;fontSize=9;align=left;spacingLeft=8;verticalAlign=top;spacingTop=6;",
        x=450, y=220, w=360, h=120))

    # Auth
    c.append(cell(f"{p}AUTH",
        "Auth: VPC metadata service (trusted profile, no API key)",
        "text;html=1;strokeColor=none;fillColor=none;align=left;verticalAlign=middle;fontSize=8;fontColor=#999999;fontStyle=2;",
        x=50, y=360, w=400, h=20))

    return c


# ─── Flow 6: VNI IP Management ───

def flow6():
    p, color = "F6", "#7030A0"
    c = title(p, "Flow 6: Route Daemon -- VNI IP Auto-Management", color)

    c.append(cell(f"{p}HEAD",
        "Discovers VMware VM IPs from br0 neighbor table, reserves on VNI, adds TEE+DROP rules",
        "text;html=1;strokeColor=none;fillColor=none;align=center;verticalAlign=middle;whiteSpace=wrap;fontSize=11;fontColor=#666666;fontStyle=2;",
        x=30, y=35, w=1000, h=25))

    # ── Track A: Discovery ──
    c.append(cell(f"{p}TA", "<b>New VM Discovered</b>",
        "text;html=1;strokeColor=none;fillColor=none;align=left;verticalAlign=top;fontSize=12;fontStyle=1;fontColor=#2E7D32;",
        x=40, y=70, w=200, h=20))

    c.append(step_num(f"{p}S1", 1, "#2E7D32", x=50, y=100))
    c.append(cell(f"{p}D1", "<b>Discover</b>\nip neigh show dev br0\nFilter: REACHABLE/STALE\nExclude: .1, .253, .254, VSI IPs",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8F5E9;strokeColor=#2E7D32;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=90, y=95, w=200, h=75))

    c.append(step_num(f"{p}S2", 2, "#1565C0", x=310, y=100))
    c.append(cell(f"{p}D2", "<b>Reserve IP</b>\nPOST /subnets/{id}/reserved_ips\nname: l2ext-auto-50\naddress: .50",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E3F2FD;strokeColor=#1565C0;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=350, y=95, w=195, h=75))

    c.append(step_num(f"{p}S3", 3, "#1565C0", x=565, y=100))
    c.append(cell(f"{p}D3", "<b>Bind to VNI</b>\nPUT /virtual_network_interfaces\n  /{vni_id}/ips/{rip_id}\nFabric now proxy-ARPs for .50",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E3F2FD;strokeColor=#1565C0;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=605, y=95, w=210, h=75))

    c.append(step_num(f"{p}S4", 4, "#2E7D32", x=835, y=100))
    c.append(cell(f"{p}D4", "<b>Add TEE+DROP</b>\n-i ens9 -d .50 -j TEE --gw .253\n-i ens9 -d .50 -j DROP",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#E8F5E9;strokeColor=#2E7D32;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=875, y=95, w=195, h=60))

    # Arrows
    for src, tgt, eid in [("D1","D2","A12"),("D2","D3","A23"),("D3","D4","A34")]:
        c.append(cell(f"{p}{eid}", "", "rounded=1;strokeColor=#2E7D32;strokeWidth=2;endArrow=block;endFill=1;",
            vertex=False, edge=True, source=f"{p}{src}", target=f"{p}{tgt}"))

    # ── Track B: Stale Cleanup ──
    c.append(cell(f"{p}TB", "<b>VM Disappears</b>",
        "text;html=1;strokeColor=none;fillColor=none;align=left;verticalAlign=top;fontSize=12;fontStyle=1;fontColor=#C62828;",
        x=40, y=210, w=200, h=20))

    c.append(step_num(f"{p}S5", 5, "#C62828", x=50, y=240))
    c.append(cell(f"{p}C1", "<b>Stale Detection</b>\nIP absent from br0 neighbors\nCounter increments each 60s cycle",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#FFEBEE;strokeColor=#C62828;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=90, y=235, w=200, h=60))

    c.append(cell(f"{p}CTR", "1/5 -> 2/5 -> 3/5 -> 4/5 -> 5/5 -> CLEANUP",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#FFF3E0;strokeColor=#E65100;fontSize=9;fontFamily=Courier New;verticalAlign=middle;",
        x=310, y=240, w=300, h=30))

    c.append(step_num(f"{p}S6", 6, "#C62828", x=630, y=240))
    c.append(cell(f"{p}C2", "<b>Cleanup</b>\n1. Remove TEE+DROP rules\n2. Unbind from VNI\n3. Delete reserved IP\n4. Update state file",
        "rounded=1;whiteSpace=wrap;html=1;fillColor=#FFEBEE;strokeColor=#C62828;fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;",
        x=670, y=230, w=180, h=85))

    c.append(cell(f"{p}AC12", "", "rounded=1;strokeColor=#C62828;strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}C1", target=f"{p}CTR"))
    c.append(cell(f"{p}AC23", "", "rounded=1;strokeColor=#C62828;strokeWidth=2;endArrow=block;endFill=1;",
        vertex=False, edge=True, source=f"{p}CTR", target=f"{p}C2"))

    # Notes
    c.append(cell(f"{p}N1",
        "State file: /var/lib/l2ext/vmware-ips.state (atomic write, read at boot)\n"
        "VNI limit: 8 IPs/VNI (1 primary + 7 secondary) -- scale with additional VNIs\n"
        "Grace period: 5 cycles (5 min) prevents flapping during brief network interruptions",
        "text;html=1;strokeColor=none;fillColor=none;align=left;verticalAlign=top;whiteSpace=wrap;fontSize=9;fontColor=#666666;",
        x=50, y=340, w=800, h=50))

    return c


# ─── Flow 7: VM Migration ───

def flow7():
    p, color = "F7", "#b85450"
    c = title(p, "Flow 7: VM Migration (VMware -> VPC)", color)

    c.append(cell(f"{p}HEAD",
        "Migration of VM-A (.50) from VMware to native VPC VSI -- route daemon handles network transition automatically",
        "text;html=1;strokeColor=none;fillColor=none;align=center;verticalAlign=middle;whiteSpace=wrap;fontSize=11;fontColor=#666666;fontStyle=2;",
        x=30, y=35, w=1200, h=25))

    # Timeline phases as simple boxes
    phases = [
        ("BEF", 40,  "#E8F5E9", "#2E7D32", "<b>Before</b>\nVM-A active on VMware",
         "VNI reservation for .50\nTEE+DROP rules active\nbr0 neighbor: .50 REACHABLE"),
        ("DET1", 270, "#FFF3E0", "#E65100", "<b>Phase 1: Power Off</b>\nVM-A shut down",
         "MAC ages out of FDB\nNeighbor: REACHABLE -> FAILED\nStale counter starts"),
        ("DET2", 500, "#FFEBEE", "#C62828", "<b>Phase 2: Cleanup</b>\n~5 min (5 stale cycles)",
         "Remove TEE+DROP for .50\nUnbind .50 from VNI\nDelete reserved IP\nTraffic to .50 black-holed"),
        ("DET3", 730, "#E3F2FD", "#1565C0", "<b>Phase 3: Provision VSI</b>\nNew VSI on Subnet A",
         "VPC assigns .50 to native VNI\nFabric auto proxy-ARPs for .50\nNo tunnel needed"),
        ("DET4", 960, "#F3E5F5", "#7030A0", "<b>Phase 4: Route Daemon</b>\nDetects new VSI (~60s)",
         "ip route replace\n  .50/32 dev ens9\nEnables proxy ARP + return routing\nNo TEE+DROP needed"),
    ]

    for pid, x, fill, stroke, header, detail in phases:
        c.append(cell(f"{p}{pid}", header,
            f"rounded=1;whiteSpace=wrap;html=1;fillColor={fill};strokeColor={stroke};fontSize=10;verticalAlign=top;spacingTop=4;arcSize=8;fontStyle=0;",
            x=x, y=75, w=210, h=55))
        c.append(cell(f"{p}{pid}D", detail,
            f"rounded=1;whiteSpace=wrap;html=1;fillColor=#FFFFFF;strokeColor={stroke};fontSize=9;align=left;spacingLeft=6;verticalAlign=top;spacingTop=4;arcSize=8;",
            x=x, y=140, w=210, h=80))

    # Arrow connections
    for i, (src, tgt) in enumerate([("BEF","DET1"),("DET1","DET2"),("DET2","DET3"),("DET3","DET4")]):
        c.append(cell(f"{p}A{i}", "", f"rounded=1;strokeColor={color};strokeWidth=2;endArrow=block;endFill=1;",
            vertex=False, edge=True, source=f"{p}{src}", target=f"{p}{tgt}"))

    # After state
    c.append(cell(f"{p}AFT", "<b>After: Native VPC Traffic</b>",
        f"rounded=1;whiteSpace=wrap;html=1;fillColor=#E8F5E9;strokeColor=#2E7D32;fontSize=10;verticalAlign=top;spacingTop=4;arcSize=8;",
        x=40, y=250, w=1130, h=35))
    c.append(cell(f"{p}AFTD",
        "test-vsi-1 -> VPC fabric -> native VSI (.50)   |   No tunnel, no TEE+DROP   |   Latency: <0.5ms (was ~2-5ms via tunnel)",
        "text;html=1;strokeColor=none;fillColor=none;align=center;verticalAlign=middle;whiteSpace=wrap;fontSize=10;fontColor=#333333;",
        x=40, y=290, w=1130, h=25))

    # Note
    c.append(cell(f"{p}NOTE",
        "Wait for Phase 2 cleanup before provisioning VPC VSI (VNI reservation must be released first). "
        "Or manually remove via API. Other VMware VMs can still reach the migrated VSI via tunnel + proxy ARP.",
        "text;html=1;strokeColor=none;fillColor=none;align=left;verticalAlign=top;whiteSpace=wrap;fontSize=9;fontColor=#999999;fontStyle=2;",
        x=40, y=325, w=1000, h=30))

    return c


# ─── Assemble ───

def build_diagram(did, name, cells):
    lines = [
        f'  <diagram id="{did}" name="{esc(name)}">',
        '    <mxGraphModel dx="1426" dy="854" grid="1" gridSize="10" guides="1" tooltips="1" connect="1" arrows="1" fold="1" page="1" pageScale="1" pageWidth="1654" pageHeight="1169" math="0" shadow="0">',
        '      <root>',
        '        <mxCell id="0" />',
        '        <mxCell id="1" parent="0" />',
    ]
    lines += cells
    lines += ['      </root>', '    </mxGraphModel>', '  </diagram>']
    return "\n".join(lines)


def main():
    flows = [
        ("flow1-vpc-to-vmware", "Flow 1: VPC \u2192 VMware VM", flow1()),
        ("flow2-vmware-to-vpc", "Flow 2: VMware VM \u2192 VPC", flow2()),
        ("flow3-vpc-to-internet", "Flow 3: VPC \u2192 Internet", flow3()),
        ("flow4-internet-to-vpc", "Flow 4: Internet \u2192 VPC", flow4()),
        ("flow5-route-management", "Flow 5: /32 Route Management", flow5()),
        ("flow6-vni-management", "Flow 6: VNI IP Management", flow6()),
        ("flow7-vm-migration", "Flow 7: VM Migration", flow7()),
    ]
    for did, name, cells in flows:
        print(build_diagram(did, name, cells))


if __name__ == "__main__":
    main()
