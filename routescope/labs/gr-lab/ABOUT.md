---
title: Graceful restart and LLGR with bgp4rd as the helper
tags: [bgp]
role: main
---
# gr-lab

Graceful restart (RFC 4724) and long-lived graceful restart (RFC 9494), with `r1`, a bgp4rd, as the helper. Two speakers restart: `r2`, FRR 10.7.1, the interop check, and `s1`, a bgp4r-sim, on a script. `r3`, a bgp4rd, reads `r1`, so a route `r1` keeps through a restart is a route `r3` is never told to drop.

```
r2 (FRR, AS 65002) eth1 10.0.12.2 ---- 10.0.12.1 eth1 r1 (bgp4rd, AS 65001) eth2 10.0.13.1 ---- 10.0.13.2 eth1 r3 (bgp4rd, AS 65003)
                                                  eth3 10.0.14.1
                                                       |
                                       10.0.14.2 eth1 s1 (bgp4r-sim, AS 65004)
```

Each of `r1`'s sessions carries one of P8's session protections: `r2` TCP MD5 (`password`) and GTSM (`ttl_security: 1`), `r3` TCP-AO (`tcp_ao`). bgp4r's `docs/design/bgp-operations.md` has the design, and `docs/daemon.md` each key.

It exercises:
- FRR's bgpd killed and started again by watchfrr. `r1` keeps `r2`'s route marked `stale: restart` while `r2` is away, and takes it fresh again at End-of-RIB. `r3` receives no update from `r1` the whole time.
- `s1` away past its Restart Time of 5 s, with the `llgr_long_restart` behaviour. `r1` keeps its route stale, then past the Restart Time as `long_lived` with LLGR_STALE, which `r3` reads as the community 65535:6, since `r3` lists LLGR (RFC 9494 section 4.3). `s1` comes back and the community goes.
- Route refresh both ways: FRR's `clear bgp soft in` answered by `r1` with BoRR, the routes and EoRR (RFC 7313), and `r1`'s `peer.refresh` reaching FRR.

`gate.sh` checks all of it, and CI runs it (`.github/workflows/capture.yml`). The header of `gr-lab.clab.yml` has the commands. The scenarios are what routescope can drive today:

| Scenario | It shows |
| --- | --- |
| `sessions-up` | every session up, and a route from `r2` and one from `s1` reaching `r3` |
| `frr-restart` | a pause in which a person kills `r2`'s bgpd, then `r3` still holding its route |
| `route-refresh` | a refresh each way, and every session staying up |

`s1`'s behaviours are not scenarios yet: routescope's `bgp:` step does not send bgp4r-sim's `behaviour` action, which bgp4r-sim has had since bgp4r's 2c. That comes with routescope's views of P8 (routescope `docs/design/bgp-operations-views.md`), as do conditions on the stale marks.

Measured on 2026-11-28, on bgp4r at 2ee5a68:
- FRR's restart: `r1` held `r2`'s route as `restart` for about 7 s, and `r3`'s count of updates from `r1` did not move.
- `s1`'s `llgr_long_restart` with `away: 12`: `r1` held the route as `restart` for 5 s, `long_lived` from 5.6 s, when it sent `r3` one update with 65535:6, and fresh at 12 s, with one more update.
- The gate passed five runs in a row, 38 s each.

**`r2` starts watchfrr itself**, with `--min-restart-interval 1 --max-restart-interval 5`. At watchfrr's defaults the wait between restarts grew to 150 s by the third kill (measured), so each gate after the first waited out `r1`'s stale timer. The image's `docker-start` ignores `watchfrr_options` in the daemons file, so the topology runs watchfrr with them.
