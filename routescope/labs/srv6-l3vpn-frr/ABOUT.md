---
title: L3VPN over SRv6 between bgp4rd and FRR
tags: [l3vpn, srv6, bgp, isis]
role: test
---
# srv6-l3vpn-frr

The interop check of BGP services over SRv6 (RFC 9252): `pe1` is isis4r and `pe1-bgp` bgp4rd in its namespace, `p` and `pe2` are FRR 10.7.1. IS-IS level 2 with SRv6 runs between isis4r and FRR, and pe1's bgp4rd and pe2's bgpd exchange VPN-IPv4 and VPN-IPv6 routes over IPv6 between their loopbacks.

VRF A joins `ce1a` and `ce2a`, VRF B joins `ce1b` and `ce2b`, on the same addresses. pe1's SIDs are bgp4rd's, End.DT46 per VRF from its isisd's locator `fc00:0:1::/48`. pe2's are FRR's: End.DT46 in VRF A (`sid vpn per-vrf export auto`), End.DT4 and End.DT6 in VRF B (`sid vpn export auto`).

It shows:
- bgp4rd putting FRR's transposed SIDs back together and installing them
- FRR reading bgp4rd's: the SID with the function zeroed and the function in the label, put back together in its kernel
- the sites reaching each other across the two, VRF A in both families and VRF B in IPv4

`scenarios/gate.yml` (`gate`) checks the session, a VPN route and the pings; `gate.sh` checks what each router reads of the other's SIDs. FRR's End.DT6 is the legacy `table` form, which loses IPv6 to the far PE's own VRF address (bgp4r's spec, "Measured"), so VRF B is not pinged in IPv6 by the scenario; the gate pings both. No global table here: FRR's zebra failed to install its own End.DT4 for the default VRF in that measurement.

pe2 sets `net.vrf.strict_mode` before making its VRFs: zebra installs a VRF's SIDs the moment the VRF appears, and one refused for strict mode is not tried again.

## On the map

The lab's `lab.yml` names `srv6-l3vpn-frr.clab.yml` and asks for one box per router (`map_grouping: namespace`, routescope's `docs/map-layout.md`). So the map has seven boxes: `pe1` with `pe1-bgp`, then `p`, `pe2`, `ce1a`, `ce1b`, `ce2a` and `ce2b`. Each node keeps its own actions in its box's menu.
