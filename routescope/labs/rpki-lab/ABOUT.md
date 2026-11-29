---
title: Route origin validation with bgp4rd and FRR
tags: [bgp]
role: main
---
# rpki-lab

Route origin validation (RFC 6811) with `r1`, a bgp4rd, the main router, and `r2`, FRR 10.7.1, the interop check. Both take their VRPs over RTR (RFC 8210) from `c1`, a bgp4r-rtr. `s1`, a bgp4r-sim, announces three prefixes to both, and the two routers must give each the same state.

```
                    s1 (bgp4r-sim, AS 65004)
              10.0.14.2 eth1        eth2 10.0.24.2
                  /                        \
  10.0.14.1 eth1 r1 (bgp4rd, AS 65001)   r2 (FRR, AS 65002) eth1 10.0.24.1
  10.0.15.1 eth2  \                        / eth2 10.0.25.1
               10.0.15.2 eth1        eth2 10.0.25.2
                    c1 (bgp4r-rtr, the RTR cache)
```

`c1`'s table, `c1/rtr.yml`, gives `s1`'s prefixes their states:

| Prefix | VRP | State |
| --- | --- | --- |
| 10.1.0.0/24 | 10.1.0.0/24, AS 65004 | Valid: the VRP Matches `s1`'s AS |
| 10.2.0.0/24 | 10.2.0.0/24, AS 65099 | Invalid: Covered, and no VRP Matches |
| 10.3.0.0/24 | none | NotFound |

Neither router rejects an Invalid route (`invalid: accept` on `r1`, no route-map on `r2`), so both hold all three and differ, if at all, only in the state. bgp4r's `docs/design/bgp-operations.md` has the design, `docs/rpki.md` the cache and the client, and `docs/daemon.md` each key.

It exercises:
- Both routers synchronised with `c1`, three VRPs each.
- The three states, the same on `r1` (`validation` on `show.routes`) and `r2` (`rpkiValidationState`).
- A VRP change through `c1`'s HTTP API, which both routers follow (RFC 6811 section 4): 10.1.0.0/24 loses its VRP and is NotFound, 10.2.0.0/24 gains one for AS 65004 and is Valid, 10.3.0.0/24 gains one for AS 65099 and is Invalid. Then the file's table again, and the first states.

`gate.sh` checks all of it, and CI runs it (`.github/workflows/capture.yml`). The header of `rpki-lab.clab.yml` has the commands. The scenario is what routescope can drive today:

| Scenario | It shows |
| --- | --- |
| `sessions-up` | `s1`'s sessions up, and its three prefixes on both routers |

routescope has no condition on a route's validation, and no step that changes `c1`'s table: both come with routescope's views of P8 (routescope `docs/design/bgp-operations-views.md`). `c1` is a plain Linux node in routescope, which has no driver for an RTR cache.

Measured on 2026-11-29, on bgp4r at ec147af: the gate passed five runs in a row, 2 to 6 s each once the lab was up.

**`c1` sends a Serial Notify at most once a second** (`notify_every: 1`), where RFC 8210 section 8.2 says at most once a minute; its log says so. The gate changes the table twice in a few seconds and should not wait a minute for the second.
