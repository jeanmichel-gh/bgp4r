---
title: L3VPN and the global table over SRv6, isis4r and bgp4rd
tags: [l3vpn, srv6, bgp, isis]
role: main
---
# srv6-l3vpn-ruby

BGP services over SRv6 (RFC 9252) with Ruby on both PEs. AS 65000 runs IS-IS level 2 with SRv6 on an IPv6 core: `pe1`, `p` and `pe2` are isis4r, each with a locator, `fc00:0:1::/48`, `fc00:0:3::/48` and `fc00:0:2::/48`. `pe1-bgp` and `pe2-bgp` are bgp4rd, each in its PE's namespace, peering over IPv6 between the loopbacks `2001:db8:ff::1` and `::2`. Each bgp4rd gives out its SIDs from its isisd's locator, read through isisd's socket.

VRF A joins `ce1a` and `ce2a`, VRF B joins `ce1b` and `ce2b`, on the same addresses, 192.168.1.0/24 and 2001:db8:1::/64 at pe1, 192.168.2.0/24 and 2001:db8:2::/64 at pe2. pe1's VRFs have one End.DT46 SID each, pe2's an End.DT4 and an End.DT6 each (`srv6: per_af`), so both forms run.

It shows:
- each PE's routes carrying its SID, transposed into the label (RFC 9252 section 4), and the other PE installing them as `encap seg6`
- ce1a reaching ce2a and ce1b reaching ce2b, IPv4 and IPv6, on the same addresses
- the global table (sections 5.3 and 5.4): each PE's 10.254.0.N and 2001:db8:fe::N, on its lo and not in IS-IS, reaching the other over its End.DT4 and End.DT6 on `gmain`, a VRF device on table 254
- `inj`, a bgp4r-sim, announcing VPN routes with a SID and then moving it (`srv6_sid_moves`): pe1 follows
- p's link to pe2 failing: the SIDs stop resolving, pe1 takes the routes out (`srv6_sid_unreachable`, section 5), and puts them back when the link returns

`scenarios/gate.yml` (`gate`) checks the sessions, a VPN route, the pings and the link failure. `gate.sh` checks the rest: every SID installed on both PEs, each VRF route toward the other's SID, the global table's routes, and inj's SID moving. README.md has the addresses and the commands.

Each PE's start command sets what bgp4rd leaves to the lab: `net.vrf.strict_mode` 1, `rp_filter` 0 (with 2, End.DT4 and End.DT46 drop the IPv4 packet they decapsulate), `sr0`, `ip sr tunsrc`, the VRF devices and `gmain`.

## On the map

The lab's `lab.yml` names `srv6-l3vpn-ruby.clab.yml` and asks for one box per router (`map_grouping: namespace`, routescope's `docs/map-layout.md`). So the map has eight boxes: `pe1` with `pe1-bgp`, `pe2` with `pe2-bgp`, then `p`, `inj`, `ce1a`, `ce1b`, `ce2a` and `ce2b`. Each node keeps its own actions in its box's menu.
