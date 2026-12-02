# srv6-l3vpn-ruby

BGP services over SRv6 (RFC 9252) with isis4r and bgp4rd as both PEs:
bgp4r `docs/design/srv6-services.md`, "The labs". `ABOUT.md` is the
short version, the one routescope shows.

```
                p (isis4r, fc00:0:3::/48)
               /                        \
  ce1a --+    / eth1                eth1 \    +-- ce2a
         |   /                            \   |
         pe1                                pe2
         |   isis4r + bgp4rd    isis4r + bgp4rd   |
  ce1b --+   fc00:0:1::/48      fc00:0:2::/48     +-- ce2b
         |
         inj (bgp4r-sim)
```

## The nodes

| Node | Runs | Loopbacks | Addresses |
|---|---|---|---|
| `pe1` | isis4r; makes VRFs A (100), B (200) and `gmain` (254) | 10.255.0.1, 2001:db8:ff::1; 10.254.0.1, 2001:db8:fe::1 | eth1 10.0.13.1/30, eth2 in A and eth3 in B 192.168.1.1/24 and 2001:db8:1::1/64, eth4 2001:db8:19::1/64 |
| `pe1-bgp` | bgp4rd, in pe1's namespace | | |
| `p` | isis4r | 10.255.0.3, 2001:db8:ff::3 | eth1 10.0.13.2/30, eth2 10.0.23.2/30 |
| `pe2` | isis4r; VRFs A, B and `gmain` | 10.255.0.2, 2001:db8:ff::2; 10.254.0.2, 2001:db8:fe::2 | eth1 10.0.23.1/30, eth2 in A and eth3 in B 192.168.2.1/24 and 2001:db8:2::1/64 |
| `pe2-bgp` | bgp4rd, in pe2's namespace | | |
| `inj` | bgp4r-sim, iBGP to pe1 | | eth1 2001:db8:19::2/64 |
| `ce1a`, `ce1b` | Linux | | eth1 192.168.1.2/24, 2001:db8:1::2/64 |
| `ce2a`, `ce2b` | Linux | | eth1 192.168.2.2/24, 2001:db8:2::2/64 |

| VRF | RD at pe1, pe2 | Route Target | pe1's SID | pe2's SIDs |
|---|---|---|---|---|
| A | 65000:11, 65000:21 | 65000:100 | fc00:0:1:e000:: End.DT46 | fc00:0:2:e000:: End.DT4, fc00:0:2:e001:: End.DT6 |
| B | 65000:12, 65000:22 | 65000:200 | fc00:0:1:e001:: End.DT46 | fc00:0:2:e002:: End.DT4, fc00:0:2:e003:: End.DT6 |
| global | | | fc00:0:1:e002:: End.DT4, fc00:0:1:e003:: End.DT6 | fc00:0:2:e004:: End.DT4, fc00:0:2:e005:: End.DT6 |

The functions start at 0xe000 (`srv6: functions`), in VRF order, then
the global ones; isisd's own SIDs are functions 0, 1 and 2 up.

## Running it

```
docker build -t isis4r --build-context datalink-socket=../datalink-socket --build-context bfd4r=../bfd4r .   # in isis
docker build --target lab-node --build-context bfd4r=../bfd4r -t bgp4r-lab:latest .                  # here
sudo containerlab deploy -t routescope/labs/srv6-l3vpn-ruby/srv6-l3vpn-ruby.clab.yml
LAB=srv6-l3vpn-ruby routescope/labs/srv6-l3vpn-ruby/gate.sh
```

Commands to read it by hand:

```
docker exec clab-srv6-l3vpn-ruby-pe1-bgp bgp4r-cli show.srv6_sids
docker exec clab-srv6-l3vpn-ruby-pe1-bgp bgp4r-cli show.vrf
docker exec clab-srv6-l3vpn-ruby-pe1 ip route show vrf A
docker exec clab-srv6-l3vpn-ruby-pe2 ip -6 route show proto bgp
docker exec clab-srv6-l3vpn-ruby-ce1a ping -c 2 192.168.2.2
```

Measured on ospflab on 2026-12-02, from the branch of bgp4r pull request 7:
every check of `gate.sh` passed, 29.
