---
title: Route origin validation and BMP on bgp4rd and FRR
tags: [bgp]
role: main
---
# rpki-bmp-lab

Two BGP operations on `r1`, a bgp4rd, the main router, and `r2`, FRR 10.7.1, the interop check.

- **Route origin validation** (RFC 6811). Both take their VRPs over RTR (RFC 8210) from `c1`, a bgp4r-rtr.
- **BMP** (RFC 7854). Both are monitored routers: each dials `m1`, a bgp4r-bmp station, and reports its peer `s1` pre-policy and post-policy, and its Loc-RIB (RFC 9069).

`s1`, a bgp4r-sim, announces the same routes to both, and starts silent.

```
                    s1 (bgp4r-sim, AS 65004)
              10.0.14.2 eth1        eth2 10.0.24.2
                  /                        \
  10.0.14.1 eth1 r1 (bgp4rd, AS 65001)   r2 (FRR 10.7.1, AS 65002) eth1 10.0.24.1
                 | \                      / |
            eth2 |  \ eth3          eth3 /  | eth2
                 |   \                  /   |
                 |    `--- m1 --------'    |      m1 (bgp4r-bmp, the station)
                 `-------- c1 -------------'      c1 (bgp4r-rtr, the RTR cache)
```

bgp4r's `docs/design/bgp-operations.md` has the design, `docs/rpki.md` the cache and its client, `docs/bmp.md` the station and BMP in bgp4rd, and `docs/daemon.md` each key.

## Route origin validation

`c1`'s table, `c1/rtr.yml`, gives `s1`'s prefixes their states:

| Prefix | VRP | State |
| --- | --- | --- |
| 10.1.0.0/24 | 10.1.0.0/24, AS 65004 | Valid: the VRP Matches `s1`'s AS |
| 10.2.0.0/24 | 10.2.0.0/24, AS 65099 | Invalid: Covered, and no VRP Matches |
| 10.3.0.0/24 | none | NotFound |

Neither router rejects an Invalid route (`invalid: accept` on `r1`, no route-map on the state on `r2`), so both hold all three and differ, if at all, only in the state.

It exercises:
- Both routers synchronised with `c1`, three VRPs each.
- The three states, the same on `r1` (`validation` on `show.routes`) and `r2` (`rpkiValidationState`).
- A VRP change through `c1`'s HTTP API, which both routers follow (RFC 6811 section 4): 10.1.0.0/24 loses its VRP and is NotFound, 10.2.0.0/24 gains one for AS 65004 and is Valid, 10.3.0.0/24 gains one for AS 65099 and is Invalid. Then the file's table again, and the first states.

**`c1` sends a Serial Notify at most once a second** (`notify_every: 1`), where RFC 8210 section 8.2 says at most once a minute; its log says so. The gate changes the table twice in a few seconds and should not wait a minute for the second.

## BMP

It exercises:
- A BMP session from each router to `m1`, with `s1` up as the peer of each.
- `s1`'s routes in both pre-policy views, with the same attributes and AS_PATH. Only the next hop differs, since it is `s1`'s address on each link.
- A withdrawal, which both views follow.
- `s1` stopping both sessions: a Peer Down from each router, both with reason 4, and both views empty. Then a Peer Up from each, and the routes again. `r1` ends its dump with an End-of-RIB (RFC 7854 section 3.3).
- Each router's Loc-RIB peer, type 3, with its AS and router ID. Each Loc-RIB holds what the router's own table holds, its own route among them: `r1`'s `originate:` 10.5.1.0/24 and `r2`'s `network` 10.5.2.0/24.
- The post-policy views. `r1`'s is its pre-policy one, since nothing in bgp4rd changes a route from `s1` here. `r2`'s follows its route-map `FROM-S1`: 10.4.3.0/24 denied, MED 77 and community 65002:7 on the rest, in its Loc-RIB too.
- The withdrawal leaving `r1`'s three views, and `s1` going: `r1`'s Loc-RIB withdraws `s1`'s routes and keeps its own.

What FRR 10.7.1 sends, measured on 2026-11-29 and 2026-12-02, is in bgp4r's `docs/bmp.md` section 6.

## Scenarios

| Scenario | It shows |
| --- | --- |
| `origin-validation` | both routers synchronised with `c1`, and the three states, the same on both |
| `bmp-station` | both routers' BMP sessions to `m1` up, and `s1`'s routes on both |

`gate.sh` checks everything above, and CI runs it (`.github/workflows/capture.yml`). The header of `rpki-bmp-lab.clab.yml` has the commands. In routescope, `c1` and `m1` are plain Linux nodes: it reads each router's side, and has no driver for an RTR cache or a BMP station. No scenario step changes `c1`'s table, so that part is the gate's alone.

Measured on 2026-12-24 on ospflab, on bgp4r at e7537fd: the gate passed twice in a row, 52 checks each, and `origin-validation` and `bmp-station` passed twice each through routescope.
