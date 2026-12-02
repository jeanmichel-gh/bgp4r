# srv6-l3vpn-frr

The interop lab of bgp4r `docs/design/srv6-services.md`: an L3VPN over
SRv6 (RFC 9252) with bgp4rd as one PE and FRR 10.7.1 as the other.
`ABOUT.md` is the short version.

```
  ce1a --+                                     +-- ce2a
         |  eth1                         eth1  |
         pe1 ----------- p ----------------- pe2
         |   isis4r + bgp4rd   FRR (IS-IS)   FRR   |
  ce1b --+   fc00:0:1::/48     fc00:0:3::/48  fc00:0:2::/48 +-- ce2b
```

| Node | Runs | Loopbacks | Addresses |
|---|---|---|---|
| `pe1` | isis4r; VRFs A (100) and B (200) | 10.255.0.1, 2001:db8:ff::1 | eth1 10.0.13.1/30, eth2 in A and eth3 in B 192.168.1.1/24 and 2001:db8:1::1/64 |
| `pe1-bgp` | bgp4rd, in pe1's namespace | | |
| `p` | FRR 10.7.1, IS-IS with SRv6 | 10.255.0.3, 2001:db8:ff::3 | eth1 10.0.13.2/30, eth2 10.0.23.2/30 |
| `pe2` | FRR 10.7.1: zebra, isisd, bgpd; VRFs A and B | 10.255.0.2, 2001:db8:ff::2 | eth1 10.0.23.1/30, eth2 in A and eth3 in B 192.168.2.1/24 and 2001:db8:2::1/64 |
| `ce1a`, `ce1b`, `ce2a`, `ce2b` | Linux | | as in srv6-l3vpn-ruby |

| VRF | RD at pe1, pe2 | Route Target | pe1's SID (bgp4rd) | pe2's SIDs (FRR) |
|---|---|---|---|---|
| A | 65000:11, 65000:21 | 65000:100 | fc00:0:1:e000:: End.DT46 | fc00:0:2:1:: End.DT46 |
| B | 65000:12, 65000:22 | 65000:200 | fc00:0:1:e001:: End.DT46 | fc00:0:2:2:: End.DT4, fc00:0:2:3:: End.DT6 |

Each sends its SIDs transposed: FRR's bgpd shows bgp4rd's as
`sid=fc00:0:1:: label=917504` (function 0xe000 at the top of the label)
and installs `fc00:0:1:e000::`; bgp4rd shows FRR's whole in `show.vrf`.

```
sudo containerlab deploy -t routescope/labs/srv6-l3vpn-frr/srv6-l3vpn-frr.clab.yml
LAB=srv6-l3vpn-frr routescope/labs/srv6-l3vpn-frr/gate.sh
docker exec clab-srv6-l3vpn-frr-pe2 vtysh -c 'show bgp ipv4 vpn'
docker exec clab-srv6-l3vpn-frr-pe1-bgp bgp4r-cli show.vrf
```

Measured on ospflab on 2026-12-02, from the branch of bgp4r pull request 7:
every check of `gate.sh` passed, 18.
