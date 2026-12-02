---
title: BMP from bgp4rd and FRR to one station
tags: [bgp]
role: main
---
# bmp-lab

BMP (RFC 7854) with `r1`, a bgp4rd, the main router, and `r2`, FRR 10.7.1, the interop check. Both are monitored routers: each dials `m1`, a bgp4r-bmp station, and reports its peer `s1`, a bgp4r-sim, pre-policy and post-policy, and its Loc-RIB (RFC 9069). The two pre-policy reports must hold the same routes.

```
                    s1 (bgp4r-sim, AS 65004)
              10.0.14.2 eth1        eth2 10.0.24.2
                  /                        \
  10.0.14.1 eth1 r1 (bgp4rd, AS 65001)   r2 (FRR, AS 65002) eth1 10.0.24.1
  10.0.16.1 eth2  \                        / eth2 10.0.26.1
               10.0.16.2 eth1        eth2 10.0.26.2
                    m1 (bgp4r-bmp, the station)
```

bgp4r's `docs/design/bgp-operations.md` has the design, `docs/bmp.md` the station and BMP in bgp4rd, and `docs/daemon.md` each key.

It exercises:
- A BMP session from each router to `m1`, with `s1` up as the peer of each.
- `s1`'s routes in both pre-policy views, with the same attributes and AS_PATH. Only the next hop differs, since it is `s1`'s address on each link.
- A withdrawal, which both views follow.
- `s1` stopping both sessions: a Peer Down from each router, both with reason 4, and both views empty. Then a Peer Up from each, and the routes again. `r1` ends its dump with an End-of-RIB (RFC 7854 section 3.3).
- Each router's Loc-RIB peer, type 3, with its AS and router ID. Each Loc-RIB holds what the router's own table holds, its own route among them: `r1`'s `originate:` 10.1.0.0/24 and `r2`'s `network` 10.2.0.0/24.
- The post-policy views. `r1`'s is its pre-policy one, since nothing in bgp4rd changes a route from `s1` here. `r2`'s follows its route-map `FROM-S1`: 10.4.3.0/24 denied, MED 77 and community 65002:7 on the rest, in its Loc-RIB too.
- The withdrawal leaving `r1`'s three views, and `s1` going: `r1`'s Loc-RIB withdraws `s1`'s routes and keeps its own.

`gate.sh` checks all of it, and CI runs it (`.github/workflows/capture.yml`). The header of `bmp-lab.clab.yml` has the commands. The scenario is what routescope can drive today:

| Scenario | It shows |
| --- | --- |
| `sessions-up` | `s1`'s sessions up, and its routes on both routers |

routescope has no driver for a BMP station, so `m1` is a plain Linux node there; its JSON lines are its `docker logs`. routescope reading `bgp4r-bmp` as a source of routes is left for later (routescope `docs/design/bgp-operations-views.md`).

Measured on 2026-11-29, on bgp4r at ec147af, with FRR 10.7.1:
- The gate passed five runs in a row, 8 to 12 s each once the lab was up.
- **FRR 10.7.1 sends the AS_PATH as received**, `65004 65010`. FRR 10.5.1 put its own AS first (bgp4r `docs/bmp.md` section 6).
- FRR sends a Peer Up for its Loc-RIB, peer type 3, though only pre-policy is monitored. It holds no routes.
- FRR sent no End-of-RIB for `s1`, neither when `m1`'s session began nor after `s1` came back; it sent each route as `s1` sent it. bgp4rd sent one each time.
- bgp4rd sends each UPDATE as one Route Monitoring with all its prefixes; FRR sends one per prefix.
- Neither router's messages had a finding at `m1`.

Measured on 2026-12-02, with all three views monitored, on bgp4r master's image, with FRR 10.7.1:
- The gate passed five runs in a row, 9 to 10 s each once the lab was up, and once more on a fresh deployment.
- `r1`'s messages had no finding at `m1`. `r2`'s had one, `reserved_flags`: when `m1`'s session begins, FRR sends its own `network` in the Loc-RIB twice, the second time with Peer Flags 0x40, which RFC 9069 section 4.2 reserves.
- FRR sends no pre-policy withdrawal for 10.4.3.0/24, which `FROM-S1` denies: `m1`'s pre-policy view keeps it until `s1`'s Peer Down.
- When `s1` goes, FRR's Loc-RIB keeps `s1`'s routes, though its table drops them; `r1`'s withdraws them. The gate prints FRR's three, and checks `r1`'s.
