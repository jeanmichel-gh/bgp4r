---
title: bgp4rd fed by injectors, beside FRR, BIRD and GoBGP
tags: [bgp]
role: main
---
# bgp4r-lab

Seven nodes and four BGP implementations. Two bgp4r injectors, `inj1` and `inj2`, both in AS 65010, feed `rtr`, a `bgp4rd` router in AS 65000. `rtr` passes its best paths to an FRR and BIRD AS, 65001, and to a GoBGP of its own, `g1` in AS 65002.

The injectors start silent. Every route in the lab comes from a scenario, so what you see is what a scenario put there.

It exercises:
- seven sessions across bgp4r, FRR, BIRD and GoBGP: four eBGP, and an iBGP full mesh of `r1`, `r2` and `r3`
- a prefix injected on command crossing `rtr` to FRR, BIRD and GoBGP, with `rtr`'s AS prepended and `rtr` as the next hop
- one UPDATE out of `rtr` read by FRR and by GoBGP at once
- `rtr`'s decision process saying why a path won, down to the MED step, and one action flipping the winner
- a withdrawal reaching BIRD at the far end of the chain
- a standard, an extended and a large community crossing intact
- a session flap counted, and every speaker done with its work afterwards
- a malformed UPDATE that does not cost the session (RFC 7606)
- traffic forwarded from every router's loopback to every other's, by the routes BGP installed

The eight scenarios in `scenarios/` drive these, and each opens by waiting for the sessions. Seven check one point each. Run them on a freshly started lab: most expect their prefixes absent at the start, so a second run fails there. The eighth, `walkthrough.yml`, is the teaching walkthrough below; it and `malformed-update.yml` clean up after themselves and run again on the same lab. README.md has the addressing, the images and the commands to read each router by hand.

## Forwarding

The lab forwards. Each router has a loopback, and each advertises it in BGP:

| router | loopback |
|---|---|
| `rtr` | 10.255.0.1, in its own 10.255.0.0/24 |
| `r1` | 10.255.1.1 |
| `r2` | 10.255.1.2 |
| `r3` | 10.255.1.3 |

From a router's terminal, a ping reaches any other loopback, such as `ping -c 3 10.255.1.3` from `rtr`. Each router programs its kernel differently, and the README's kernel table says how: `rtr`'s bgp4rd writes table 100, which an `ip rule` looks up before the main table; FRR on `r1` and `r2`, and BIRD on `r3`, write the main table and send from their loopbacks.

Three things do not forward, by design:

- `g1` (GoBGP) holds its routes in BGP only and writes no kernel table, so it reaches nothing past its own link. Its image has no `ping`.
- `inj1` and `inj2` are injectors. A prefix a scenario injects, such as 10.6.0.0/24, is a route with no host behind it, so a ping to it is not answered.
- There is no IGP. Links are reached from the routers next to them; loopbacks are what to ping across the lab.

## Taking a link down

Take `r1`'s eth3 down from the map, and the two ends see it differently. BIRD on `r3` watches the link: its session to `r1` drops at once. FRR on `r1` does not, for an iBGP session: it keeps the session, and `r3`'s loopback, until its hold timer runs out, 30 s, then withdraws 10.255.1.3/32 toward `rtr`. Meanwhile `r1` sends what it has for 10.255.1.3 out of eth0, the management network, along its default route, since nothing else reaches it: this lab has no IGP.

Bring the link back up, and the session is Established again 3 to 4 s later, and 10.255.1.3/32 is advertised again. Measured on 2026-12-12: 3.0 to 3.5 s, twice on `r1`'s eth3 and once on `r2`'s eth2.

Those seconds are set in `r3/bird.conf`, with `error wait time 1,5`. BIRD's default holds a peer in Idle for 60 s after an error, and longer when errors repeat: a guard against a flapping peer, which a lab whose links are taken down on purpose does not want. With the default, the session stayed down about 50 s after the link came back.


## Walkthrough

A teaching walkthrough of `rtr`'s best path and the reason it gives. What it shows was read from the lab on ospflab, 2026-12-09.

### For a viewer

The lab is already running, and nothing has been injected. You can look at every pane; you cannot change the lab.

1. **The map.** Seven nodes. `inj1` and `inj2` (bgp4r-sim, AS 65010) on one side of `rtr` (bgp4rd, AS 65000). `r1`, `r2` and `r3` (FRR, FRR and BIRD, AS 65001) and `g1` (GoBGP, AS 65002) on the other.
2. **BGP · Peers**, from the BGP group of the top bar. Seven sessions, all Established: four eBGP from `rtr`, and the iBGP mesh of `r1`, `r2` and `r3`. On the `rtr` to `r1` row, `rtr` received 4 prefixes and sent 1.
3. **BGP · RIB.** Four prefixes, each held by `rtr`, `r1`, `r2`, `r3` and `g1`. 10.255.0.0/24 is `rtr`'s own. On `r1`, `r2` and `r3` its AS_PATH is 65000 and its next hop 10.0.20.1, `rtr`'s address on the `r1` link. On `g1` the next hop is 10.0.21.1, `rtr`'s address on that link: a next hop is set per session. 10.255.1.1/32, 10.255.1.2/32 and 10.255.1.3/32 are `r1`'s, `r2`'s and `r3`'s loopbacks. `g1` has them with AS_PATH 65000 65001: `rtr` passes routes from one neighbour to the next.
4. **Click `rtr`'s cell on 10.255.0.0/24.** Best path opens for `rtr`. It holds two paths. Its own wins: "best path, the only usable path". The other came back from `r1` with AS_PATH 65001 65000, and lost at `as_loop`: "our own AS is in the AS_PATH". bgp4rd gives the reason for every path, winner and losers.
5. **Click `r1`'s cell on the same prefix.** FRR gives one reason, for the winner only: "First path received". BIRD, on `r3`, gives the paths and the winner, and no reason.
6. **Back in BGP · Peers, on the `rtr` to `r1` row,** press Out on `rtr`'s end: one route, 10.255.0.0/24. Press Out on `r1`'s end: four routes, `rtr`'s own among them. bgp4rd does not send a route back to the peer it came from; FRR does, and `rtr` drops it on receipt, as step 4 showed.
7. **Inspect `rtr`**, from its menu on the map. BGP routes has the same four prefixes. BGP FIB has three installed in the kernel's table 100, all through `r1` at 10.0.20.2. Its own prefix is skipped: "originated".
8. **Events, and the Timeline.** `rtr`'s sessions going from Idle to Established at the start, and End-of-RIB from `r1`.

Every other route in this lab comes from a scenario. An operator runs them; the next part is theirs.

### For an operator

Open the Scenarios pane, pick `walkthrough`, and run it. It stops at eight pauses. Each says which pane, node and row to look at, and gives commands to paste in a node's terminal. Press Resume to go on. Without the pauses it takes 7 to 15 seconds.

It uses 10.6.0.0/24, which no other scenario uses:

1. The lab at rest, as the viewer's steps 2 to 4 above.
2. `inj1` sends 10.6.0.0/24 with MED 100. It reaches every router: AS_PATH 65010 on `rtr`, 65000 65010 past it, and no MED past `rtr`.
3. `inj2` sends it with MED 200. Both paths have AS_PATH 65010, so MED decides: `inj1`'s wins "at the med step", and `inj2`'s loses with "higher MED from the same neighbouring AS".
4. `inj1`'s MED goes to 300. `inj2`'s path wins, still at the med step. `r1`, `r2`, `r3` and `g1` see no change.
5. `inj2`'s AS_PATH becomes 65010 65020. `inj1`'s path wins back at `as_path_length`, though its MED is the higher: AS_PATH length comes first.
6. `inj1` withdraws. `inj2`'s path is the only one, and the far end now sees AS_PATH 65000 65010 65020.
7. `inj2` withdraws. The prefix is gone everywhere, BIRD included, and the sessions stayed up.

The scenario checks each step, so a run fails if a router does something else.
