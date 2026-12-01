---
title: Graceful restart and LLGR with bgp4rd as the helper
tags: [bgp]
role: main
---
# gr-lab

Graceful restart (RFC 4724) and long-lived graceful restart (RFC 9494), with `r1`, a bgp4rd, as the helper. Two speakers restart: `r2`, FRR 10.7.1, the interop check, and `s1`, a bgp4r-sim, on a script. `r3`, a bgp4rd, reads `r1`, so a route `r1` keeps through a restart is a route `r3` is never told to drop. `s1` also dials `r2`, multihop through `r1`, so FRR is a helper too.

```
r2 (FRR, AS 65002) eth1 10.0.12.2 ---- 10.0.12.1 eth1 r1 (bgp4rd, AS 65001) eth2 10.0.13.1 ---- 10.0.13.2 eth1 r3 (bgp4rd, AS 65003)
                                                  eth3 10.0.14.1
                                                       |
                                       10.0.14.2 eth1 s1 (bgp4r-sim, AS 65004)

s1 10.0.14.2 to r2 10.0.12.2: a second session of s1's, multihop through r1
```

`r2` takes only 10.5.0.0/24 from `s1`, and sends `r1` only its own route, so `r1`'s sessions carry what they would without `s1`'s second session.

Each of `r1`'s sessions carries one of P8's session protections: `r2` TCP MD5 (`password`) and GTSM (`ttl_security: 1`), `r3` TCP-AO (`tcp_ao`). bgp4r's `docs/design/bgp-operations.md` has the design, and `docs/daemon.md` each key.

It exercises:
- FRR's bgpd killed and started again by watchfrr. `r1` keeps `r2`'s route marked `stale: restart` while `r2` is away, and takes it fresh again at End-of-RIB. `r3` receives no update from `r1` the whole time.
- `s1` away past its Restart Time of 5 s, with the `llgr_long_restart` behaviour. `r1` keeps its route stale, then past the Restart Time as `long_lived` with LLGR_STALE, which `r3` reads as the community 65535:6, since `r3` lists LLGR (RFC 9494 section 4.3). `s1` comes back and the community goes.
- Route refresh both ways: FRR's `clear bgp soft in` answered by `r1` with BoRR, the routes and EoRR (RFC 7313), and `r1`'s `peer.refresh` reaching FRR.
- FRR as the LLGR helper: `s1` away from `r2` past its Restart Time. `r2` keeps 10.5.0.0/24 stale with LLGR_STALE, counting down its seconds left, and takes it fresh when `s1` is back.

`gate.sh` checks all of it, and CI runs it (`.github/workflows/capture.yml`). The header of `gr-lab.clab.yml` has the commands. The scenarios are what routescope can drive today:

| Scenario | It shows |
| --- | --- |
| `sessions-up` | every session up with its protection and graceful restart, and a route from `r2` and one from `s1` reaching `r3` |
| `frr-restart` | a pause in which a person kills `r2`'s bgpd, then `r3` still holding its route and `r1` helping `r2` again |
| `route-refresh` | a refresh each way, and every session staying up |
| `s1-restart` | `s1` away for 3 s: `r1` says `restarting` and keeps its route stale, fresh again at End-of-RIB |
| `s1-long-lived` | `s1` away for 15 s: `r1` says `long_lived` and keeps its route with LLGR_STALE, which `r3` and `r2` receive |
| `frr-long-lived` | `s1` away from `r2` for 20 s: FRR keeps 10.5.0.0/24 long-lived with LLGR_STALE |
| `tcp-ao` | `r1` to `r3` signed with TCP-AO: both kernels count good segments and drop none |

They use routescope's views of P8 (routescope `docs/design/bgp-operations-views.md`): the `gr`, `auth` and `ttl_security` keys of `bgp_session`, `bgp_stale`, `stale` and `llgr_stale` on `bgp_prefix`, `tcp_drops`, and the `bgp: behaviour` step.

Measured on 2026-11-28, on bgp4r at 2ee5a68:
- FRR's restart: `r1` held `r2`'s route as `restart` for about 7 s, and `r3`'s count of updates from `r1` did not move.
- `s1`'s `llgr_long_restart` with `away: 12`: `r1` held the route as `restart` for 5 s, `long_lived` from 5.6 s, when it sent `r3` one update with 65535:6, and fresh at 12 s, with one more update.
- The gate passed five runs in a row, 38 s each.

Measured on 2026-12-01, on bgp4r at 6cfd3c2, through routescope at 4996fa0: every scenario passed, `frr-restart` with its pause resumed by hand. In `frr-long-lived`, `r2` marked the route `long_lived` 5.1 s after `s1` left, said `active` and `long_lived` on its peer row, and had it fresh 0.1 s after `s1` was back at 20.7 s. The gate passed.

**`r2` starts watchfrr itself**, with `--min-restart-interval 1 --max-restart-interval 5`. At watchfrr's defaults the wait between restarts grew to 150 s by the third kill (measured), so each gate after the first waited out `r1`'s stale timer. The image's `docker-start` ignores `watchfrr_options` in the daemons file, so the topology runs watchfrr with them.
