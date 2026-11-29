---
title: BMP from bgp4rd and FRR to one station
tags: [bgp]
role: main
---
# bmp-lab

BMP (RFC 7854) with `r1`, a bgp4rd, the main router, and `r2`, FRR 10.7.1, the interop check. Both are monitored routers: each dials `m1`, a bgp4r-bmp station, and reports its peer `s1`, a bgp4r-sim, pre-policy. The two reports must hold the same routes.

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
