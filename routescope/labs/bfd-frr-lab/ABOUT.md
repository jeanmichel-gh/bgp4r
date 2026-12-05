---
title: bgp4rd and FRR with BFD, the interop check
tags: [bgp, bfd]
role: interop
---
# bfd-frr-lab

The interop check of bgp4rd's `bfd: true`. `bgp`, a `bgp4rd` in AS 65001 with `bfdd4r` beside it, peers eBGP with `frr`, FRR 10.2.1 in AS 65002 with `bfdd`, over one link, and each end runs a BFD session to the other.

```
bgp (AS 65001) eth1 10.0.12.1 ---- 10.0.12.2 eth1 frr (AS 65002)
```

It exercises:
- a BFD session between bfdd4r and FRR's bfdd, Up on both ends, beside an Established BGP session
- the link losing every packet, and bgp4rd resetting the BGP session in under a second with a NOTIFICATION Cease 6/10, BFD Down (RFC 9384), where the 9 second hold time would take nine
- the link coming back, and BFD and BGP coming back on their own

In RouteScope, open **Scenarios** and run **BFD detects silent loss and BGP recovers** on a healthy lab. The run checks both routers, drops all packets on the link while keeping carrier, clears the loss, and checks recovery. The report's timings are observations from RouteScope polling. Use the lab gate for the reset latency and BGP notification code.

Then run **Carrier loss and recovery**. Open **Compare runs** to align the latest recordings at the fault and see daemon events and polling observations side by side. This time the interface goes down and the peer loses carrier. Both experiments verify BFD and BGP recover after the fault is removed.

RouteScope checks both BFD and BGP sessions before enabling Run. Choose **Run guided** to pause before the fault and after recovery, or **Run** to continue through both checkpoints automatically.

`gate.sh` is the check, and CI runs it (`.github/workflows/capture.yml`). The header of `bfd-frr-lab.clab.yml` has the commands.

Measured on 2026-11-21: the reset came 0.68 to 0.90 s after the loss began, which is the 900 ms Detection Time of 300 ms and a multiplier of 3, and 2 to 7 ms after bfdd4r's own `up -> down`, which is all bgp4rd adds. The gate checks both. A CI runner first read 1.003 s, when the clock started before two `sudo nsenter` spawns rather than once FRR's end was losing packets.

One thing FRR 10.2.1 does that is not a fault here: the first time BGP comes up after a deploy, FRR recreates its own BFD session, signals Down, and resets BGP with a 6/10 of its own. bgp4rd does nothing, since its session is not Established yet, and both come back within two seconds. A later reset of the BGP session does not do it again.
