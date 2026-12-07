# EVPN in bgp4rd over SRv6

Status: approved by the owner on 2026-12-04 (bgp4r #453), its eight
questions taking the recommended answers. Nothing here is built yet;
pull request 0, vtep4r's SRv6 edge, comes first.

This is the rest of RFC 9252 after `docs/design/srv6-services.md`, which
built BGP services over SRv6 for L3VPN and the global table (bgp4r #434
to #451; routescope's views #471 to #475). That spec left EVPN over SRv6
(section 6) to a spec of its own (its question 8). It builds on three
built specs:

- `docs/design/evpn.md`: MAC-VRFs, the EVPN table, the exporter and the
  reflector, with vtep4rd as the data plane over VXLAN;
- `docs/design/evpn-mpls.md`: the same over MPLS, a second encapsulation
  in vtep4rd, two labels per MAC-VRF;
- `docs/design/srv6-services.md`: the locator, the functions block,
  `Daemon::Srv6`, the codec of TLV 5 and TLV 6, transposition, the
  resolvability check.

RFC 9252 was read for this in full (rfc-editor.org text, 2026-12-03), with
RFC 8986 sections 4.9 to 4.12 and its behaviour registry (section
10.2.2). What the kernel, FRR and GoBGP do was measured on ospflab on
2026-12-03; the commands are in "Measured" and the kernel's script at the
end.

## The problem

```
                 AS 65000, IS-IS L2, IPv6 core with SRv6 locators
  h1 ---- pe1 ------------------ p ------------------ pe2 ---- h2
          isis4r, bgp4rd,        isis4r               isis4r, bgp4rd,
          vtep4rd                                     vtep4rd
          locator fc00:0:1::/48                       locator fc00:0:2::/48
          MAC-VRF 100:                                MAC-VRF 100:
            End.DT2U fc00:0:1:e010::                    End.DT2U fc00:0:2:e010::
            End.DT2M fc00:0:1:e011::                    End.DT2M fc00:0:2:e011::
            \______ iBGP EVPN, Prefix-SID TLV 6 (L2 Service) ______/

  h1 -> h2's MAC: pe1 sends IPv6 fc00:0:1::1 > fc00:0:2:e010::, Next Header 143 [ h1's frame ]
  h1 broadcast:   pe1 sends one copy to each remote End.DT2M SID, fc00:0:2:e011::
  pe2:            the SID tells the MAC-VRF; unicast is looked up, BUM is flooded
```

Over VXLAN a PE tells the far PE a VNI; over MPLS a label; over SRv6 an
IPv6 address, the service SID. The far PE sends the Ethernet frame inside
an outer IPv6 header whose destination is that SID and whose Next Header
is 143, Ethernet (RFC 8986 section 10.1), and the core routes it to the
egress PE's locator like any IPv6 packet. RFC 9252 section 6 allows
H.Encaps.L2 or H.Encaps.L2.Red; with one SID the reduced form carries no
SRH, and that is the packet vtep4rd sends.

bgp4rd has to:

1. give each MAC-VRF two SIDs from its locator, End.DT2U for known unicast
   and End.DT2M for BUM (RFC 9252 sections 6.2 and 6.3);
2. make the kernel deliver packets to those SIDs to vtep4rd;
3. send its type 2 and type 3 routes with an SRv6 L2 Service TLV, an
   IPv6 next hop, and the label fields section 6 asks for;
4. read the same from the far PE, put the SID back together, check it
   resolves (section 6's MUST), and tell vtep4rd where each MAC and each
   flood copy goes.

## Scope

**In:**

- **MAC-VRFs over SRv6, single-homed**, route types 2 (MAC only, as
  `evpn.md` decision 5) and 3, ingress replication: End.DT2U and End.DT2M
  per MAC-VRF (RFC 9252 sections 6.2.1 and 6.3, RFC 8986 sections 4.11
  and 4.12). The same MAC-VRF, table, MAC Mobility, duplicate handling and
  reflector as over VXLAN and MPLS.
- **Receiving every behaviour as section 3.1 allows**: a type 2 route
  whose L2 SID is End.DX2 (section 6.2.1 allows it) is sent to like an
  End.DT2U one, and an unknown behaviour is not invalid.
- **Transposition both ways**, into the 24-bit label fields of RFC 7432
  (section 3.2.1: "the size is 24 bits in [RFC7432]"), and the untransposed
  form with Implicit NULL, `0x000030` (sections 6.1.2, 6.2, 6.3).
- The codec's findings, `BGP::Fault::SRV6`'s EVPN cases, bgp4r-sim's
  generator, a lab and the GoBGP interop test, as routescope's
  `docs/design/protocol-conventions.md` asks.

**Not in this spec:**

- **Multihoming**: route types 1 and 4, the ESI label, Arg.FE2 and split
  horizon (sections 6.1.1, 6.3's last paragraphs, 6.4). `evpn.md` leaves
  multihoming out for every encapsulation; this spec sends Argument
  length 0 (section 3.2.1: "the AL MUST be set to 0 for SIDs where the
  Argument is not applicable").
- **EVPN-VPWS**, type 1 per EVI with End.DX2, End.DX2V or End.DT2U
  (section 6.1.2).
- **Route type 5 over SRv6** (section 6.5, End.DT4, End.DT6, End.DT46):
  `evpn.md` has no type 5 for any encapsulation (question 4).
- **An L3 Service SID on a type 2 route** (section 6.2.2, MAC and IP):
  type 2 is MAC only (`evpn.md` decision 5).
- uSID (RFC 9800), flex-algo steering, SR Policy: as in
  `srv6-services.md`.

## What RFC 9252 asks for EVPN, in short

From the sections named; a reminder, not a substitute for reading them.

- **Section 6**: route types 1, 2, 3 and 5 carry SRv6 Service SIDs; 4, 6,
  7 and 8 do not (6.4, 6.6). The egress PE "sets the BGP next hop to one
  of its IPv6 addresses", which "MAY be covered by the SRv6 Locator". The
  ingress PE "MUST perform a resolvability check for the SRv6 Service
  SID". The frame goes with H.Encaps.L2 or H.Encaps.L2.Red.
- **Type 2, section 6.2**: the L2 Service TLV goes with Label1, and an
  optional L3 Service TLV with Label2. For MAC only (6.2.1) the behaviour
  "SHOULD be one of these: End.DX2 or End.DT2U". Label1 carries "the
  whole or a portion of the Function part" when transposed, else Implicit
  NULL in its high 20 bits, `0x000030`; "Transposition Length MUST be less
  than or equal to 24 and less than or equal to the FL".
- **Type 3, section 6.3**: the PMSI Tunnel attribute's Flag is 0, its MPLS
  label field carries the function when ingress replication is used and
  transposition is, its Tunnel Identifier "is the IP address of egress
  PE". The L2 Service SID's behaviour "SHOULD be End.DT2M".
- **Section 7**: "If multiple instances of the SRv6 L2 Service TLV are
  encountered, all but the first instance MUST be ignored"; a malformed
  Service TLV is treat-as-withdraw; a SID whose transposition is
  impossible makes the path ineligible, which is not an RFC 7606 action.
- **RFC 8986 sections 4.11 and 4.12**: End.DT2U learns the inner source
  MAC, looks up the inner destination MAC in the SID's L2 table, and
  floods when it is unknown; End.DT2M learns and floods "via all L2 OIFs
  excluding those associated with the identifier Arg.FE2". Code points:
  End.DX2 21, End.DX2V 22, End.DT2U 23, End.DT2M 24 (section 10.2.2).
  The two sections call each other's parent behaviour differently in the
  prose and the pseudocode; nothing here depends on it.

## Measured

### The kernel

Linux 7.0.0-43, iproute2 6.19, in network namespaces: an ingress A, an
egress B with a bridge and two hosts h2 and h3 behind it. A sends IPv6
Next Header 143 to B's SIDs from a raw socket. The script is at the end.

| Case | Result |
| --- | --- |
| `seg6local action End.DT2U`, `End.DT2M`, `End.DX2V` | refused: `"action" value is invalid` |
| `seg6local action End.DX2 oif bh2` | accepted; a frame to h2's MAC and a broadcast both reach h2 only |
| `seg6local action End.DX2 oif br0` | accepted; the bridge switches: h3's MAC to h3 only, an unknown MAC and a broadcast to h2 and h3 |
| the same, the remote source MAC | not learned in `bridge fdb` |
| no `seg6local`; `ip -6 route add local SID/128 dev lo`; a raw socket of Next Header 143 | the socket gets the Ethernet frame whole |
| one raw socket, two `local` SIDs, `IPV6_RECVPKTINFO` | each packet says which SID it was sent to; a packet to a third address is not delivered |
| A's raw socket sending to the SID | the kernel writes the IPv6 header and routes it by A's table; on the wire `fc00:12::1 > fc00:0:2:e001::` with the frame after the header |
| `seg6 mode l2encap` on a route | accepted, but it encapsulates a routed packet's MAC header; nothing sends a bridged frame through it |
| a 1461-octet frame on a 1500-octet link, by default and with `IPV6_DONTFRAG` | sent, as IPv6 fragments (`frag (0\|1448)` on the wire) |
| the same with `IPV6_MTU_DISCOVER` `IPV6_PMTUDISC_DO` | refused: `Message too long` |

So:

- **The kernel has no End.DT2U and no End.DT2M**, which is what
  `srv6-services.md` measured with `ip -6 route help`, now checked by
  trying them. It has End.DX2 only.
- **End.DX2 into a Linux bridge behaves as End.DT2U and End.DT2M would
  at the egress**, less the learning of the remote source, which EVPN
  does in the control plane anyway. But the kernel has **no ingress**: no
  bridge port sends a frame into SRv6. So a kernel data plane would still
  need something in user space for the ingress.
- **A user-space data plane needs no `seg6local` at all.** A `local`
  route per SID and one raw socket of Next Header 143 receive every
  service SID's frames, told apart by destination address; a raw socket
  sends, and the kernel's own route to the far locator carries it. No
  label stack to build, no gateway MAC to read, unlike MPLS.
- **The ingress must stop fragmentation itself**: `IPV6_DONTFRAG` does
  not, on a raw socket; `IPV6_PMTUDISC_DO` does. An EVPN frame cut into
  IPv6 fragments is reassembled by the egress kernel before a raw socket
  sees it, so it works, slowly; refusing it and counting it is the honest
  answer, as a VXLAN VTEP drops what does not fit.

### FRR

**FRR 10.7.1 has no EVPN over SRv6.** Its bgpd has SRv6 SID configuration
for L3VPN only (`sid vpn export`, `sid vpn per-vrf export`); its bgpd and
zebra carry none of the strings End.DT2U, End.DT2M or End.DX2. **FRR
master** (`quay.io/frrouting/frr:master`, 10.9.0-dev, built 2026-11-22)
names the four L2 behaviours in bgpd and has no configuration command for
EVPN SIDs that a search of its strings found.

**What FRR 10.7.1 does with an SRv6 PE's routes**, in a container with
zebra and VNI 100 on a VXLAN device (`advertise-all-vni`, Route Target
65000:100): bgp4r sent a type 3 with End.DT2M and a type 2 with End.DT2U,
next hop `fc00:0:9::1`, transposed, no Encapsulation community.

- Both routes valid and best; the Prefix-SID is not shown anywhere.
- Label1 `0xe00100`, the function at the top of the field, read as **VNI
  14680320**; the PMSI label as 14680576.
- **zebra made `fc00:0:9::1` a remote VTEP of VNI 100** (`flood: HER`) and
  put the MAC behind it (`extern_learn master br100`).

So FRR is no peer for this, either plane, and an FRR VXLAN leaf that
shares a Route Target with an SRv6 MAC-VRF takes its routes for VXLAN
ones. That is what `evpn-mpls.md` measured for MPLS (its "check of FRR"),
and the rule is the same: keep their Route Targets apart.

### GoBGP

3.23.0 and 4.10.0, the same routes:

- **Both hold both routes and print them with next hop `fictitious` and
  no attributes at all**, the Route Target and the PMSI Tunnel included.
  The same routes without the Prefix-SID print every attribute and the
  IPv6 next hop. So the client cannot render a path with an L2 Service
  TLV; it logs nothing.
- **The daemon keeps them**: with GoBGP between two bgp4r speakers (the
  shape of `attr_set_gobgp_test.rb`), the far speaker received both
  routes with ORIGIN, AS_PATH, the Route Target, the PMSI Tunnel and the
  Prefix-SID **byte for byte**, label fields unchanged, no finding and no
  gap. Over eBGP GoBGP set itself as next hop and kept the SID, where
  section 2 says the TLVs "SHOULD be updated with the locally allocated
  SRv6 SID information"; it has no SRv6 to update them with.
- **Its client cannot originate one**: `global rib add -a evpn` takes no
  SRv6 option for any route type in 4.10.0. Its API has the types
  (`SRv6L2ServiceTLV`).

So GoBGP is a transit check (a reflector between two bgp4rd PEs), not a
reader of our SIDs.

## What exists

**In bgp4r**, at master `8d7c919`:

- The codec reads and writes TLV 6 (`Prefix_sid::Srv6_l2_service`), and
  `validation.rb`'s section 7 checks walk TLVs 5 and 6 alike
  (`srv6_service_tlv?`). `BGP::Srv6.transpose` and `compose` take a
  `width:`, 20 or 24.
- `Daemon::Srv6` owns the locator (from isisd or static), hands out
  functions from `functions:` in configuration order (exporting VRFs,
  then the global table), installs each SID and reads it back at each
  sync, and answers `show.srv6_sids`. `Srv6::Reach` is the resolvability
  check (`ip route get fibmatch`, a default route not counting).
- MAC-VRFs (`Rib::Macvrfs`) with `encapsulation: vxlan | mpls`, the EVPN
  table and exporter, the reflector, and vtep4rd's orders.
- **A gap this spec has to close**: an MPLS MAC-VRF takes a route with no
  Encapsulation community (`evpn-mpls.md`, Receiving), so it would take
  an SRv6 PE's route and read the transposed function as a label. A VXLAN
  MAC-VRF already keeps such a route and does not install it (`evpn.md`,
  Receiving, step 7).

**In vtep4r**, at master `cb440fe`: bridge domains with `encap: vxlan |
mpls`, host ports as raw sockets, a UDP edge and an MPLS edge (core
devices read for EtherType 0x8847), `Transport` resolving each remote PE,
and the API bgp4rd drives (`vni.add`, `vni.labels`, `mac.add`,
`vni.flood.add`, `show.vnis`, `show.transport`, events).

## Decisions

Each was the draft's choice, and the owner approved all seven on
2026-12-04.

### 1. The data plane is vtep4rd, with an SRv6 edge

A third encapsulation in vtep4rd, `srv6`, beside `vxlan` and `mpls`. Its
bridge domains, MAC table, ports, events and API stay. The kernel cannot
be the data plane: no End.DT2U or End.DT2M, and no ingress at all
(measured). End.DX2 into a Linux bridge would give the egress half and
leave the ingress to user space anyway, with two bridges to keep in step.

An SRv6 bridge domain is always `evpn` mode, as an MPLS one is: remote
MACs come from bgp4rd. (A packet over SRv6 does say which PE sent it, in
its source address, but learning from it is what EVPN replaces.)

### 2. The egress: a `local` route per SID, one raw socket

bgp4rd allocates the two SIDs of each SRv6 MAC-VRF and installs each as
`ip -6 route replace local SID/128 dev lo proto bgp` in its own
namespace, reads it back at each sync, and lists it in `show.srv6_sids`
as it does a VRF's `seg6local` SID. vtep4rd opens one raw socket of Next
Header 143 with `IPV6_RECVPKTINFO` and maps the destination address to a
bridge domain and to unicast or BUM. A frame to a SID it does not know is
dropped and counted. This keeps the locator and every SID in one place,
`Daemon::Srv6`, as `srv6-services.md` question 1 decided (question 2).

### 3. The ingress: vtep4rd sends to the far SID; the kernel routes

For a known remote MAC, vtep4rd sends the frame from its raw socket to
the remote PE's End.DT2U SID; for BUM, one copy to each remote End.DT2M
SID of the bridge domain (ingress replication). The source address is the
PE's (`srv6: next_hop`, else `local_address`), bound on the socket. The
kernel's route to the far locator does the rest, so a core change moves
the traffic without vtep4rd reading anything. The socket sets
`IPV6_PMTUDISC_DO`: a frame that does not fit is dropped and counted, not
fragmented (question 6).

`show.transport` for an SRv6 bridge domain gives each remote SID's
`ip -j route get fibmatch` answer (prefix, gateway, device) and whether it
resolves, read every second, so a person sees what bgp4rd's resolvability
check sees.

### 4. Two SIDs per MAC-VRF, from the srv6: block

End.DT2U for unicast (Label1 of each type 2 route), End.DT2M for BUM (the
type 3 route), each a function from `srv6: functions:`, **after** the
VRFs' and the global table's, so the SIDs a PE gives out today do not
move when a MAC-VRF is added. A MAC-VRF with `encapsulation: srv6` needs
an `srv6:` block; start refuses it otherwise. Argument length 0.

### 5. Transposition as the srv6: block says

`srv6: transposition: true`, the default, transposes the function into
the 24-bit label field at its top, as `srv6-services.md` measured FRR
place it in a 20-bit one (FRR sends no EVPN, so this placement is RFC
9252's text and ours: "the bits [...] shifted into an MPLS Label field"
read left aligned in 24 bits). Measured here: function `0xe001` gives the
field `0xe00100`, which GoBGP and FRR each read whole as 14680320.
`transposition: false` sends the whole SID and `0x000030`.

### 6. No Encapsulation community; each MAC-VRF refuses the others' routes

RFC 9252 defines no Encapsulation community for SRv6, and section 6
identifies the service by the L2 Service TLV. So a route of an SRv6
MAC-VRF carries none, and on receipt:

- an SRv6 MAC-VRF takes only a route with an L2 Service TLV; one without
  is `invalid` `encapsulation`;
- a VXLAN or MPLS MAC-VRF sets aside a route with an L2 Service TLV as
  `encapsulation` (new for MPLS: the gap above);
- an SRv6 MAC-VRF's routes go only to neighbors with `srv6: true`, the
  per-neighbor control of section 3.2.1 that `srv6-services.md` built for
  L3VPN. A neighbor without it gets none of them: there is no label to
  fall back to.

### 7. Resolvability and section 7, as for L3VPN

A received route whose SID does not resolve is ineligible,
`srv6_sid_unreachable`; one section 7 makes unusable is `srv6_sid_invalid`
(a Transposition Length over 24 or over the Function length, offset and
length past the SID). The EVPN table's decision takes the same
`ineligible` hook the VPN table does, and `Srv6::Reach` asks again every
2 seconds.

## The design

### Configuration

```yaml
local_address: fc00:0:1::1
srv6:
  locator: main                      # srv6-services.md's block, unchanged
  next_hop: fc00:0:1::1
macvrfs:
  - vni: 100                         # the bridge domain's number in vtep4rd
    encapsulation: srv6              # vxlan, the default, mpls or srv6
    rd: 10.255.0.1:100
    import: [65000:100]
    export: [65000:100]
neighbors:
  - address: fc00:0:9::1
    remote_as: 65000
    capabilities: [{mbgp: [25, 70]}]
    srv6: true
```

`vni:` stays the key, as `evpn-mpls.md` question 2 decided for MPLS; it is
never on the wire over SRv6 either.

### Receiving

`evpn.md`'s steps 4 to 8, with these changes for an SRv6 MAC-VRF:

- Step 7, the encapsulation: the route must carry an L2 Service TLV.
- Step 6, the VNI: none to match. The first L2 Service TLV's first SID
  Information is the remote SID, composed with Label1 (type 2) or the
  PMSI label (type 3) when transposed, through `Srv6Service.of` with a
  24-bit field.
- A type 3 still needs Ingress Replication.
- The SID resolves, and passes section 7, or the path is ineligible.

`show.evpn` rows gain `srv6`, in `show.vpn`'s shape; `show.macvrf` a
remote MAC's `sid`; `show.macvrfs` the MAC-VRF's two SIDs and each
remote PE's End.DT2M SID.

### Exporting

As `evpn.md`'s, with: next hop and type 3 Originating Router's IP the
PE's IPv6 address (`srv6: next_hop`); the PMSI Tunnel's identifier the
same address; Label1 and the PMSI label the transposed function or
`0x000030`; the L2 Service TLV with End.DT2U on type 2 and End.DT2M on
type 3, with its SID Structure; no Encapsulation community. MAC Mobility,
duplicates, the hold and the reflector unchanged. The reflector passes
the TLV on untouched (next hop unchanged, section 2).

### vtep4rd's API

- `vni.add` takes `encap: srv6` and `sids: {unicast:, bum:}`; bgp4rd sets
  them with `vni.sids` at each sync, as it sets labels.
- `mac.add` and `vni.flood.add` take a `sid`: the remote PE's, whole.
- `show.vnis` gains the SIDs; `show.macs` the SID; `show.transport` the
  route to each remote SID; `show.counters` the frames dropped for size
  and for an unknown SID.

## Built to the conventions

routescope's `docs/design/protocol-conventions.md`, part by part:

- **Codec**: TLV 6 exists. New: the EVPN label fields read and written
  as 24-bit transposition fields, a unit test per section 6 figure.
- **Findings**: section 7's cases are already in `validation.rb` for TLV 6
  as for TLV 5, a second instance included. New: tests that hold that on
  EVPN routes, and that a TLV 6 on route type 4 is no finding (6.4 says
  none is sent; nothing makes it malformed).
- **Faults**: `BGP::Fault::SRV6` gains EVPN cases: a type 2 with a
  Transposition Length of 25, one with TLV 6 cut short, one with TLV 5
  where TLV 6 belongs, a type 3 with a PMSI label but no TLV 6.
- **bgp4r-sim**: an `srv6` key on an EVPN spec, as on a VPN spec (pull
  request 6 of `srv6-services.md`), a SID per MAC-VRF.
- **Coverage**: `coverage_matrix.rb` gains the EVPN SRv6 verdicts.

## Labs

**`evpn-srv6-ruby`, in routescope**: `srv6-l3vpn-ruby`'s isis4r SRv6
core, with bgp4rd and vtep4rd on pe1 and pe2, bgp4rd on p as the
reflector, and two hosts. Scenarios: first ping, a remote MAC, a MAC
move, a duplicate, the p link down with a second path, each run twice
with times.

**Interop**: control plane only, GoBGP as a reflector between two bgp4rd
SRv6 PEs over loopback: it must pass both TLVs on byte for byte. No data
plane interop exists in a released router (FRR 10.7.1 has none; FRR
master names the behaviours only), so none is a lab (question 8).

## What routescope will need

- `evpn_routes` gains the SID and `encap` `srv6`; `evpn_macs` a remote
  MAC's SID; `evpn_transport` the route to each remote SID.
- `srv6_sids` rows with End.DT2U and End.DT2M, and the MAC-VRF as their
  context.
- The `evpn-srv6-ruby` lab, its CI lane and its gate; scenario keys for a
  MAC's SID.

## Pull requests

0. **vtep4r: the SRv6 edge.** `encap: srv6`, the raw socket both ways,
   `IPV6_PMTUDISC_DO`, `vni.sids`, `sid` on `mac.add` and
   `vni.flood.add`, `show.transport` for SIDs, counters; the measurements
   above as tests in network namespaces.

   **As built, vtep4r #24.** As above, with `srv6: { source: }` in
   vtep4rd's file for the address it sends from, `show.sids`, and
   `encap` on every `show.transport` row. vtep4r `docs/srv6.md`.
1. **bgp4r: SRv6 MAC-VRFs.** `encapsulation: srv6`, the two SIDs and
   their `local` routes in `Daemon::Srv6`, receiving and exporting,
   decision 6 for all three encapsulations, the resolvability check,
   vtep4rd's orders, the views.

   **As built.** As above, and three things the design did not say:
   - An IPv6 Ingress Replication Tunnel Identifier read back as hex,
     where `Pmsi_tunnel` read only a 4-octet one as an address. It reads
     16 octets as IPv6 now (RFC 6514 section 5, RFC 6515 section 4.2).
   - `show.evpn` rows, received and our own, carry `srv6` in show.vpn's
     shape; `show.srv6_sids` rows of a MAC-VRF carry `macvrf`.
   - `test/functional/lab/evpn_srv6_netns_test.rb` runs two bgp4rd and
     two vtep4rd, the real program, in network namespaces and pings
     across MAC-VRF 100. CI checks vtep4r and datalink-socket out beside
     bgp4r for it, as bfd4r is.
2. **bgp4r: faults, generator, interop.** The `BGP::Fault::SRV6` EVPN
   cases, bgp4r-sim's EVPN `srv6` spec, the GoBGP transit test,
   `coverage_matrix.rb`.

   **As built.** As above, and what the building settled:
   - Four EVPN cases in `BGP::Fault::SRV6`, each a type 2 or 3 route
     (`Fault.srv6_update` builds it, the field 0xe00000):
     `srv6_evpn_transposition_too_long` (25 bits, ineligible),
     `srv6_evpn_sid_info_short` (treat-as-withdraw),
     `srv6_evpn_l3_tlv` and `srv6_evpn_type3_no_tlv` (no L2 service).
     bgp4r-sim's `fault` takes `mac` for them and refuses `prefixes`.
     `srv6_fault_frr_test.rb` and `srv6_fault_gobgp_test.rb` skip them,
     since their sessions are VPN-IPv4.
   - `srv6` on an `evpn` spec, types 2 and 3: a SID per EVI, End.DT2U
     or End.DT2M unless the block names a behaviour, the function at
     the top of the 24-bit field or Implicit NULL, `expected` with the
     SID whole. It stands in for `label`, `pmsi_label` and `vni`.
   - `test/functional/lab/evpn_srv6_gobgp_test.rb`: two bgp4r speakers
     with gobgpd between them, eBGP, as `attr_set_gobgp_test.rb`, and not
     a reflector between two bgp4rd, which is the shape the measurement
     above used. Generated routes cross byte for byte on 3.23.0 and
     4.10.0, with GoBGP as next hop. Of the fault cases, neither drops a
     route, and they differ on one: 4.10.0 takes a cut-short SID
     Information's Prefix-SID off (attribute discard), 3.23.0 passes it
     on as it came. Neither is section 7's treat-as-withdraw.
3. **routescope:** the views above, `evpn-srv6-ruby` and its CI lane.
   Built as routescope #489, with its gate in CI. Recording bgp4rd's
   answers for it found two things `show.evpn` had wrong, fixed in
   bgp4r #457: a received SRv6 row read the SID's function as a VNI
   and a label, and our own type 2 named its next hop as originator
   where a received one names the PE's router ID.

## Tests

- Unit: the 24-bit transposition both ways, against the measured
  `0xe00100`; the SIDs after the VRFs' and the global table's; decision 6
  for each pair of encapsulations; the routes an srv6 and a plain
  neighbor get; vtep4rd's orders.
- Functional: two bgp4rd on loopback with a fake vtep4rd, as
  `evpn_daemon_test.rb`, over SRv6 MAC-VRFs.
- Network namespaces: two bgp4rd PEs and two vtep4rd, as
  `srv6_pe_netns_test.rb`, pinging across a MAC-VRF.
- vtep4r: the edge in namespaces against the kernel, as measured.
- Lab: the gate.

## Gate

On `evpn-srv6-ruby`:

- h1 pings h2. A capture on p shows `pe1 > pe2's End.DT2U SID`, Next
  Header 143, h1's frame.
- Each PE floods to the other from the type 3 route alone.
- A frame one octet too large is dropped and counted, not fragmented.
- p's link down with a second path: traffic moves, in a time recorded.
- `mac-move` and `duplicate`, as on `evpn-ruby`.

## Out of scope

- Multihoming, Arg.FE2 and split horizon; VPWS; type 5; the L3 SID on
  type 2 (Scope).
- A SID per MAC (section 9.2.1's other allocations, read over SRv6).
- The kernel as data plane, unless a kernel gains End.DT2U and End.DT2M.

## Questions for the owner

Answered on 2026-12-04: the owner approved the spec, so each question
takes its recommended answer.

1. **vtep4rd as the SRv6 data plane** (decision 1), rather than the
   kernel's End.DX2 into a Linux bridge plus a user-space ingress.
   *Recommended: vtep4rd, one bridge for all three encapsulations.*
2. **Who installs the `local` SID routes**: bgp4rd's `Daemon::Srv6`
   (decision 2), or vtep4rd. *Recommended: bgp4rd, which owns the
   locator and already reads its SIDs back.*
3. **Transposition**: follow `srv6: transposition:` (decision 5), or
   always send the whole SID for EVPN since no released router reads our
   EVPN SIDs. *Recommended: follow the block, RFC 9252 section 4's
   RECOMMENDED form.*
4. **Route type 5 over SRv6** in this spec. *Recommended: no. `evpn.md`
   has no type 5 for any encapsulation; it is a spec of its own, and its
   SIDs would be `srv6-services.md`'s End.DT4, End.DT6, End.DT46.*
5. **No Encapsulation community** on an SRv6 route, identified by TLV 6
   (decision 6). *Recommended: none.*
6. **A frame too large**: dropped and counted (`IPV6_PMTUDISC_DO`), or
   fragmented. *Recommended: dropped and counted.*
7. **`encapsulation: srv6`** as the key's value, beside `vxlan` and
   `mpls`. *Recommended: yes.*
8. **Interop**: GoBGP as a transit reflector only, and no FRR lab until
   a released FRR has EVPN over SRv6 (the owner's rule of 2026-11-22 for
   Unreachability). *Recommended: yes.*

## The measurement's script

`measure.sh`, run as root on ospflab; `send143.py` beside it.

```python
# send143.py SID DSTMAC SRCMAC TAG: one IPv6 packet, Next Header 143,
# whose payload is an Ethernet frame carrying TAG; the kernel writes the
# IPv6 header.
import socket, sys
sid, dst, src, tag = sys.argv[1:5]
mac = lambda m: bytes.fromhex(m.replace(':', ''))
frame = mac(dst) + mac(src) + b'\x88\xb5' + tag.encode().ljust(46, b'\0')
s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, 143)
s.sendto(frame, (sid, 0))
```

```bash
#!/bin/bash
# EVPN over SRv6 on the Linux kernel: ingress A, egress B, hosts h2 and h3 behind B's bridge.
D=$(dirname $0); P=es6
ns() { ip netns exec $P-$1 "${@:2}"; }
cleanup() { for n in a b h2 h3; do ip netns del $P-$n 2>/dev/null; done; }
cleanup; trap cleanup EXIT
for n in a b h2 h3; do ip netns add $P-$n; ns $n ip link set lo up; ns $n sysctl -qw net.ipv6.conf.all.forwarding=1; done
ip link add ab netns $P-a type veth peer name ba netns $P-b
ns a ip link set ab up; ns b ip link set ba up
ns a ip -6 addr add fc00:12::1/64 dev ab nodad; ns b ip -6 addr add fc00:12::2/64 dev ba nodad
ns a ip -6 route add fc00:0:2::/48 via fc00:12::2
ns b ip link add br0 type bridge; ns b ip link set br0 up
for h in h2 h3; do
  ip link add b$h netns $P-b type veth peer name eth0 netns $P-$h
  ns b ip link set b$h master br0 up; ns $h ip link set eth0 up
done
H2=$(ns h2 cat /sys/class/net/eth0/address); H3=$(ns h3 cat /sys/class/net/eth0/address)
for act in End.DT2U End.DT2M End.DX2V; do                      # refused
  ns b ip -6 route add fc00:0:2:e0ff::/128 encap seg6local action $act table 100 dev ba
done
ns b ip -6 route add fc00:0:2:e001::/128 encap seg6local action End.DX2 oif bh2 dev ba
ns b ip -6 route add fc00:0:2:e002::/128 encap seg6local action End.DX2 oif br0 dev ba
ns b ip -6 route add local fc00:0:2:e003::/128 dev lo          # for a raw socket of Next Header 143
cap() { ns $1 timeout 3 tcpdump -l -nn -e -i eth0 ether proto 0x88b5 & }
send() { ns a python3 $D/send143.py $1 $2 02:00:00:00:00:aa "$3"; }
cap h2; cap h3; sleep 0.5                                       # End.DX2 to one port
send fc00:0:2:e001:: $H2 dx2-unicast; send fc00:0:2:e001:: ff:ff:ff:ff:ff:ff dx2-bcast; wait
cap h2; cap h3; sleep 0.5                                       # End.DX2 into the bridge
send fc00:0:2:e002:: $H3 br-to-h3; send fc00:0:2:e002:: 02:00:00:00:00:99 br-unknown
send fc00:0:2:e002:: ff:ff:ff:ff:ff:ff br-bcast; wait
ns b bridge fdb show br br0 | grep -i 02:00:00:00:00:aa || echo 'remote source not learned'
```

The raw socket's receive side, `IPV6_RECVPKTINFO`, and the MTU cases are
each a few lines of Python with the same topology, `socket.recvmsg` for
the first and `setsockopt(IPPROTO_IPV6, 23, 2)` (`IPV6_MTU_DISCOVER`,
`IPV6_PMTUDISC_DO`) for the second.
