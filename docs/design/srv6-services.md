# BGP services over SRv6 in bgp4rd

Status: approved by the owner, 2026-12-01 ("approve the SRv6 services
spec, bgp4r #434"). The owner gave no separate answers, so each of the
eight questions at the end takes its recommended answer, as the default
taken at approval. The owner may change any of them before the pull
request that builds it. All seven pull requests are built: 1 (#435),
2 (#437), 3 (#438), 4 to 6 (#443) and 7 (#444). Each has an "As built"
note under "Pull requests" saying how it differs from the design.

This is P6's BGP half in routescope's `docs/protocol-coverage.md`: "IS-IS
SRv6 locators and SIDs, BGP services over SRv6". The IS-IS half is isis
`docs/design/srv6.md` (isis #135, approved 2026-11-25), whose steps 1 to
7 are built on isis master (`d663c4a`, read 2026-12-01). Its section
"The BGP half: RFC 9252 in bgp4rd" says what this spec starts from and
names its first question: who owns the locator.

bgp4rd is already an L3VPN PE over MPLS and GRE (`docs/design/l3vpn-pe.md`,
built) and an EVPN PE over VXLAN and MPLS (`docs/design/evpn.md`,
`docs/design/evpn-mpls.md`, built). This adds a third transport for the
same VPN routes, SRv6, and the global table over SRv6.

RFC 9252 was read in full (rfc-editor.org text, fetched 2026-12-01), with
RFC 8986's behaviour registry (section 10.2.2). Every section cited below
was read there. What the kernel, FRR 10.7.1 and GoBGP do was measured on
ospflab on 2026-12-01; the commands and output are in "Measured".

## The problem

A PE over MPLS tells the far PE a label: "send this VPN's packets to me
with label 24001 under the transport label". Over SRv6 the label is
replaced by an IPv6 address, the **service SID**: the far PE puts the
customer packet in an outer IPv6 header whose destination is that SID,
the core routes it like any IPv6 packet to the egress PE's locator, and
the egress PE's kernel decapsulates it and looks the inner packet up in
the VRF the SID names (RFC 9252 section 1).

```
                 AS 65000, IS-IS L2, IPv6 core with SRv6 locators
  ce1 ---- pe1 ------------------ p ------------------ pe2 ---- ce2
           isis4r + bgp4rd        isis4r               isis4r + bgp4rd
           locator fc00:0:1::/48                       locator fc00:0:2::/48
           VRF A: End.DT46 fc00:0:1:e000::             VRF A: End.DT46 fc00:0:2:e000::
             \______ iBGP VPNv4 + VPNv6, Prefix-SID TLV 5 ______/

  ce1 -> pe1: 192.168.2.2
  pe1 -> p:   IPv6 fc00:12::1 > fc00:0:2:e000:: [ IPv4 192.168.1.2 > 192.168.2.2 ]
  pe2:        End.DT46 fc00:0:2:e000:: pops the outer header, looks up VRF A
```

bgp4rd has to:

1. read and write the SRv6 L3 Service TLV of the Prefix-SID attribute,
   with its SID Information sub-TLV and SID Structure sub-sub-TLV
   (RFC 9252 sections 2, 3.1 and 3.2.1), and the transposition scheme
   (section 4);
2. get a locator and allocate service SIDs from it, one per VRF;
3. install each of its SIDs as a `seg6local` route (End.DT4, End.DT6,
   End.DT46);
4. send its VRF routes with the SID, an IPv6 next hop and the label
   field as section 5 says;
5. install a received VPN route in its VRF as `encap seg6` toward the
   far PE's SID, after checking the SID resolves (section 5's MUST);
6. do the same for the global table (sections 5.3 and 5.4).

## Scope

**In:**

- **L3VPN over SRv6**, IPv4 and IPv6 VPN (RFC 9252 sections 5.1 and
  5.2), with End.DT4, End.DT6 and End.DT46 per VRF (RFC 8986 sections
  4.6 to 4.8). Section 5.1 names End.DX4, End.DT4 and End.DT46 for an
  IPv4 VPN, and 5.2 End.DX6, End.DT6 and End.DT46 for an IPv6 one.
- **The global table over SRv6** (sections 5.3 and 5.4): IPv4 unicast
  with an IPv6 next hop (RFC 8950) and IPv6 unicast (RFC 2545), each
  route carrying the SRv6 L3 Service TLV, with End.DT4, End.DT6 or
  End.DT46 on the main table.
- Receiving every behaviour as section 3.1 asks: an unknown one is not
  invalid, and End.DX4 and End.DX6 from a far PE are encapsulated to like
  any other.
- The codec, the receive findings, `BGP::Fault::SRV6`, bgp4r-sim's
  behaviours, the fault matrix, two labs and the interop tests, as
  routescope's `docs/design/protocol-conventions.md` asks ("Built to the
  conventions").

**Not in this spec:**

- **EVPN over SRv6** (section 6) is later, in a spec of its own. Two
  reasons, both measured. The Linux kernel's `seg6local` has End.DX2 but
  no End.DT2U and no End.DT2M (`ip -6 route help`, iproute2 6.19,
  kernel 7.0.0-43), so a MAC-VRF over SRv6, which needs both (RFC 8986
  sections 4.11 and 4.12), has no data plane here. And EVPN's SRv6 rules
  are long and route type by route type (sections 6.1 to 6.6, the L2
  Service TLV, the argument of End.DT2M in the ESI label). What could
  come first there is route type 5, whose SIDs are this spec's End.DT4,
  End.DT6 and End.DT46; the EVPN spec decides. The codec here reads and
  writes TLV 6, the L2 Service TLV, since its shape is TLV 5's (section
  2), so nothing on the wire waits.
- **End.DX4 and End.DX6 allocated by bgp4rd** (a SID per CE). bgp4rd
  allocates per VRF, as it allocates one label per VRF today
  (`l3vpn-pe.md`, decision 2). Receiving them is in.
- **SR Policy and color steering** (section 5's Color paragraph,
  [SEGMENT-ROUTING-POLICY]). Best effort only: one SID, the service SID.
- **uSID** (RFC 9800). isisd's step 9; this spec reads a uSID locator's
  SID Structure and encapsulates to the SID as given.
- **Flex-algo** steering of service SIDs (isisd's step 8). The SID is
  resolved through whatever route the kernel has.
- **BGP-LS for SRv6** (RFC 9514).

## What RFC 9252 asks, in short

From the sections named. A reminder, not a substitute for reading them.

- **Two TLVs in the Prefix-SID attribute**, type 5 the L3 Service TLV
  and type 6 the L2 Service TLV (section 2, figure 1): Type 1 octet,
  Length 2 octets, RESERVED 1 octet, then an unordered list of sub-TLVs.
  Type 4 is deprecated (section 8.1); early implementations sent it.
- **Sub-TLV 1, SRv6 SID Information** (section 3.1, figure 3): RESERVED1,
  the 16-octet SID, Service SID Flags (none defined), the 2-octet
  Endpoint Behavior from RFC 8986's registry (0xFFFF is opaque),
  RESERVED2, then sub-sub-TLVs. Its Length is at least 21 (section 7).
- **Sub-sub-TLV 1, SRv6 SID Structure** (section 3.2.1, figure 5): six
  octets, Locator Block, Locator Node, Function and Argument lengths,
  then Transposition Length and Transposition Offset, all in bits.
- **Transposition** (sections 3.2.1 and 4): the bits at Offset, Length
  long, are taken out of the SID, set to 0 there, and carried in the
  NLRI's label field. For an L3VPN the Length is at most 20 and at most
  the Function length (5.1, 5.2). Without transposition the label is
  Implicit NULL, 3 (5.1, 5.2). "The use of the Transposition Scheme is
  RECOMMENDED" (section 4).
- **The next hop is one of the egress PE's IPv6 addresses**, which MAY
  be inside the locator (section 5). An IPv4 VPN route uses RFC 8950's
  IPv6 next hop (5.1), so the Extended Next Hop capability is needed for
  AFI 1 SAFI 128.
- **The ingress PE MUST check the SID resolves** before the route enters
  best path selection (section 5).
- **Per neighbor and per service control is a MUST** (section 3.2.1,
  last paragraphs): a speaker that does not know RFC 9252 reads a
  transposed function as an MPLS label.
- **Propagation** (section 2): next hop unchanged, the TLVs SHOULD go on
  with unknown sub-TLVs and every RESERVED field unchanged; next hop
  changed, they SHOULD be rewritten with the local SID and unknown
  sub-TLVs MUST be removed.
- **Error handling** (section 7): a second L3 Service TLV is ignored; a
  TLV, sub-TLV or sub-sub-TLV is malformed only for the lengths listed,
  never for an unknown type nor for a semantic failure; a malformed
  Service TLV is treat-as-withdraw (RFC 7606). A SID whose transposition
  is impossible, or whose Argument length does not fit a known
  behaviour, makes the path **ineligible** for best path, which is not a
  RFC 7606 action at all.

## What exists in bgp4r

Read on master at `6cfd3c2`.

- **The Prefix-SID attribute** (`bgp/path_attributes/prefix_sid.rb`):
  RFC 8669's Label-Index (1) and Originator SRGB (3), and a `Tlv` class
  that keeps any other type byte for byte. So TLV 5 already round trips:
  FRR's UPDATEs decoded with no error and no gap (below), the TLV printed
  as `TLV type 5: 0001001e00fc...`.
- **Validation** (`validation.rb`, `prefix_sid_finding`): RFC 8669
  section 6's framing and the lengths of TLVs 1 and 3. Nothing for 5 or 6.
- **VPN routes and VRFs**: `Rib::VpnTable`, `Rib::Vrf`, `Rib::VrfFib`,
  `Rib::VpnTransport` (`mpls`, `gre`), `Daemon::VpnExporter`, the label
  block, `show.vrfs`, `show.vpn`, `show.vrf`, `show.vpn_labels`.
- **An IPv6 next hop for VPNv4 builds already.** `Mp_reach.new(:afi=>1,
  :safi=>128, :nexthop=>['fd5e::1'], ...)` writes the 24-octet next hop
  (RD 0 and the address) RFC 8950 asks for, and the parse reads FRR's.
  The Extended Next Hop capability exists, `CAP::Extended_nexthop`.
- **Decision**: `Rib::Decision::INELIGIBLE` lists the reasons a path is
  out before the tie breaks (`next_hop_unreachable`, `rpki_reject`, ...).
  `srv6_sid_invalid` and `srv6_sid_unreachable` join it.
- **Reading isisd**: `Daemon::LinkStateSources` already reads isisd's
  `show.topology` over its socket for BGP-LS. The same client reads
  `show.srv6`.
- **Nothing named SRv6** anywhere in `bgp/` (grep, 2026-12-01), apart
  from a PMSI tunnel type name.

## What isisd gives

isisd owns locators (isis `docs/design/srv6.md`, "Configuration"):

```yaml
srv6:
  locators:
    - name: main
      prefix: fc00:0:1::/48
      algorithm: 0
      structure: { block: 32, node: 16, function: 16, argument: 0 }
  interface: sr0
  decap: true
```

It advertises each locator in TLV 27 and, for algorithm 0, in TLV 236,
so every router has a route to it. It installs its own End (function 0),
End.DT6 on the main table (function 1) and an End.X per adjacency, from
function 2 upwards, the lowest free one (`lib/isis/database/srv6.rb`,
`FIRST_END_X`). It installs no route for its own locator beyond its SIDs.

`show.srv6` on isisd's socket answers (`lib/isis/daemon/views.rb`):

```
{ enabled: true,
  locators: [{ name:, prefix:, algorithm:, structure: { block:, node:, function:, argument: } }],
  interface:, decap:, kernel: "on" | "off" | "refused",
  sids: [{ sid:, behavior:, kind:, locator:, interface:, neighbor:, kernel: }],
  levels: { ... } }
```

That is all bgp4rd needs: the locator's prefix and structure, and the
functions isisd has taken.

## Measured

ospflab, Linux 7.0.0-43-generic, iproute2 6.19.0, 2026-12-01. Network
namespaces `s6svc-*` and `s6g-*`, and containers `s6svc-*` on a docker
network of their own, all deleted after and logged in `~/vm-changes.md`.
No lab was touched.

### The kernel

Five namespaces, ce1, pe1, p, pe2, ce2, an IPv6-only core, VRF `A`
(table 100) on each PE, p with static routes to the two locators.

**`vrftable` needs strict mode, per namespace.** With
`net.vrf.strict_mode` 0, End.DT4, End.DT6 and End.DT46 with `vrftable
100` are each refused: "Strict mode for VRF is disabled". With 1, all
three are taken. The setting is per network namespace (0 in a new one
whatever the host has).

**The VRF device must exist.** `vrftable 200` with no VRF on table 200:
"Table has no associated VRF device", whichever action. Deleting the VRF
device removes the SID routes that sit on it, and they cannot be put back
until it exists. So bgp4rd checks the device, as it does today for MPLS.

**The SID's device.** End.DT46 `vrftable 100` on `dev A`, the VRF
device: hit, 4 packets each way below. The same SID on `dev lo`: taken,
and 0 packets, the ping lost. isis measured the same for End on `lo`. So
a VRF's SID goes on its VRF device.

**The ingress route.** In VRF A on pe1:

```
pe1# ip route add vrf A 192.168.2.0/24 encap seg6 mode encap segs fc00:0:2::100 dev pe1-p
pe1# ip -6 route add vrf A 2001:db8:2::/64 encap seg6 mode encap.red segs fc00:0:2::100 dev pe1-p
```

Both taken, `dev` an interface outside the VRF. With no `dev`: "No such
device". With `via inet6 fc00:12::2 dev pe1-p`: taken. `ip -j` gives:

```json
{"dst":"192.168.2.0/24","encap":{"encap_type":"seg6","mode":"encap","segs":["fc00:0:2::100"]},
 "dev":"pe1-p","scope":"link","flags":[]}
```

**Traffic.** pe2 `End.DT46 vrftable 100 count dev A`, and pe1 the same
for the return. Pings from ce1 to ce2, IPv4 and IPv6, 2 of 2 each, and
the SIDs counted `packets 4 ... errors 0`. On p:

```
fc00:12::1 > fc00:0:2::100: RT6 (len=2, type=4, segleft=0, last-entry=0, [0]fc00:0:2::100) IP 192.168.1.2 > 192.168.2.2: ICMP echo request
fc00:12::1 > fc00:0:2::100: IP6 2001:db8:1::2 > 2001:db8:2::2: ICMP6, echo request
```

`mode encap` writes an SRH with the one SID (H.Encaps, RFC 8986 section
5.1); `mode encap.red` writes none (H.Encaps.Red, 5.2: the first SID is
not in the SRH, and there is only one). End.DT46 took both. The outer
source is pe1's interface address: `ip sr tunsrc show` is `::`, and the
kernel picks one by route, as isis found.

**The SID resolves through the kernel.** `ip -j -6 route get
fc00:0:2::100` on pe1 gives the gateway and device of the route to pe2's
locator, the same read `VpnTransport` does for an MPLS next hop. With the
route given only a `dev`, packets still followed the route to the
locator: the kernel routes the outer packet after encapsulating.

**The global table.** On a node with no VRF device on table 254:

| Action | `table 254` | `vrftable 254` |
| --- | --- | --- |
| End.DT6 | taken | refused, "Table has no associated VRF device" |
| End.DT4 | refused, "Invalid argument" | refused, same |
| End.DT46 | refused, "Invalid argument" | refused, same |

So IPv6 needs nothing, and IPv4 needs a VRF device bound to the main
table. That was tried: `ip link add gmain type vrf table 254` is taken,
then End.DT4 and End.DT46 `vrftable 254 dev gmain` are taken (shown as
`vrftable main`). Between two namespaces, a to b to c, with no interface
enslaved to `gmain`, IPv4 in `encap.red` to b's End.DT4: 3 of 3 pings,
both SIDs `packets 3 ... errors 0`, and b's main table unchanged. End.DX4
`nh4` was taken too.

### FRR 10.7.1

Two FRR 10.7.1 PEs in containers (`quay.io/frrouting/frr:10.7.1`), iBGP
VPNv4 and VPNv6 over IPv6, a locator each (`fc00:0:1::/48` and
`fc00:0:2::/48`, `block-len 32 node-len 16 func-bits 16`), VRF A with
`sid vpn export auto`, `rd vpn export`, `rt vpn both 65000:100`. A dummy
`sr0`, strict mode set. Then a bgp4r speaker, from today's library, sent
hand-built routes to FRR and to GoBGP.

**What FRR sends.** Captured with tcpdump and read with `bgp4r capture`,
then decoded by `BGP::Update` with no error and no gap:

```
Mp_reach 900e002c 0001 80 18 0000000000000000fd5e0000...0001 00 70 000103 0000fde800000001 c0a801
Prefix_sid c02825 05 0022 00 01 001e 00 fc000000000100000000000000000000 00 0013 00 01 0006 20 10 10 00 10 30
```

- The L3 Service TLV, one SID Information sub-TLV, one SID Structure.
- **Transposed, always.** The SID is `fc00:0:1::`, the function zeroed;
  the structure says 32, 16, 16, 0, then Transposition Length 16 at
  Offset 48. The label field is `000103` (corrected 2026-12-01: this
  line said `000101`, a misreading of the capture).
- **The transposed bits are at the top of the label field.** Function 1
  is `0x0001`; FRR writes those 16 bits from the first bit of the
  3-octet field, so the 20-bit Label Value reads 16 (`0x00010`). Below
  it FRR sets the last of the three Traffic Class bits and the bottom of
  stack bit, `0x3`; the IPv6 route's field is `000203` the same way. Why
  the TC bit is set was not found; bgp4r's `000101` below, with it
  clear, was read the same by FRR. A reader taking the Label Value as the function
  gets 16; FRR, reading bgp4r's routes below, got function 1 from Label
  Value 16. So the rule is: the transposed bits go into the label field
  at bit 0, left aligned, which is section 3.2.1's "shifted into an MPLS
  Label field" read as positions.
- Behaviour 19, End.DT4, for the IPv4 VPN route and 18, End.DT6, for the
  IPv6 one: `sid vpn export auto` per address family gives one SID each,
  `fc00:0:1:1::` and `fc00:0:1:2::`. `sid vpn per-vrf export auto` is
  the End.DT46 form.
- The next hop: 24 octets for VPNv4 (RD 0 and `fd5e::1`, RFC 8950), 48
  for VPNv6 (global and link-local, RFC 4659 and 2545).
- Its kernel: `End.DT4 vrftable 100 dev A`, `End.DT6 table 100 dev A`
  (the legacy `table`), and the far PE's routes as `encap seg6 mode encap
  segs 1 [ fc00:0:2:1:: ] via inet6 fd5e::2 dev eth0`. H.Encaps is its
  default; `encap-behavior H_Encaps_Red` is the other.
- A ping across VRF A over IPv4 passed. Over IPv6 to the far PE's own
  VRF address it failed: End.DT6 with a legacy `table` finds no local
  address, which isis measured for `table 254`. bgp4rd uses `vrftable`.
- The global table: `sid export auto` under the default VRF's `ipv4
  unicast` gave an End.DT4 SID for VRF default, and zebra failed to
  install it: "Table has no associated VRF device ... Route install
  failed". The same kernel rule as above.

**What FRR takes.** bgp4r sent, from `fd5e::3`, VPN routes carrying a
hand-built TLV 5:

| Route | SID, behaviour, transposition, label | FRR 10.7.1 | GoBGP 4.10.0 | GoBGP 3.23.0 |
| --- | --- | --- | --- | --- |
| 192.168.3.0/24 | `fc00:0:3:1::`, End.DT4, 0/0, label 3 | installed, `encap seg6 ... [ fc00:0:3:1:: ]` | read, fields as sent | read |
| 192.168.13.0/24 | `fc00:0:3::`, End.DT4, 16/48, label field `000101` | installed, SID recomposed to `fc00:0:3:1::` | read, label `[16]`, SID not recomposed | read |
| 192.168.4.0/24 | `fc00:0:3:3::`, End.DT46, 0/0, label 3 | installed | read | read |
| 2001:db8:3::/64 | `fc00:0:3:3::`, End.DT46, 0/0, label 3 | installed | read | read |
| 192.168.5.0/24 | SID Information Length 20, below section 7's 21 | not in the table, session up | **route kept, Prefix-SID dropped**: "Some attributes were discarded ... Prefix SID TLV malformed" | **route kept with the TLV**, decoded as if whole |

So FRR takes both encodings and End.DT46 for both families, and treats
the malformed TLV as section 7 asks, as far as the table shows: the log
did not name the reason in this run. GoBGP reads the TLV field by field
and installs nothing, as it has no FIB; neither version does
treat-as-withdraw, and they disagree with each other. GoBGP's CLI builds
an SRv6 L3 Service TLV only for SR Policy and MUP routes (its
`cmd/gobgp/global.go` at v4.10.0, `parseFlowSpecArgs` and the MUP
parsers), so GoBGP cannot originate an SRv6 VPN route: one direction
only.

## The design

### Who owns the locator: isisd (question 1)

bgp4rd reads isisd's locator and allocates its service SIDs inside it,
from a range of functions isisd does not use.

```yaml
srv6:
  locator: main                    # a locator isisd advertises, by name
  isisd: /run/isis4r/isisd.sock    # where to read show.srv6
  functions: { start: 0xe000, size: 4096 }
  encap: encap                     # encap (H.Encaps) or encap.red
  transposition: true              # section 4's RECOMMENDED form
  global: { ipv4: true, ipv6: true }
  main_vrf: gmain                  # the VRF device on table 254, for IPv4
```

- **Why isisd's locator.** RFC 9252 section 5: the SID "SHOULD be
  routable ... within the Autonomous System of the egress PE". A SID
  inside isisd's locator is routable with nothing else configured,
  since isisd advertises the locator in TLV 27 and 236. And the next hop
  "MAY be covered by the SRv6 Locator", so one locator does both.
- **Functions.** isisd takes 0, 1 and then 2 upwards. bgp4rd takes from
  `functions`, a range of its own, one per VRF and one per global
  family, in configuration order, and keeps it while the VRF is
  configured. It reads isisd's `sids` at start and on each `srv6` event,
  and refuses, with a log line naming both, a function isisd holds.
  `start + size` must fit the locator's function length, and with
  `transposition` the function length must be at most 20 (5.1).
- **The structure** is isisd's (block, node, function, argument), and
  goes in the SID Structure sub-sub-TLV of every SID bgp4rd sends.
- **Without isisd**, for a node whose IGP is someone else's, `locator`
  takes the prefix and structure itself (`{ prefix: fc00:0:1::/48,
  structure: {...} }`), and the lab must route the prefix. Refused
  together with `isisd`.
- bgp4rd does not watch isisd's locator change underneath it: a locator
  withdrawn by `policy.srv6` makes the SIDs unroutable, and bgp4rd logs
  it. A restart takes the new one.

The other answers to question 1, and why not:

- **bgp4rd's own locator, advertised by isisd as another locator.** Two
  files to keep in step for one prefix, and isisd would install End and
  End.DT6 SIDs for a locator it does not use.
- **bgp4rd's own prefix in isisd's `ipv6_prefixes`.** Routable, but not
  a locator in TLV 27, so other routers do not see it as SRv6 and
  routescope's views do not either.
- **isisd allocating on request**, a SID manager as zebra is for FRR.
  The right shape in time, and work in isis for a lab that has one
  bgp4rd per isisd.

### Configuration of VRFs and neighbors

```yaml
vrfs:
  - name: A
    table: 100
    rd: 65000:1
    import: [65000:100]
    export: [65000:100]
    srv6: dt46                     # dt46 (default), or per_af: End.DT4 and End.DT6
neighbors:
  - address: fc00:0:2::1
    as: 65000
    capabilities: [mbgp_ipv4_mpls_vpn_unicast, mbgp_ipv6_mpls_vpn_unicast,
                   {extended_nexthop: [[1, 128, 2]]}]
    srv6: true                     # send SRv6 service routes to this peer
```

- **`srv6` on a neighbor** is section 3.2.1's MUST, per neighbor. Off by
  default: a neighbor without it gets the VRF routes as today, with the
  VRF's label, over MPLS or GRE. On: with the TLV, label 3 or the
  transposed function, and the IPv6 next hop.
- **`srv6` on a VRF** chooses its behaviour. End.DT46, one SID for both
  families, is the default, since it is one seg6local route and one
  function per VRF. `per_af` gives End.DT4 and End.DT6, which is what FRR
  sends with `sid vpn export auto`.
- A VRF with SRv6 keeps its label too, so one VRF can be reached over
  MPLS by one peer and SRv6 by another.
- **`local_address`** must be IPv6 for an `srv6` neighbor (section 5).
  The Extended Next Hop capability for AFI 1 SAFI 128 is refused absent
  when the neighbor has `srv6` and VPNv4.
- `net.vrf.strict_mode` must be 1 in the node's namespace: bgp4rd reads
  it at start and logs, and installs no SID, when it is 0. It does not
  set it: the lab does, as it makes the VRF devices and `sr0`.
- Live or restart class in a commit: `srv6` on a neighbor is a bounce,
  as `capabilities` is; `encap` is live (the VRF routes are rewritten);
  `locator`, `functions` and a VRF's `srv6` are restart class at first,
  listed in `Candidate::RESTART_REASONS` with that reason.

### The codec

New classes, in `bgp/path_attributes/prefix_sid.rb` and a new
`bgp/srv6.rb`, each built four ways with `encode`, `parse`, `to_hash`,
`to_s`, an entry in `test/unit/to_hash_catalog.rb`, and hex tests from
FRR's capture above:

| Where | Type | Class | RFC 9252 |
| --- | --- | --- | --- |
| Prefix-SID TLV | 5 | `Prefix_sid::Srv6_l3_service` | 2 |
| Prefix-SID TLV | 6 | `Prefix_sid::Srv6_l2_service` | 2 |
| Service TLV | 1 | `Prefix_sid::Srv6_sid_information` | 3.1 |
| SID Information | 1 | `Prefix_sid::Srv6_sid_structure` | 3.2.1 |
| any level | other | `...::Unknown`, kept and replayed | 2, 7 |

- **The two Service TLVs share a class** with one TYPE each: same layout,
  section 2.
- **Every RESERVED field is kept and echoed**, RESERVED, RESERVED1,
  RESERVED2 and the Flags octet: section 2 says "all Reserved fields ...
  MUST be propagated unchanged", which is Conventions' keep-and-echo rule
  with an RFC behind it. The hash gains `:reserved` only when one is set.
- **Sub-TLVs and sub-sub-TLVs each have a registry** with an Unknown,
  since IANA keeps both (sections 8.2 and 8.3), as BGP-LS's TLVs do.
- **`BGP::Srv6::BEHAVIORS`**, RFC 8986 section 10.2.2's table, number to
  name (End.DT4 19, End.DT6 18, End.DT46 20, End.DX4 17, End.DX6 16, and
  the rest), with 0xFFFF opaque. The class keeps the number; the hash and
  `to_s` give the name, or the number when unnamed. isis has the same
  registry (`ISIS::Srv6::BEHAVIORS`); a copy, per routescope's
  conventions question 5, until a shared gem exists.
- **Transposition** is two pure functions in `BGP::Srv6`:
  `split(sid, structure, label_bits)` gives the SID with the bits zeroed
  and the 3-octet label field, and `compose(sid, structure, label_field)`
  the whole SID back. The bits go at bit 0 of the label field, as FRR
  writes and reads them (measured). Building never validates: a
  Transposition Length of 24 or an Offset past the SID builds.
- `Mp_reach` needs no new arm: SAFI 128 with a 24 or 48 octet next hop
  and a label already build and parse. What is new is building an IPv4
  VPN route with an IPv6 next hop from the exporter.
- `BGP::Specimen` gains the SRv6 form of attribute 40.

### Receiving

1. `PeerAdapter` keeps each VPN route's Prefix-SID, as it keeps its
   labels. `VpnRoute` gains `srv6`: the SID (composed when transposed),
   the behaviour and the structure, from the first L3 Service TLV and its
   first SID Information sub-TLV (sections 3.1 and 7: "all but the first
   instance MUST be ignored").
2. **Eligibility**, in the decision process, before the tie breaks. A
   route with an L3 Service TLV is ineligible as `srv6_sid_invalid` when
   section 7's conditions fail: a Transposition Length over 20 (the label
   field of RFC 8277), Offset plus Length past the sum of the four
   lengths, a sum over 128, a non-zero transposition on a route with no
   label field (global IPv6, RFC 2545), or a non-zero Argument length
   with an unknown behaviour (section 3.2.1) or with a known one that
   takes no argument (End.DT4, End.DT6, End.DT46, End.DX4, End.DX6).
   These are not `errors`: section 7 says a semantic failure is not
   malformed.
3. **Resolvability**, section 5's MUST: `ip -j -6 route get SID`, as
   `VpnTransport` reads an MPLS next hop. No route, or a route out of the
   default route only (question 3), is `srv6_sid_unreachable`. Watched
   with the same `ip monitor route` trigger as today.
4. **Transport per route, not per peer.** A route with a valid SRv6 TLV
   goes over SRv6; a route without one keeps today's `mpls` or `gre`. So
   one far PE can send both.
5. Import into VRFs by Route Target, unchanged.
6. **The VRF FIB**: `ip route replace vrf V P encap seg6 mode MODE segs
   SID via GW dev D proto bgp`, GW and D from step 3, as FRR writes it;
   IPv6 the same with `-6`. Read back with `ip -j route show vrf V proto
   bgp`, compared as mode, segments, gateway and device.
7. A behaviour bgp4rd does not know is encapsulated to like any other:
   section 3.1, "An unrecognized SRv6 Endpoint Behavior MUST NOT be
   considered invalid", and the SID is the far PE's business.

### Exporting

1. **The SIDs first.** For each VRF with SRv6, `ip -6 route replace SID
   encap seg6local action End.DT46 vrftable T dev V proto bgp` (or
   End.DT4 and End.DT6 with `per_af`), before any route that names it is
   sent, as the label route goes first today. For the global table,
   End.DT6 `table 254 dev main_vrf` and End.DT4 or End.DT46 `vrftable 254
   dev main_vrf` (measured: IPv4 needs the VRF device on table 254).
2. **The routes**, to each neighbor with `srv6`: the VRF's RD, its
   export RTs, the IPv6 next hop (`local_address`; RFC 8950's 24 octets
   for VPNv4, RFC 4659's for VPNv6), and the Prefix-SID with one L3
   Service TLV, one SID Information sub-TLV and one SID Structure.
   - `transposition: true`: the SID with the function zeroed, Offset
     block + node, Length the function length, and the function in the
     label field at bit 0. What FRR sends.
   - `transposition: false`: the whole SID, Offset and Length 0, and
     label 3, Implicit NULL (sections 5.1 and 5.2). FRR takes it
     (measured).
3. A withdrawal sends the NLRI with Compatibility 0x800000, as today.
4. **Global routes** (5.3, 5.4): IPv4 unicast with an IPv6 next hop in
   MP_REACH (RFC 8950, with the capability for AFI 1 SAFI 1) and IPv6
   unicast, each with the TLV and no transposition (no label field;
   section 7: the Offset and Length MUST be 0).
5. **Propagation**: a route reflector, next hop unchanged, passes the
   TLVs on with unknown sub-TLVs and RESERVED fields as they came (section
   2). Nothing to do: `Prefix_sid` replays octets today, and the RR export
   keeps the attribute. A test holds it. A CE exporter (`VrfCeExporter`)
   changes the next hop and never sends the attribute to a CE.

### In the kernel

- The SIDs go on the VRF device (`dev V`), never on `lo` (measured: 0
  packets on `lo`).
- `proto bgp` on every route, so a restart flushes what bgp4rd put
  there, as today.
- The outer source is the kernel's `tunsrc`; the lab sets it to the
  loopback with `ip sr tunsrc set`, as isis's labs do. bgp4rd logs the
  address it expects.
- `net.vrf.strict_mode=1`, the VRF devices, the main-table VRF device
  and `sr0` are the lab's, as VRF devices are today.

### The API and CLI

Additive, none renamed (routescope `docs/design/api-contract.md`):

| Method | Gains |
| --- | --- |
| `show.vrfs` | per VRF `srv6`: `{sid, behavior, state}` or a list with `per_af`, each with its `family` |
| `show.vpn` | per path `srv6`: `{sid, behavior, structure, transposed}`, on a received row and on this PE's own row of a route it sends over SRv6 |
| `show.vrf` | per route `transport: "srv6"`, `sid`, `mode`, and the gateway and device it resolved to |
| `show.srv6_sids` | new: each SID bgp4rd allocated, its function, behaviour, VRF or `global`, table, and kernel state (installed, missing, different), as `show.vpn_labels` does for labels |
| `show.status` | `srv6: {locator, prefix, structure, source}` when configured |
| `api.info` | lists `show.srv6_sids` |

`bgp4r-cli -c 'show bgp vpnv4 unicast'` prints the SID beside the
label; `show srv6 sids` is the new method. A new event kind, `srv6`: a
SID installed, refused or removed, a SID unreachable, a locator missing.

## Built to the conventions

routescope's `docs/design/protocol-conventions.md`, part by part.

1. **The codec**: four ways in, registries with Unknown kept, `to_hash`
   catalog entries, `docs/building-objects.md` untouched (nothing new in
   how a class is built). Hex tests from FRR 10.7.1's capture above and
   from RFC 9252's figures (the RFC has no hex; section 3.2.1's two
   transposition examples, 64/16 and 68/20, are the arithmetic vectors).
2. **Validation on receive**: in `validation.rb`, inside
   `prefix_sid_finding`, the walk into TLVs 5 and 6 for section 7's
   malformed cases. **Two RFCs give two actions and the later, narrower
   one wins for its TLVs.** RFC 8669 section 6 makes a malformed
   Prefix-SID attribute discard, which is what `prefix_sid_finding`
   reports today; RFC 9252 section 7 makes a malformed SRv6 Service TLV,
   including one whose Length "is inconsistent with the length of the BGP
   Prefix-SID attribute", treat-as-withdraw. So a TLV 5 or 6 that overruns
   the attribute, or holds a malformed sub-TLV or sub-sub-TLV, is a
   treat-as-withdraw finding citing section 7, and every other TLV keeps
   RFC 8669's discard. The subcode stays 5, as `prefix_sid_finding` gives
   today; treat-as-withdraw sends nothing, so it is the log's only. The
   ineligibility rules are the decision's, not findings (Receiving, 2).
3. **`BGP::Fault::SRV6`**, beside `REFRESH` and `GR`, each with what
   section 7 asks:

   | Name | What is wrong | Expect |
   | --- | --- | --- |
   | `srv6_tlv_empty` | L3 Service TLV Length 0 | treat-as-withdraw (7) |
   | `srv6_tlv_overrun` | Service TLV Length past the attribute | treat-as-withdraw |
   | `srv6_sub_tlv_overrun` | sub-TLV Length past the TLV | treat-as-withdraw |
   | `srv6_sid_info_short` | SID Information Length 20 | treat-as-withdraw |
   | `srv6_sub_sub_tlv_overrun` | SID Structure Length past the sub-TLV | treat-as-withdraw |
   | `srv6_transposition_too_long` | Transposition Length 24 | path ineligible (7) |
   | `srv6_transposition_past_sid` | Offset 120, Length 16 | path ineligible (3.2.1, 7) |
   | `srv6_transposition_global` | Length 16 on an IPv6 unicast route | path ineligible (7) |
   | `srv6_argument_on_dt` | End.DT46 with Argument length 8 | path ineligible (3.2.1) |
   | `srv6_unknown_behavior_argument` | behaviour 0x7777, Argument length 8 | SID ignored, path ineligible (3.2.1) |
   | `srv6_unknown_behavior` | behaviour 0x7777, no argument | accepted (3.1) |
   | `srv6_two_l3_tlvs` | a second L3 Service TLV with another SID | the first used (7) |
   | `srv6_unknown_sub_tlv` | sub-TLV 200 beside the SID Information | accepted, not malformed (7) |
   | `srv6_reserved_set` | every RESERVED octet 0xff | accepted, propagated unchanged (2) |
   | `srv6_deprecated_tlv4` | the deprecated TLV 4 alone | no SRv6 service: route over MPLS, or unusable (8.1) |

4. **bgp4r-sim behaviours**, in `BGP::Fault::BEHAVIOURS`, run by `POST
   /api/behaviour`:

   | Name | What it does | What the RFC expects of the receiver |
   | --- | --- | --- |
   | `srv6_sid_moves` | re-advertises its routes with another function | re-encapsulates to the new SID (5) |
   | `srv6_sid_unroutable` | advertises a SID outside any routed locator | route ineligible until the SID resolves (5) |
   | `srv6_tlv_dropped` | re-advertises the same routes without TLV 5 | moves them to MPLS or GRE, or makes them unusable |

   bgp4r-sim's generator gains `srv6:` on a VPN spec (`bgp/gen/vpn.rb`,
   `per_vrf.rb`): a locator and a behaviour, one SID per VRF, transposed
   or not, so `announce spec:` sends SRv6 VPN routes in bulk.
5. **The fault matrix**: `BGP::Fault::SRV6` against bgp4rd and FRR
   10.7.1, natively, one session per case, as `refresh` and `gr` are.
   FRR's column is recorded; bgp4rd's is asserted against the RFC. GoBGP
   recorded too, since it already disagrees with itself (3.23.0 accepts
   what 4.10.0 discards). FRR needs zebra for an SRv6 receiver to install
   anything, but `show bgp ... json`'s remote SID and the route's absence
   are bgpd's alone, so the matrix reads bgpd's tables.
6. **Interop**, against released routers only:
   - **FRR 10.7.1, both directions**, in the lab below and natively
     where bgpd alone can say it: FRR reads bgp4rd's TLV, recomposes a
     transposed SID, and installs `encap seg6`; bgp4rd reads FRR's and
     installs its own. The two transposition rules are the thing to hold.
   - **GoBGP 3.23.0 and 4.10.0, receive only**: it reads bgp4rd's TLV
     field by field (`gobgp global rib -a vpnv4 -j`, attribute 40). GoBGP
     cannot originate one (above), so it is one direction, and its
     column in `coverage_matrix.rb` says so.
7. **Tests**, four tiers: unit (codec, transposition, findings,
   eligibility, exporter and FIB commands with the runner faked),
   functional (two bgp4rd over loopback exchanging SRv6 VPN routes, with
   a fake isisd answering `show.srv6`, as `fake_isisd.rb` does for
   BGP-LS), interop (the FRR and GoBGP tests), lab (below).
   `test/features.rb` gains a `srv6` feature.

## The labs

**The main lab is Ruby**: `routescope/labs/srv6-l3vpn-ruby`.

```
            p (isis4r)
           /          \
  ce1a -- pe1          pe2 -- ce2a
  ce1b -- isis4r+bgp4rd isis4r+bgp4rd -- ce2b
```

- pe1 and pe2 are each two nodes, isis4r and bgp4rd in one network
  namespace (`network-mode: container:pe1`), as `l3vpn-ruby-pe.md` built.
- An IPv6 core with IS-IS SRv6 (isisd's `srv6`), locators
  `fc00:0:1::/48` and `fc00:0:2::/48`; iBGP VPNv4 and VPNv6 between
  loopbacks over IPv6.
- VRF A with End.DT46 on pe1 and `per_af` on pe2, so both forms run; VRF
  B the same addresses as A, kept apart by RD and RT.
- The global table: each PE announces a loopback over SRv6 (5.3, 5.4).
- The lab sets `strict_mode`, the VRF devices, `gmain` on table 254,
  `sr0`, and `ip sr tunsrc set`.
- Scenarios: ping across both VRFs, IPv4 and IPv6; a link fails and the
  core reroutes with no BGP change (the SID resolves through the new
  path); `peer.clear` and the routes come back; `srv6_sid_moves` from a
  bgp4r-sim injector beside pe1.

**The interop lab**: `routescope/labs/srv6-l3vpn-frr`, pe2 FRR 10.7.1 with
SRv6 L3VPN (`sid vpn per-vrf export auto` in one VRF, `sid vpn export
auto` in the other), p FRR. Its gate: pings both ways in both VRFs, and
FRR's `show bgp vrf A ... ` gives bgp4rd's SID. CI deploys both, as
`capture.yml` does `l3vpn-lab`.

## What routescope will need

A routescope spec of its own after this one, short:

- `vrf_routes` gains `sid` and a `transport` of `srv6`, checked against
  `ip -j route show vrf V` (the seg6 encap's `segs`), as labels are.
- `vpn_routes` gains `sid` and `behavior`.
- A new table `srv6_sids` from `show.srv6_sids`, beside `mpls_labels`'s
  `kind: vpn`, checked against `ip -j -6 route` (`seg6local`), with the
  same states.
- A scenario condition `srv6_sid` (installed, by VRF) and `vpn_route`
  with `sid`.
- FRR's side reads `show bgp vrf V ipv4 unicast json` (its remote SID)
  and `show segment-routing srv6 sid json`.

## Pull requests

Each one topic, each with its tests, the CLAUDE.md layout entry and the
status line here.

0. **This spec**, and the CLAUDE.md line it fixes.
1. **The codec.** The four classes, the Unknowns, `BGP::Srv6::BEHAVIORS`,
   `split` and `compose`, the `to_hash` entries, FRR's capture as
   fixtures, the specimen. `validation.rb`'s section 7 findings. No
   daemon change.

   **As built, #435.** Four differences from the design above:
   - The classes are in a file of their own,
     `bgp/path_attributes/prefix_sid_srv6.rb`, which `prefix_sid.rb`
     requires. `BGP::Srv6` is `bgp/srv6.rb`, as designed.
   - **No Unknown classes.** One framing serves all three levels, so a
     type no class reads is a plain `Prefix_sid::Tlv` at each level,
     kept in order and written back as it came. A SID Structure that is
     not exactly 6 octets stays a plain `Tlv` too, so no octet rides in
     a value with no field to show it.
   - **`transpose(sid, offset, length, width: 20)` and `compose(sid,
     offset, length, value, width: 20)`**, in place of `split` and
     `compose` taking a structure and a 3-octet label field. They work on
     the 20-bit Label Value, with the bits at its top: FRR 10.7.1 sends
     function 1, 16 bits at offset 48, as Label Value 16, whose label
     field is `000103` (measured).
     `Srv6_sid_information#sid_with(label)` puts the SID back together.
   - **No specimen.** `test/unit/specimen_test.rb` holds one specimen
     per attribute, and attribute 40 has one already: RFC 8669's form.
     Adding the SRv6 form means changing that rule, so it waits for a
     reason to.

   As designed: every RESERVED octet and the Flags octet kept and
   echoed; `to_hash` entries for the four classes; FRR's two UPDATEs as
   fixtures; section 7's malformed cases as treat-as-withdraw,
   subcode 5, in `validation.rb`, with a TLV 5 or 6 that overruns the
   attribute treat-as-withdraw and RFC 8669's own TLVs keeping
   attribute discard.
2. **`BGP::Fault::SRV6` and the matrix's FRR and GoBGP columns.** The
   catalog, bgp4r-sim's `/api/fault` serving it, and the native matrix.
   Before the daemon, so its column is the first thing the daemon's
   receive side is measured against, as `refresh` was.

   **As built, #437.** Differences from the design above:
   - **The matrix ran against FRR bgpd 10.5.1**, standalone, not 10.7.1
     in a container: the native harness is `LabHelper::Frr`, and 10.7.1
     was measured only in the labs (pull request 7). It sends an **IPv4
     next hop**: a standalone bgpd 10 refuses the Extended Next Hop
     without zebra, and section 7's checks are on the attribute, so the
     verdicts hold. `srv6_transposition_global` needs IPv6 unicast and is
     not run against FRR.
   - **No bgp4rd column.** The matrix runs against FRR and GoBGP;
     bgp4rd's answers are asserted where its receive side was built,
     pull request 3, through `validation.rb` (malformed) and the
     decision (ineligible).
   - **GoBGP has two tables, 4.10.0 and 3.23.0**, since they disagree.
   - What was measured: **no router does section 7's treat-as-withdraw.**
     FRR 10.5.1 does attribute discard on the empty TLV and both overruns,
     resets with 3/5 on a short SID Information and on an unknown sub-TLV
     (which section 7 says is not malformed), and keeps an overrunning
     SID Structure. GoBGP 4.10.0 does attribute discard on all five
     malformed cases; 3.23.0 keeps a short SID Information with its SID
     and **panics** on the unknown sub-TLV. Neither checks any of the
     five ineligible cases.

   As designed: the fifteen cases, each with section 7's expectation,
   held to `validation.rb` both ways; bgp4r-sim's `fault` sending them on
   one VPN-IPv4 route; `srv6_faults` in `/api/topology`.
3. **Receiving.** `VpnRoute#srv6`, eligibility (`srv6_sid_invalid`),
   resolvability (`srv6_sid_unreachable`), the SRv6 VRF FIB, `show.vpn`,
   `show.vrf`. Checked against bgp4r-sim sending SRv6 VPN routes, and
   FRR's routes in the FRR lab.

   **As built, #438.** Differences from the design above:
   - **The service is `Rib::Srv6Service`**, a value `VpnRoute#srv6`
     answers, with the SID whole, the behaviour, the structure,
     `transposed`, and `invalid` when section 7 or 3.2.1 rules it out.
     The decision reaches it through a new `ineligible` hook on
     `Rib::Decision`, since a Route carries no label.
   - **Resolvability is `ip -j -6 route get fibmatch SID`**, not a plain
     `route get`: fibmatch answers the route that matched, so a SID
     reached only by `default` is told apart (question 3).
   - **A treat-as-withdraw finding on any VPN UPDATE now withdraws its
     routes** (RFC 7606 section 2). Before, bgp4rd's VPN table installed
     such routes; section 7 sends a malformed Service TLV there.
   - **H.Encaps only**, a constant here; `encap: encap.red` came with the
     `srv6:` block in pull request 4.
   - **Not checked against bgp4r-sim**: its SRv6 feeds are pull request
     6. FRR's own octets, captured from 10.7.1, cross a real session in
     `test/functional/vpn_daemon_test.rb`; `srv6_vrf_netns_test.rb` pings
     across routes `Rib::L3vpn` installed, in network namespaces.
   - **Found in CI: a PE needs `rp_filter` 0.** With 2, GitHub's runner
     default, End.DT4 and End.DT46 drop the IPv4 packet they decapsulate
     and the SID counts it under `errors`. The lab sets it, as it sets
     `strict_mode`; `docs/daemon.md` says so.
   - An IPv4 route's IPv6 gateway is written `via inet6 GW` and reads
     back under `"via"`, not `"gateway"` (measured), which the kernel
     comparison handles.

   As designed: section 7's conditions as ineligibility and not
   findings, the SRv6 transport per route, `show.vpn`'s `srv6` and
   `show.vrf`'s `transport`, `sid` and `mode`.
4. **The locator and exporting.** `srv6:` configuration, reading isisd's
   `show.srv6`, function allocation, the seg6local SIDs, the exporter
   with and without transposition, `show.srv6_sids`, `show.status`, the
   `srv6` event. Gate: two bgp4rd over loopback and a fake isisd, then
   FRR reading bgp4rd's routes natively.

   **As built, #443** (with 5 and 6). Differences from the design above:
   - **`srv6: next_hop`**, a key the design did not have: the IPv6 next
     hop SRv6 routes carry. The design said `local_address` must be IPv6,
     but one global `local_address` would then give MPLS neighbors an
     IPv6 next hop too. Without `next_hop`, bgp4rd takes `local_address`
     or the session's address when either is IPv6, and sends nothing to
     an srv6 neighbor otherwise.
   - **A neighbor's `srv6` and the whole block are restart class**, where
     the design said bounce and live (`encap`). The neighbor key is
     checked once, at start, against the block and the capabilities.
   - **Strict mode is read with `sysctl -n`.** Where that command is
     missing, the check is skipped and a refused SID says why.
   - **Every `ip` goes through a Speaker option, `:ip_runner`**, so a
     test runs a PE's kernel in a network namespace.
   - **The gate was two bgp4rd in one process**, each with its kernel in
     its own namespace and a static locator
     (`srv6_pe_netns_test.rb`), with the fake isisd in the unit tests.
     **FRR read bgp4rd's routes on an IPv4 next hop**, from the
     exporter's own Prefix-SID, since a standalone bgpd refuses the
     Extended Next Hop; FRR 10.7.1 reading them natively is pull request
     7's lab.
   - **No `show srv6 sids` operator command**: `bgp4r-cli
     show.srv6_sids` is the method form.

   As designed: isisd's locator by name, read again on each `srv6`
   event; functions from 0xe000, one per exporting VRF, two with
   `per_af`, skipping isisd's; seg6local SIDs on the VRF device, read
   back each sync; transposed or label 3; `show.srv6_sids`, `srv6` in
   `show.status`, `srv6` events; the Extended Next Hop refused absent.
5. **The global table** (5.3, 5.4), with `main_vrf`.

   **As built, #443.** Differences from the design above:
   - **End.DT6 is `vrftable 254` on `main_vrf`**, not `table 254`.
     Measured on ospflab: with the legacy `table 254` the SID
     decapsulates and the reply is lost; with `vrftable` it pings both
     ways. So both global SIDs need `main_vrf`.
   - **Only bgp4rd's own routes carry its SID.** A route it learned and
     passes on goes as it came; section 2's rewriting with the local SID
     when the next hop changes is not done. A hook on the Router,
     `decorate:`, adds the SID to a route bgp4rd originates.
   - **`srv6: next_hop` is also the export rules' IPv6 next hop**, unless
     `export: next_hops` names one: an IPv6 route needs one of ours.
   - **Resolvability of a received global route is `Srv6::Reach`**,
     which asks the FIB's `ip` and asks again every 2 seconds, where the
     design said `ip monitor`; a prefix whose SID changed sides is
     decided again.
   - **No FRR case**, for the Extended Next Hop reason above; the labs
     run the global table between two bgp4rd only.

   As designed: one SID per family, End.DT4 and End.DT6; the SID whole,
   no transposition (section 7); an IPv4 route in MP_REACH_NLRI with its
   IPv6 next hop (RFC 8950), with `{extended_nexthop: [1, 1, 2]}`
   required; a received route installed by the `fib:` toward its SID.
6. **bgp4r-sim**: the generator's `srv6:` and the three behaviours.

   **As built, #443.** Differences from the design above:
   - **`srv6` is a key of the `vpn` family only**, in `bgp/gen/spec.rb`
     and `bgp/gen/vpn.rb`; `per_vrf.rb` needed nothing. It takes
     `locator`, `structure`, `behavior`, `function` (0xe000, plus the
     VRF's number) and `transposition`; it sets the label, so `label`
     beside it is refused.
   - **Each behaviour takes the `spec` it changes**, by name or whole,
     and announces it again changed: `srv6_sid_moves` by `by` (1),
     `srv6_sid_unroutable` into `locator` (2001:db8:dead::/48,
     documentation space, by default), `srv6_tlv_dropped` with `label`
     (3). The design did not say where the routes came from.
   - **GoBGP 3.23.0 and 4.10.0 read every VRF's SID** from a generated
     feed (`gen_gobgp_test.rb`), one direction, as designed.

   As designed: one SID per VRF, transposed or not, in bulk through
   `announce spec:`; the three behaviours in `BGP::Fault::BEHAVIOURS`.
7. **The labs**: `srv6-l3vpn-ruby`, `srv6-l3vpn-frr`, their ABOUT.md,
   scenarios, topology tests, CI.

   **As built, #444.** Differences from the design above:
   - **One core path in srv6-l3vpn-ruby**, so the link failure checks
     section 5 instead of a reroute: with p's link to pe2 down, the SIDs
     stop resolving, pe1 takes the routes out (`srv6_sid_unreachable`),
     and puts them back with the link. No `peer.clear` scenario.
   - **inj is iBGP to pe1 over IPv6**, since pe1 dials every session
     from its IPv6 loopback. Its SID sits in pe2's locator, so it
     resolves; nothing answers to it.
   - **srv6-l3vpn-frr has no global table**: FRR's zebra failed to
     install its own End.DT4 for the default VRF
     when measured. VRF B uses FRR's End.DT4
     and End.DT6, the legacy `table` form, so its IPv6 is checked by the
     gate and not by the scenario.
   - **Three lab facts the deploys found**, each in the files: the
     isis4r image has no `sysctl`, so the PEs write `/proc/sys`; a PE
     needs `rp_filter` 0 (pull request 3); and FRR's zebra installs a
     VRF's SIDs the moment the VRF appears and never retries one refused
     for strict mode, so FRR's PE sets strict mode first.
   - **What no scenario can say is in each lab's `gate.sh`**: every SID,
     each route's SID on both sides, inj's SID moving. routescope has no
     condition on a SID yet ("What routescope will need").
   - **CI builds isis4r** from its public repositories, with
     `datalink-socket` and `bfd4r` beside it, and runs both gates.

   As designed: srv6-l3vpn-ruby with isis4r and bgp4rd as both PEs, VRFs
   A and B on the same addresses, End.DT46 on pe1 and `per_af` on pe2,
   the global table on `gmain`, `srv6_sid_moves` from a bgp4r-sim; and
   srv6-l3vpn-frr with FRR 10.7.1 as the other PE. Both gates passed on
   ospflab on 2026-12-02 (29 and 18 checks) and in CI.

Then routescope's views spec and its pull requests.

**After the seven: a PE's own VPN rows carry the SID they export.**
routescope's SRv6 view (routescope #471) found that `show.vpn`'s rows of
the routes this PE sends, `peer` null, gave the VRF's label and no
`srv6`. Both are meant: a VRF with SRv6 keeps its MPLS label, since
`srv6` is per neighbor and an MPLS peer is still sent the label. So the
own row keeps `labels` and gains `srv6` when some configured neighbor
has `srv6: true` and the VRF's SID is installed, in a received row's
shape. `VpnExporter#rows` builds the Prefix-SID it sends and reads it
back with `Rib::Srv6Service`, the receive side's own reader, so the SID
is the whole one even when transposed and the two rows cannot drift.
`srv6_pe_netns_test.rb` holds pe2's own row to pe1's received one.
Two gaps of the same kind were known: `show.routes` and `show.fib`
gave no SID for a global route sent over SRv6, and `show.vrfs` had no
per VRF `srv6` (the table under "The API and CLI"). Both are closed.

**`show.vrfs` gained its per VRF `srv6`**, which the table under
"The API and CLI" designed and pull request 4 left out.
`Srv6#vrf_srv6` reads `show.srv6_sids`'s rows of one VRF, so the two
answer the same: `{sid, behavior, state}` for End.DT46, a list of those
with `family` under `srv6: per_af`, and no key for a VRF that gives out
no SID. **`state` is beside the design's two keys**, since a SID that
is not installed is not sent, and the row should say so where it is
read. Before the locator is known `sid` is nil and `state` is `none`.
`show vrf`, the text form, does not print it.

**The global table's rows carry the SID too.**
`Rib::View` puts `srv6` on a path row whose route carries an L3 Service
TLV, read with `Srv6Service` and no label field, so `show.routes`,
`show.rib` and `show.adj_in` give a received route's SID, and
`show.adj_out` the one a route was sent with, since the Router's
`decorate:` hook writes it into the Adj-RIB-Out. A `show.fib` row has
the SID its prefix was installed toward. A route bgp4rd originates has
the global SID it is sent with in `show.routes` and `show.rib`
(`Speaker#originated_srv6`), as the VPN own row has since #448: the
Loc-RIB route carries no Prefix-SID, since the SID is added per
neighbor on the way out. `srv6_pe_netns_test.rb` reads all four from
two running PEs.

## Out of scope

- EVPN over SRv6 (section 6): its own spec, later (Scope).
- End.DX4 and End.DX6 allocated by bgp4rd; per-prefix SIDs.
- SR Policy, color, binding SIDs.
- uSID, flex-algo steering, SRH HMAC.
- BGP-LS for SRv6 (RFC 9514).
- MVPN over SRv6 (section 2: outside RFC 9252 too).
- Leaking SRv6 routes between VRFs on one PE.

## Questions for the owner, answered

Each has the recommended answer first. Approved on 2026-12-01 with no
separate answers, so each takes the recommended one.

1. **Who owns the locator?** *Recommended: isisd.* bgp4rd reads it by
   name from `show.srv6` and allocates functions from a range of its own
   (`functions`, default 0xe000, 4096), refusing one isisd holds; a
   static `locator: {prefix, structure}` for a node with no isisd. The
   alternatives are in "Who owns the locator".
2. **Transposition by default?** *Recommended: yes*, as section 4
   RECOMMENDS and as FRR 10.7.1 sends, with `transposition: false` to
   send the whole SID and label 3. Receiving takes both either way.
3. **Does a SID that resolves only through a default route count as
   resolvable?** *Recommended: no.* Section 5 asks resolvability "as per
   [RFC4271]", and a default route makes every SID resolvable, which is
   what the check is for. What FRR does here was not measured.
4. **End.DT46 or End.DT4 and End.DT6 per VRF by default?** *Recommended:
   End.DT46*: one SID and one kernel route per VRF, taken by FRR for both
   families (measured). `per_af` gives FRR's own default.
5. **H.Encaps or H.Encaps.Red by default?** *Recommended: H.Encaps
   (`encap`)*, FRR's default, with an SRH holding the one SID; End.DT46
   took both (measured), so `encap.red` is an option, not a risk.
6. **The global IPv4 table needs a VRF device on table 254. Does the lab
   make it, or bgp4rd?** *Recommended: the lab*, as it makes every VRF
   device today, and bgp4rd checks it and names it in the log. The
   device has no interface and the main table was unchanged with it
   (measured).
7. **The malformed-TLV action is treat-as-withdraw. GoBGP 4.10.0 does
   attribute discard and 3.23.0 accepts. Does bgp4rd follow the RFC?**
   *Recommended: yes*, as every family's validation does; the matrix
   records the two GoBGP answers.
8. **Where does EVPN over SRv6 go?** *Recommended: its own spec after
   this one is built*, starting from route type 5 if anything, since the
   kernel has no End.DT2U or End.DT2M for MAC-VRFs (measured).
