# bgp4rd and bgp4r-sim

Two programs built on the bgp4r library: a BGP daemon and a route
injector. Both ship in the gem and in the image, both run standalone, and
routescope drives them through the same APIs a person uses.

This document owns the programs: what they do, what they need, their
configuration, their command lines and the JSON they answer with.
`docs/routescope-labs.md` owns the integration: the drivers, the
inspector tables, the map and the labs. Neither repeats the other.

**Status: all four commands built, every subcommand with them, and
nothing in the method table is a design any more.** `bgp4r`, the
umbrella, has `capture`, `sim`, `routegen`, `lab new` and `version`, in
`exe/bgp4r` over `bgp/capture/` and
`bgp/sim/`, so the Capture section at the end of this document is no
longer a design. **`bgp4rd` and `bgp4r-cli` exist**, in `exe/` over
`bgp/daemon/`: the process, the configuration file, the control socket,
the request envelope, every `show.` method, the event stream, the
`peer.` and `route.` methods that change something, and **the candidate
configuration**, in `bgp/daemon/config.rb` and
`bgp/daemon/candidate.rb`. **`bgp4r-sim` exists too**, in `exe/` over
`bgp/sim/`, with every read and every action of its HTTP API and with
routegen folded into it three ways, so everything from the
`bgp4r-sim, the injector` heading on is built rather than designed.

**`config.*` was the last design and the table named three of its
methods where a console calls nine.** The nine were read in
routescope's `Drivers::Ospfd` at commit `7eabde1`, the same commit the
request envelope and the page envelope below were read at, and they are
corrected in the method table and written out under "The candidate
configuration". `config.load` is a tenth that no driver calls and a
person does.

**`lab new` was the umbrella's one unimplemented subcommand and it is
built**, in `BGP::Capture::CLI#lab`, with its own section below. So
nothing in this document describes something that does not run.

What exists under all of it is the
library under them, which is most of the work: `bgp/neighbor/` for the
FSM and the session, `bgp/rib/` for the Adj-RIB-In, the decision process,
the Loc-RIB, the export rules, the UPDATE builder, MRAI pacing and the
FIB adapter, `bgp/rib/view.rb` for that state as plain data,
`bgp/events.rb` for the event stream, `bgp/misc/route_generator.rb` for
the generator, and `BGP::Fault::CATALOG` for the faults. **The session
and configuration machinery `lab/speaker.rb` held is in the library
now**, as `bgp/daemon/speaker.rb`, and both programs use it: that file's
header has the decision and the two options it rejected.

## The one principle

**Neither program knows routescope exists.** A console is one more client
of an API a person can use by hand. So every design question here is
answered for the standalone case first, and routescope gets whatever that
produces.

The test of it: every number routescope shows must be reachable with one
command in a terminal, and every action it takes must be a command too.

## Two programs, not one

| | `bgp4rd` | `bgp4r-sim` |
|---|---|---|
| What | a BGP router | an injector and fault source |
| Answers | its sessions, its RIBs, its decision, its FIB | what it has sent, its sessions |
| Takes orders | reload, clear a peer, originate | announce, withdraw, generate, fault, replay, flap |
| Validates on send | never, per Conventions | never, and that is the point |
| Holds a Loc-RIB | yes | no |
| Control plane | a Unix socket, JSON lines | HTTP on the loopback |
| routescope kind | `bgp4r` | `bgp4r-sim` |

**Do not merge them.** A node that both answers and acts has state no
reader can trust mid-scenario, and bgp4r's rule against a global test
switch applies at the lab level for the same reason.

The control planes differ because the uses differ, and both follow
ospfv2. A daemon is operated from a shell, so it gets a socket and a
client, which is `vtysh` and `birdc` ergonomics. An injector is driven by
a page and by a scenario runner, so it gets HTTP, which `docker exec`
reaches with one Ruby line and no client installed.

## What ships

Four commands, matching ospfv2's `ospfv2`, `ospfd` and `ospf-cli`.

| Command | What it is | Status |
|---|---|---|
| `bgp4rd` | the daemon | built, with every API method |
| `bgp4r-cli` | its client, over the socket | built |
| `bgp4r` | the umbrella: `sim`, `routegen`, `capture`, `lab new`, `version`, and `console` from docs/console.md | built, all six |
| `bgp4r-sim` | an alias for `bgp4r sim`, so a container command reads plainly | built |

The gemspec declares all four, and two more: `bgp4r-rtr`, an RPKI cache
(docs/rpki.md), and `bgp4r-bmp`, a BMP station (docs/bmp.md). A subcommand or a method that does not
exist is named in the usage, or in the refusal, as not yet implemented,
so a person asking for one gets the list rather than a backtrace.
**Nothing is left**, so the umbrella's usage names no missing
subcommand; the rule stands for whatever is added next.

```sh
# in the VM
gem install bgp4r
bgp4rd -f /etc/bgp4r/bgp4rd.yml &
bgp4r-cli -c 'show bgp summary'
```

```sh
# in the VM
docker build --target speaker -t bgp4r-speaker .
docker run --rm -v $PWD/sim.yml:/lab/sim.yml bgp4r-speaker \
  exe/bgp4r-sim /lab/sim.yml --api 0.0.0.0:8080
```

The `speaker` stage of the Dockerfile runs any program in the tree, so
it is the injector and the daemon as well and neither has a stage of its
own: a stage whose only difference is a default command is a stage that
can go stale. The Dockerfile says so where that stage is. **No Docker
daemon was reachable where this was written**, so nothing here has been
run in a container; the capture stage carries the same caveat.

The gem declares `logger` and nothing else, which is the library's own
rule. The image adds `tcpdump` and `iproute2`, for `bgp4r capture` and
for the FIB, the way ospfv2's does.

# bgp4rd, the daemon

## Functions

1. **Sessions.** Passive and active, IPv4 and IPv6 transport, any
   capability the library implements. The FSM is `BGP::Neighbor`'s.
2. **Adj-RIB-In per peer**, fed by `rib.attach(neighbor)`, which already
   exists and is already tested over a socket.
3. **Decide.** RFC 4271 section 9.1.2.2 steps a to g, with the RFC 4456
   section 9 CLUSTER_LIST step between f and g. `Decision#best` returns
   the winner, the step that decided it and **why each other path lost**,
   which is the thing no other implementation in a lab can say about
   itself.
4. **Advertise.** The export rules of RFC 4271 section 5.1 and RFC 4456,
   the Adj-RIB-Out per peer, UPDATE packing, and MinRouteAdvertisement
   pacing. `rib.advertise`.
5. **Originate** prefixes from its configuration, and on command.
6. **Install**, optionally. `rib.install(table: N)` puts the Loc-RIB in a
   kernel table through iproute2 and takes it out again on exit.
7. **Answer** a control API, below.
8. **Log and emit events**, so a console has a timeline and a person has
   a reason for every refusal.
9. **Reload** its configuration without dropping sessions it need not
   drop. SIGHUP and `config.commit` are the same code path, and the
   table under "The candidate configuration" says which keys a reload
   can apply, which it applies by bouncing one session, and which it
   refuses.

Items 1 to 6 are wiring, not new protocol code. Items 7 to 9 are new.

## Requirements

**No root in the ordinary case.** It binds its own port, so a lab gives
each speaker one and nothing needs privilege. Port 179 works inside a
container because Docker sets `net.ipv4.ip_unprivileged_port_start=0` in
the container's own namespace. Installing routes needs `CAP_NET_ADMIN`
and is off unless asked for.

**One runtime gem, and the owner's own.** `logger`, and bfd4r, the
owner's BFD gem, brought in by path for `bfd: true` (docs/bfd.md) and
loaded only when a neighbor asks for BFD. Nothing in the daemon may add
another, which rules out a web framework, a JSON gem and an
event-machine. The socket server is `UNIXServer` and one thread per
client, as ospfd's is.

**It must not validate what it sends.** Conventions is explicit and the
daemon does not get an exception. A deliberately wrong UPDATE is a test
override on one object, never a flag on the originator. Validation stays
in `validation.rb` and runs on receive only.

**The session thread must not block.** The decision process and the
export side run on the feed's worker thread, because stalling the event
dispatch thread stops KEEPALIVEs and the session dies on a holdtime
expiry. That is already how `bgp/rib/` is built; the daemon must not
undo it by doing work in an observer.

**Reads are consistent.** `Table#synchronize` is reentrant and public, so
a control-plane read sees one coherent snapshot rather than a RIB
mid-decision.

**Every refusal has a reason a person can read.** `Router#skipped` says
what was not advertised and to whom, `FibInstaller#failed` says what the
kernel refused. Both are already there and both must reach the API: a
route silently not advertised is the hardest thing to see from outside.

**A scale target.** A full table is about a million IPv4 prefixes. The
recorded decision is to share identical attribute sets by their encoded
bytes rather than hold one object per route, and to measure with
`routegen` rather than guess. The daemon inherits that and the API must
not defeat it: `show.routes` and `show.rib` are paged, and no endpoint
builds a million-element array in memory. The page envelope is below.

## Where it is

```
bgp/daemon.rb            requires the rest; not loaded by bgp4r.rb
bgp/daemon/speaker.rb    the sessions, the configuration, the recording,
                         shared with lab/speaker.rb; its header has the
                         decision and the two options it rejected
bgp/daemon/views.rb      what the API answers, as plain data: it merges
                         bgp/rib/view.rb with the session facts a Table
                         has none of
bgp/daemon/control.rb    what it can be told to do: the peer. and route.
                         methods. A file of its own because views.rb says
                         nothing in it validates or decides
bgp/daemon/config.rb     the configuration as set lines, one per leaf:
                         the text show.configuration, config.replace,
                         config.load and config.compare speak. Its
                         header has the decision and the one it rejected
bgp/daemon/candidate.rb  the candidate configuration: what a commit can
                         change live, what it changes by bouncing a
                         session, and what it refuses. A file of its own
                         rather than more methods on control.rb because
                         it holds state and that one does not
bgp/daemon/log_ring.rb   the last lines logged, so show.log can answer
                         them. Its header has the decision and the three
                         things it rejected
bgp/daemon/api.rb        the socket server and the method registry
bgp/daemon/client.rb     the other half of the socket
bgp/daemon/cli.rb        bgp4r-cli, the two forms
bgp/daemon/shell.rb      its operator commands and its prompt
bgp/daemon/server.rb     bgp4rd itself
exe/bgp4rd exe/bgp4r-cli
```

One test file each under `test/unit/daemon/`, and
`test/functional/daemon_test.rb` over the real socket, which is the only
test that can say the two halves of a line agree: every unit test on the
server side reads a request a test wrote and every one on the client
side reads an answer a fake wrote. That is the argument
`test/functional/flow_spec_test.rb` makes for the four NLRI wiring
sites, one layer up.

## Configuration

One YAML file, extending `lab/speaker.rb`'s node file, which is already
documented in `lab/README.md` and already has the session half right.

```yaml
router_id: 10.255.0.1
as: 65000
socket: /run/bgp4r/bgp4rd.sock     # optional
state_file: /tmp/bgp4r-state.json  # optional, for a reader with no socket
log_level: info

neighbors:
  - address: 10.0.10.1
    as: 65010
    connect: true
    hold_time: 30
    description: inj1
    capabilities: [as4_byte, route_refresh, {add_path: [3, 1, 1]}]
    record: routes
  - address: 10.0.30.1
    as: 65000
    route_reflector_client: true   # RFC 4456 section 6; see below
  - address: 10.0.12.2
    as: 65002
    bfd: true                      # a BFD session beside BGP; docs/bfd.md
    ttl_security: 1                # GTSM, RFC 5082: hops away; see below
    password: s3cret               # TCP MD5, RFC 2385; see below
    # or, instead of password, TCP-AO, RFC 5925; see below
    # tcp_ao: {keys: [{send_id: 1, recv_id: 1, key: s3cret}]}
    end_of_rib: true               # RFC 4724 section 2; see below
    refresh_stale_time: 180        # RFC 7313 section 4's bound; see below
    graceful_restart: true         # RFC 4724, a helper only; see below
    long_lived_graceful_restart: {} # RFC 9494, a helper only; see below

originate:
  - prefixes: [10.255.0.0/24]
    med: 10
    communities: ['65000:1']
    extended_communities: ['route_target:65000:7']   # KIND:VALUE..., KIND a to_hash key
    large_communities: ['65000:1:1']

export:
  next_hops: { 1: 10.0.20.1 }      # ours, per AFI, toward external peers
  route_reflector: false
  clients: []                      # RFC 4456 section 6, when a reflector
  cluster_id: 7.7.7.7              # RFC 4456 section 7, default router_id
  mrai: { ebgp: 0, ibgp: 0 }       # 0 is off, which stays the default

fib:
  table: 100                       # absent means compute and do not install

link_state:                        # a BGP-LS Producer; see below
  isisd: /run/isis4r/isisd.sock    # the default source
  levels: [1]                      # IS-IS levels, the default; Protocol-ID 1 and 2
  # or, for OSPFv2, in place of isisd and levels:
  # ospfd: /run/ospfv2/ospfd.sock  # Protocol-ID 3
  # areas: [0.0.0.0]               # dotted quads or numbers; the default
  # external: true                 # type 5 LSAs too; the default
  identifier: 0                    # RFC 9552 section 5.2, the default
  peers: [10.0.10.1]               # who gets BGP-LS; default none
  unreachable: withdraw            # or keep; the default is withdraw

unreachability:                    # prefixes this bgp4rd reports unreachable; see below
  - prefix: 192.0.2.0/24
    reason: rpki_invalid           # a name or a number; Unspecified (0) when left out
    timestamp: 1733789400          # Unix seconds; when first sent, when left out
  - prefix: 198.51.100.0/24        # with evpn, EVPN route type 254
    reason: vtep_unreachable
    evpn: { rd: '10.255.0.1:100', route_targets: ['65000:100'], ethernet_tag: 0, evi: 100 }

mark:                              # added to routes made by hand; see route.originate
  large_communities: ['65000:1:1']

rpki:                              # origin validation, RFC 6811; docs/rpki.md
  caches: [{ address: 10.0.0.9, port: 323, preference: 1 }]
  invalid: accept                  # accept (the default), prefer_less or reject
  mark_ibgp: false                 # RFC 8097's community toward internal peers

bmp:                               # BMP, RFC 7854; docs/bmp.md
  stations: [{ address: 10.0.0.9, port: 5000 }]   # bgp4rd dials each
  monitor: [pre_policy]            # pre_policy, post_policy, loc_rib; pre_policy by default
  stats_interval: 60               # seconds between Stats Reports
  sys_name: r1                     # the Initiation's sysName; the host name by default
```

Notes on it, one key or block each.

`rpki:` gives each IPv4 and IPv6 unicast route a validation state,
`valid`, `invalid` or `notfound`, from the VRPs of RTR caches (RFC
8210). The state shows on `show.routes`, `show.rib` and `show.adj_in`
rows as `validation`, and `show.rpki` and `show.rpki_vrps` list the
caches and the VRPs. With `invalid: accept` nothing else changes: RFC
6811 section 2 keeps a route in the decision "unless explicitly
configured" otherwise. `prefer_less` makes an Invalid route lose to any
other, before LOCAL_PREF; `reject` leaves it out of the decision.
`mark_ibgp` sends each route's state to internal peers in RFC 8097's
community. docs/rpki.md section 5 has it all.

`bmp:` reports each peer of the global table to BMP stations (RFC
7854): a Peer Up with both OPENs, the routes as received, each UPDATE
after, a Peer Down with its reason, stats, and a Termination when
bgp4rd stops. With `monitor: [post_policy]` too, each route as the
decision reads it, with the L flag set. With `loc_rib`, the table's
best routes as one emulated peer (RFC 9069). Both need the table. bgp4rd
dials each station, backing off 30 s to 720 s, and `show.bmp` lists
them. docs/bmp.md section 7 has it all.

`fib:` installs each best route with `ip route replace`, **except over a
route another program holds.** A connected route, a static one or an
IGP's for the same prefix in that table is left alone, and `show.fib`
lists the prefix as skipped, `connected` or `static route`, as a router
prefers a connected or static route to BGP. The table is read once per
batch of changes (`ip -j route show table T`, both families). Found on
`l3vpn-lab`: FRR sent a CE its own link, the CE's bgp4rd replaced the
connected route with it, and the PE's address became a gateway only
through itself, so the kernel refused every route via it. The next
change for a skipped prefix asks again, so it is installed once the
other route is gone.

`capabilities` takes `add_path` as `(send_recv, afi, safi)`, matching
`CAP::Add_path#add`, so `[3, 1, 1]` is IPv4 unicast both ways. Three
comments in the repository gave `[1, 1, 3]` while meaning that, which is
SAFI 3, NSAP, receive only.

A neighbor block takes only the keys it is read for, listed in
`Peer::KEYS`, and any other key is refused at start-up and in a commit,
naming it. A typo used to be ignored, so `hold_tme: 30` ran the session
with the default hold time and said nothing.

`route_reflector_client: true` on a neighbor makes it a client of this
reflector, as IOS's `neighbor X route-reflector-client` does. It turns
reflection on by itself, with no `export` block needed, and the flagged
neighbors become `Export`'s client list. Four things are refused:

* a value that is not true or false;
* the flag on an external neighbor, since RFC 4456 section 6 makes a
  client an internal peer;
* the flag beside `export.clients`, even `clients: []`, since the two
  lists could disagree;
* the flag beside `export.route_reflector: false`.

Like every `export` key, it cannot change in a commit, because a
replacement Router starts with an empty Adj-RIB-Out per peer.
`bgp4r-sim` refuses it, since an injector holds no Loc-RIB.

`bfd: true` on a neighbor asks bfdd4r for a BFD session to it, one hop
away, and resets the BGP session with a Cease 6/10, BFD Down, when an Up
BFD session fails. It is refused at start-up and in a commit when the
neighbor is not one hop away, and a commit adds or removes it live,
with no BGP reset. docs/bfd.md is the guide.

`ttl_security: HOPS` on a neighbor is GTSM, RFC 5082. Its session
sends at TTL 255 and drops what arrives below 256 - HOPS, so 1 is a
directly connected peer and takes 255. HOPS is 1 to 254; anything else
is refused at start. The kernel does the dropping (`IP_MINTTL`, or
`IPV6_MINHOPCOUNT` for IPv6) and counts it in `/proc/net/netstat` as
`TCPMinTTLDrop`. The peer must do the same, or its packets arrive below
the minimum, or ours fail its own: FRR's is `neighbor X ttl-security
hops N`. It cannot change in a commit, since the listener's minimum is
set when bgp4rd starts.

An active neighbor's SYN already goes at 255. Passive neighbors share
one listener (one per VRF), which works like this, and
`docs/design/bgp-operations.md` section 5 says why:

- The listener sends at 255 when any of its peers has `ttl_security`,
  since its SYN-ACK goes with the listener's TTL.
- It drops a SYN below a minimum only when **every** passive peer on it
  has `ttl_security`, and then at the loosest: peers at 1 and 3 hops
  give 253. One peer without it means no minimum on the listener, since
  that peer's SYN arrives at its sender's default TTL.
- Each accepted connection is set to its own peer's minimum before its
  OPEN is read, or to none for a peer without `ttl_security`. So a
  1-hop peer whose packets arrive at 254 may complete the handshake, but
  its OPEN is dropped, and the session never reaches Established.

`password: KEY` on a neighbor is TCP MD5, RFC 2385. Every segment of
its session carries an MD5 digest made with KEY, and the kernel drops
a segment whose digest is missing or wrong, with no answer to the
sender. KEY is 1 to 80 octets, the kernel's limit; anything else is
refused at start. Quote a key of digits with leading zeros in YAML, or
YAML reads it as a number. The peer must have the same key: FRR's is
`neighbor X password KEY`. A session with a wrong key or none never
comes up, and the kernel counts why in `/proc/net/netstat`:
`TCPMD5NotFound` when our key's peer sent no digest,
`TCPMD5Unexpected` when a digest came where we have no key, and
`TCPMD5Failure` when the digest is wrong. It cannot change in a
commit, since the listener holds the keys from when bgp4rd starts.

An active neighbor's key is set before it dials. The listener holds
each passive neighbor's key under that neighbor's address, so a
neighbor without `password` shares it unharmed, and an IPv4 neighbor
of an IPv6 listener is keyed under its IPv4-mapped address. A CE's
session in a VRF takes its key the same way.

The key is in `show.configuration`, both forms, as it is in the file,
so a configuration sent back by `config.replace` keeps it. Masking it
is the reader's job: the set line is `set neighbors ADDRESS password
KEY`. No other answer carries it.

`tcp_ao` on a neighbor is TCP-AO, RFC 5925, which obsoletes MD5. Each
key is a Master Key Tuple (section 3.1):

```yaml
tcp_ao:
  keys:
    - { send_id: 1, recv_id: 1, key: s3cret }
    - { send_id: 2, recv_id: 2, key: next, algorithm: cmac(aes128), mac_length: 12 }
```

- `send_id` goes out as the KeyID of our segments, and `recv_id` is
  matched against the peer's KeyID. Each is 0 to 255, and no two keys
  of a neighbor share either (section 3.1, "The IDs of MKTs MUST NOT
  overlap"). So the peer's key has our `recv_id` as its SendID.
- `key` is 1 to 80 octets, as for `password`.
- `algorithm` is RFC 5926's HMAC-SHA-1-96, `hmac(sha1)`, the default,
  or AES-128-CMAC-96, `cmac(aes128)`: the kernel's names. GoBGP calls
  them `hmac-sha-1-96` and `aes-128-cmac-96`.
- `mac_length` is 12 octets, 96 bits, by default. The kernel takes 1 to
  16; both ends must agree.
- An active neighbor starts on the first key. The listener holds every
  key of each passive neighbor and answers with the one the peer's
  KeyID names. Key rollover, changing the current key with the session
  up, is not built.
- `password` and `tcp_ao` together are refused (section 8, "MUST NOT use
  both").

A session whose keys do not match never comes up, and the kernel counts
why: `TCPAOBad` for another key, `TCPAORequired` when the peer sends no
TCP-AO, `TCPAOKeyNotFound` when its KeyID names no key of ours, and
`TCPMD5Unexpected` when it sends an MD5 digest. Linux drops a signed
SYN from a neighbor with no keys too (`TCPAOKeyNotFound`), where
section 7.5 step 1.a.i would take it. FRR 10.7.1 has no TCP-AO; GoBGP
4.10.0 does, and `test/functional/lab/tcp_ao_gobgp_test.rb` runs
against it.

`tcp_ao` cannot change in a commit, as for `password`. The keys are in
`show.configuration` as they are in the file, with set lines such as
`set neighbors ADDRESS tcp_ao keys 0 key KEY`; masking them is the
reader's job.

`end_of_rib: true` on a neighbor sends the End-of-RIB marker of RFC
4724 section 2 once its session's first table has gone: one per family
the session negotiated, in the order of our OPEN, even when there was
nothing to send. A family is negotiated when both OPENs list it as a
Multiprotocol capability; an OPEN with none is IPv4 unicast. IPv4
unicast's marker is the 23-octet UPDATE, any other family's an UPDATE
with one empty MP_UNREACH_NLRI. It is off by default, since it changes
the wire, and a commit applies it by bouncing the session.

"First table" is everything bgp4rd sends when the session comes up:
the `announce` blocks, the Loc-RIB through `export`, and what the VPN,
BGP-LS and unreachability exporters and the VPN reflector send. The
marker waits for the RIB's worker and the reflector's, up to 30 s each,
and logs a warning if one took longer.

**A marker received is recorded whatever `end_of_rib` says.** bgp4rd
publishes a `session` event for it, with `data` `{"end_of_rib": {"afi":
1, "safi": 1}}`, and keeps the families on the peer's row, below. A
session that ends forgets them. FRR 10.5.1 sends one for IPv4 unicast
after its first table with no graceful restart negotiated.

**bgp4rd answers a route refresh** once a neighbor's `capabilities`
list `route_refresh` or `enhanced_route_refresh`, since RFC 2918 section
4 makes answering a "shall" once the capability went out. The answer
is the Adj-RIB-Out of the family the request names, again: the
`announce` blocks of that family, the Loc-RIB through `export` for
unicast (a CE's VRF routes in a VRF), what the VPN exporter and
reflector sent for VPN, the BGP-LS Producer's routes and the
unreachability reports. A request for a family our OPEN did not carry
is ignored and logged, and so is every request when our OPEN carried
neither capability, which is what bgp4rd did before. An OPEN with no
Multiprotocol capability carries IPv4 unicast.

When the peer's OPEN carried `enhanced_route_refresh`, capability 70,
the answer goes between a BoRR and an EoRR, RFC 7313 section 4. A
second request waits for the first answer's EoRR. A request carrying
ORF entries (RFC 5291) is not answered.

**bgp4rd reads a BoRR and an EoRR**, RFC 7313 section 4, from a peer
whose OPEN carried capability 70. A BoRR marks every route of its
family from that peer stale. A route the peer sends again is fresh, and
the EoRR removes what is still stale and decides those prefixes again.
The decision does not look at the mark, so a stale route stays best
until it goes. Every table that holds a peer's routes keeps the mark:
unicast in the RIB (a CE's in its VRF), VPN-IPv4 and VPN-IPv6, EVPN
(types 2 and 3, and the unreachability reports of type 254), BGP-LS,
and the unreachability families.

`refresh_stale_time` on a neighbor bounds the wait, in whole seconds,
180 by default (RFC 8538's stale timer, reused): with no EoRR by then,
what is still stale goes. It is read at each BoRR, so a commit applies
it to the next one. A BoRR or EoRR from a peer without capability 70 is
ignored and logged, since section 4's procedures "are applicable only
if a BGP speaker has received the "Enhanced Route Refresh Capability"
from a peer". So is an EoRR with no BoRR before it, which section 4
allows, and a subtype other than 0, 1 or 2, which section 5 requires.

A BoRR or EoRR whose length after the header is not 4 ends the session
with NOTIFICATION 7/1, "ROUTE-REFRESH Message Error, Invalid Message
Length", its data the whole message (RFC 7313 section 5). From a peer
without capability 70 it is logged and dropped.

From a peer that advertised graceful restart, a BoRR before that
family's End-of-RIB is ignored and logged as an error, as section 4
asks ("MUST ignore any BoRRs [...] before the speaker receives the
EoR").

A mark and a removal are `refresh` events too. The same peer, then its
EoRR; `time` is left out:

```json
[
  {
    "seq": 5,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Recv ROUTE-REFRESH borr AFI 1 SAFI 1",
    "data": {
      "direction": "receive",
      "afi": 1,
      "safi": 1,
      "subtype": "borr"
    }
  },
  {
    "seq": 6,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "BoRR for AFI 1 SAFI 1: 3 marked stale, for at most 180 s",
    "data": {
      "stale": {
        "afi": 1,
        "safi": 1,
        "marked": 3,
        "seconds": 180
      }
    }
  },
  {
    "seq": 7,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Recv ROUTE-REFRESH eorr AFI 1 SAFI 1",
    "data": {
      "direction": "receive",
      "afi": 1,
      "safi": 1,
      "subtype": "eorr"
    }
  },
  {
    "seq": 8,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "EoRR for AFI 1 SAFI 1: 2 still stale removed",
    "data": {
      "purged": {
        "afi": 1,
        "safi": 1,
        "removed": 2
      },
      "reason": "EoRR"
    }
  }
]
```

When `refresh_stale_time` runs out first, `reason` is
`refresh_stale_time`. Against FRR 10.5.1, `peer.refresh` gets FRR's
answer between a BoRR and an EoRR when bgp4rd advertised 70: FRR's
routes, our own two sent back among them, are marked, all sent again,
and none removed.

**`graceful_restart` on a neighbor makes bgp4rd a helper**, RFC 4724
section 4.2's Receiving Speaker, for a peer that restarts gracefully.
bgp4rd never restarts gracefully itself.

```yaml
neighbors:
  - address: 10.0.0.2
    as: 65002
    graceful_restart:
      restart_time: 0      # what we advertise, 0 to 4095; 0 unless set
      stale_time: 180      # how long routes wait for End-of-RIB, from 1
      notification: false  # RFC 8538's N bit
```

`graceful_restart: true` takes the defaults. bgp4rd advertises the GR
capability with R clear and no families, which RFC 4724 section 4
recommends to a speaker that keeps no forwarding state of its own, and
it sends End-of-RIB (`end_of_rib` is on). A `restart_time` above 0 makes
a helping peer keep bgp4rd's routes, and forward to them, while bgp4rd
is down; a clean stop takes bgp4rd's routes out of the kernel, so that
drops traffic, and is for testing a peer's helper. Listing a
`graceful_restart` capability in `capabilities` as well is refused,
since an OPEN carries one (RFC 4724 section 3).

What bgp4rd does for a peer whose last GR capability listed families:

- **The TCP session fails**, which is how a peer's restart looks: the
  routes of the families it listed are kept and marked stale,
  `restart`, and nothing is withdrawn from other peers. A route already
  stale goes: "To deal with possible consecutive restarts, a route
  (from the peer) previously marked as stale MUST be deleted". Other
  families go. A session that ends with a NOTIFICATION, sent or
  received, or with the hold timer, flushes, as RFC 4724 section 4 asks.
- **The peer's Restart Time runs out** with no session: the stale
  routes go.
- **The session is back.** A family whose F bit is clear, or that the
  new capability leaves out, or a session with no capability at all,
  loses its stale routes at once. The others keep them until the peer's
  End-of-RIB for that family, or `stale_time`.
- **A second connection while the session is up** closes the old one,
  with no NOTIFICATION, keeps its routes, and runs the new one (RFC
  4724 sections 4.2 and 5). From any other peer the new connection is
  closed, as before.

**RFC 8538, the N bit.** `notification: true` sets it in what bgp4rd
advertises. Once the peer's OPEN carried it too, it is exchanged, and
section 4's rules hold:

- **A NOTIFICATION other than a Hard Reset**, sent or received, keeps
  the routes, as a TCP failure does: "The BGP speaker generating the
  BGP NOTIFICATION message MUST also follow the rules for the Receiving
  Speaker". So does the hold timer. A `peer.clear` keeps the peer's
  routes on our side too.
- **A Hard Reset**, Cease subcode 9, sent or received, flushes, as RFC
  4271 does (section 3.2).
- **Routes already stale stay** at a consecutive restart (section 4.1).
  Without N they go, before the rest are marked.
- **What bgp4rd sends.** A Cease goes inside a Hard Reset, its code and
  subcode as the Hard Reset's data (section 3.1), as section 5.1
  advises: `peer.stop`, Administrative Shutdown, is hard; `peer.clear`,
  Administrative Reset, is graceful unless `hard: true`; a commit's
  bounce (6/6) and BFD Down (6/10) are graceful. `peer.stop` and
  `peer.clear` take `hard`, true or false, to choose. Without N, a
  Cease is sent as before: section 4 says not to send a Hard Reset to a
  peer that did not send N.

bgp4r sends no NOTIFICATION when its hold timer runs out, though RFC
4271 asks for one; it ends the session, which under N keeps the routes.

Without the key, a peer that advertises GR gets RFC 4271, as before.

**`long_lived_graceful_restart` adds RFC 9494's long-lived period**, as
a helper only, for the global table's families. It needs
`graceful_restart` (section 4.1), and is refused on a VRF's CE.

```yaml
neighbors:
  - address: 10.0.0.2
    as: 65002
    graceful_restart: {}
    long_lived_graceful_restart:
      families: [ipv4_unicast, ipv6_unicast]   # the default
      max_stale_time: 86400                     # caps the peer's LLST; none unless set
```

`families` may also name `vpnv4_unicast`, `vpnv6_unicast`, `l2vpn_evpn`,
`bgp_ls`, `ipv4_unreachability` and `ipv6_unreachability`, each in the
table that holds it. A family gets the period only when the session
carried it: section 4.2 speaks of the families "supported by the
session".

bgp4rd advertises the LLGR capability with each family at a Long-Lived
Stale Time of 0 and F clear: it keeps nothing across its own restart.
For a peer that sent the capability with GR (section 4.5: LLGR without
GR is ignored):

- **When the peer's Restart Time ends**, a family it listed with a
  non-zero LLST is not purged: "the LLGR period is said to have begun"
  (section 4.2). Its stale routes carry LLGR_STALE, marked `long_lived`;
  a route with NO_LLGR goes. A family the GR capability did not list
  has a Restart Time of 0, so its period begins at once.
- **They are least preferred**: the decision's first step, `llgr_stale`,
  puts them after any route that is not (section 4.4), in the RIB, the
  VPN table and the EVPN table. A route that arrives with LLGR_STALE
  from such a peer is least preferred too. The BGP-LS and
  unreachability tables decide nothing, so there it is a mark.
- **They are not sent to a peer that did not send the capability**,
  internal or external (section 4.3), by the Router and by the VPN and
  EVPN reflectors; it sees them withdrawn. A peer
  that did gets them with LLGR_STALE kept. Section 4.6's NO_EXPORT and
  LOCAL_PREF 0 toward internal peers are not built.
- **They go** when the LLST ends, or at the family's End-of-RIB on the
  new session, the LLST timer running until then; or at once when the
  new session's LLGR capability leaves the family out or has F clear,
  or there is none, or the new session does not carry the family.
- **A second restart in the period** keeps them, with their timer
  (section 4.2: "MUST NOT be deleted before the timer for the
  Long-Lived Stale Time expires").

Each step is a `gr` event. A peer with IPv4 unicast restarted, came
back with F set, sent one of its two routes again and its End-of-RIB;
`time` is left out:

```json
[
  {
    "seq": 6,
    "level": "info",
    "kind": "gr",
    "peer": "127.0.0.2",
    "message": "helper started after tcp: 1 family kept stale for the peer's Restart Time, 120 s",
    "data": {
      "helper": {
        "families": [
          {
            "afi": 1,
            "safi": 1
          }
        ],
        "restart_time": 120,
        "cause": "tcp",
        "notification": false
      }
    }
  },
  {
    "seq": 11,
    "level": "info",
    "kind": "gr",
    "peer": "127.0.0.2",
    "message": "session back: 1 family waits for End-of-RIB, at most 180 s",
    "data": {
      "back": {
        "waiting": [
          {
            "afi": 1,
            "safi": 1
          }
        ],
        "stale_time": 180
      }
    }
  },
  {
    "seq": 13,
    "level": "info",
    "kind": "gr",
    "peer": "127.0.0.2",
    "message": "End-of-RIB for AFI 1 SAFI 1: 1 stale removed",
    "data": {
      "purged": {
        "afi": 1,
        "safi": 1,
        "removed": 1
      },
      "reason": "End-of-RIB"
    }
  }
]
```

A removal for the Restart Time or `stale_time` has that as its
`reason`; for a family back without F, `F bit clear` or `family not in
the new capability`; for what was stale at a restart with no N,
`consecutive restart, no N bit`. A session that ends without keeping
publishes `flushed`, with its `cause` (`notification`, `hard_reset`,
`hold_time` or `local`) and whether N was exchanged:
`{"flushed": {"cause": "hard_reset", "notification": true}}`.

Against FRR 10.5.1 with `bgp graceful-restart`, killed and started
again: FRR advertises Restart Flags 12 (R and N set) and IPv4 unicast
with F clear, since with no zebra it keeps no forwarding state, so its
route is kept while it is away and removed when it comes back, then
sent again. With `bgp graceful-restart preserve-fw-state` F is set, and
the route waits for FRR's End-of-RIB. With bgp4rd's N bit, N is
exchanged: FRR's `clear bgp` sends a Hard Reset carrying 6/4 and its
`neighbor shutdown` one carrying 6/2, and bgp4rd flushes; bgp4rd's
`peer.clear` sends 6/4 and keeps FRR's routes until FRR's End-of-RIB,
and its `peer.stop` sends a Hard Reset carrying 6/2.

Every ROUTE-REFRESH message is counted both ways by subtype, and each
one, and each answer, is a `refresh` event. Here a peer with capability
70 asked for IPv4 unicast and then IPv6 unicast, which our OPEN did not
carry; `time` is left out. The second request is read before the first
answer's EoRR goes, since answers wait their turn:

```json
[
  {
    "seq": 5,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Recv ROUTE-REFRESH normal AFI 1 SAFI 1",
    "data": {
      "direction": "receive",
      "afi": 1,
      "safi": 1,
      "subtype": "normal"
    }
  },
  {
    "seq": 6,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Send ROUTE-REFRESH borr AFI 1 SAFI 1",
    "data": {
      "direction": "send",
      "afi": 1,
      "safi": 1,
      "subtype": "borr"
    }
  },
  {
    "seq": 7,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Recv ROUTE-REFRESH normal AFI 2 SAFI 1",
    "data": {
      "direction": "receive",
      "afi": 2,
      "safi": 1,
      "subtype": "normal"
    }
  },
  {
    "seq": 8,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "Send ROUTE-REFRESH eorr AFI 1 SAFI 1",
    "data": {
      "direction": "send",
      "afi": 1,
      "safi": 1,
      "subtype": "eorr"
    }
  },
  {
    "seq": 9,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "route refresh for AFI 1 SAFI 1 answered, between BoRR and EoRR",
    "data": {
      "answered": {
        "afi": 1,
        "safi": 1
      },
      "enhanced": true
    }
  },
  {
    "seq": 10,
    "level": "info",
    "kind": "refresh",
    "peer": "127.0.0.2",
    "message": "route refresh for AFI 2 SAFI 1 ignored: we did not advertise AFI 2 SAFI 1",
    "data": {
      "ignored": {
        "afi": 2,
        "safi": 1
      },
      "reason": "we did not advertise AFI 2 SAFI 1"
    }
  }
]
```

FRR 10.5.1 counts the same messages, every subtype together, in
`messageStats.routeRefreshSent` and `routeRefreshRecv`, and the two
agree.

`cluster_id` and `default_local_pref` are written under `export` and
read by the decision process too. The first is the ID a reflector
prepends to a CLUSTER_LIST and the one whose presence makes a route
unusable here, RFC 4456 section 8. The second is what an internal peer
is sent for a route with no LOCAL_PREF and what that route is ranked
at. Each is one value with two readers, so `Speaker` hands both to the
`Rib::Table` it builds. It did not before 2026-11-05, and a reflector
with its own cluster ID loop checked its router ID instead.

`mrai` defaults to off, which is the recorded decision: a script driving
a router through a sequence of UPDATEs wants each one on the wire when it
says so, and thirty seconds of silence reads as a bug in the device under
test. `Mrai.suggested` asks for RFC 4271 section 10's values instead.

`export.next_hops` is required for any address family the daemon
advertises to an external peer. `Export` will not invent our address, and
the alternative to refusing is sending a next hop that is not ours, which
is how a route becomes a black hole.

**`originate`'s `med: 10` above does not reach an external peer**, and
the example is kept with the caveat rather than changed, because the key
is right about where it does reach. `Export` deletes MULTI_EXIT_DISC
toward every external peer alike (RFC 4271 section 5.1.4), so a MED set
here reaches the Loc-RIB, the decision process, `show.routes`,
`show.rib` and every internal peer, and is dropped on the way out to an
external one. Setting one toward an external peer is the export policy
block's business and `Export`'s own comment says so. Measured in #231,
where the first lab test asserted the opposite before the library
corrected it, and `lab/README.md` carries the same caveat.

**`link_state` makes this bgp4rd a BGP-LS Producer** (RFC 9552,
AFI 16388 / SAFI 71). It reads isisd's `show.topology` on the `isisd`
socket after each `spf` event of a configured level, or ospfd's on the
`ospfd` socket after each `topology` event of a configured area or of
the AS scope, and sends Node, Link and Prefix NLRIs to each address in
`peers`. A block names `isisd` or `ospfd`, not both: two IGP domains on
one box are two bgp4rd. With neither, it is isisd at its default path.
`areas` and `external` go with `ospfd` only, `levels` with `isisd`
only. Each of those must be
a configured neighbor, and its session must negotiate 16388/71, which a
neighbor asks for with `capabilities: [as4_byte, {mbgp: bgp_ls}]`.
Other sessions get nothing. A node the IGP marks unreachable is withdrawn,
unless `unreachable: keep`. `unreachable` is the one `link_state` key that
changes while bgp4rd runs: a commit of `set link_state unreachable keep`,
a SIGHUP, or `link_state.unreachable '{"unreachable":"keep"}'`, which is
that commit of that one key. The Producer rebuilds at once from the
topology it last read, so switching back to `withdraw` withdraws at once
and not at the next SPF. Every other `link_state` key is refused in a
commit, since the Producer is built once. If the socket closes, it tries again every
5 seconds. Any other key is refused at start-up. Every bgp4rd also keeps
the BGP-LS routes it receives, in a table of their own outside the RIB.
`show.link_state` lists both. `docs/bgp-ls.md` section 12 has what is
sent, and `docs/bgp-ls-howto.md` explains why.

**`unreachability` reports prefixes unreachable**, without touching any
RIB or FIB: draft-tantsura-idr-unreachability-safi-06 (SAFI 81, AFI 1 or
2 by the prefix) and, with `evpn`, draft-tantsura-bess-evpn-unreachability-02
(route type 254, provisional). The design is
`docs/design/unreachability.md`. Each entry is sent, with this
speaker's router ID and AS as its one Reporter TLV, ORIGIN INCOMPLETE,
to every peer whose session negotiated the family: name
`mbgp_ipv4_unreachability_information`,
`mbgp_ipv6_unreachability_information` or `mbgp_l2vpn_evpn` in its
`capabilities`. The block is live: a commit, a SIGHUP, `unreach.report`
or `unreach.clear` sends what changed and withdraws what went. Every
bgp4rd keeps the reports it receives in a table of their own, per peer,
and `show.unreachability` lists both. It does not pass a report on.

**VRFs, a PE's half of an L3VPN** (`docs/design/l3vpn-pe.md`, pull
requests 2 and 3). With a `vrfs:` block, bgp4rd imports the VPN-IPv4
routes it receives into each VRF by Route Target, installs the winners
in the VRF's kernel table, and sends the VRF's own routes:

```yaml
vrfs:
  - name: A                        # the kernel VRF device, made by the lab
    table: 100                     # its table; bgp4rd checks the device has it
    rd: 65000:1                    # with export: the VRF sends its routes
    import: [65000:100]            # Import Targets, RFC 4364 section 4.3.1
    export: [65000:100]            # Export Targets, sent as Route Targets
    prefixes: [172.16.1.0/24]      # sent beside the VRF's connected prefixes
l3vpn:
  labels: { start: 24000, size: 1000 }   # one per exporting VRF, in order
  transport: mpls                  # the default: the IGP's labels to the next hop
  tunnels:                         # or GRE toward these PEs
    10.255.0.9: { gre: gre-pe9 }
    10.255.0.2:                      # or the adjacency over which this PE
      php: { via: 10.0.12.2, dev: eth2 }   # is next door (a list for several)
```

`mpls` reads the kernel's route to the BGP next hop (`ip -j route get`),
where isisd or FRR put their SR label, and pushes it over the VPN label:
`ip route replace vrf A P encap mpls 17003/24001 via GW dev D proto bgp`.
`gre` pushes the VPN label alone into the tunnel: `encap mpls 24001 dev
gre-pe9`. A next hop with no transport is unreachable, so the decision
process passes over it.

**A route with no label is not implicit null.** RFC 4364 section 5
sends the VPN label alone only when the IGP next hop is the BGP next
hop and penultimate hop popping is used; through any other router the
VPN label alone is dropped there. The kernel's route cannot tell the
two apart: a loopback reached by PHP and a loopback whose LDP or SR
label went are both the IGP's route via a neighbor's interface
address, with no `encap`, and the kernel refuses label 3 in an encap.
So with no label, bgp4rd sends the VPN label alone only when the
route's gateway is the BGP next hop itself, or there is none (a next
hop on a connected subnet), or the gateway and device are a `php`
adjacency named for that next hop. Anything else is **unresolved**:
the VPN route is not installed in any VRF (one installed before is
removed), `show.vrf`'s row has `installed` false and an `error`
that starts `unresolved:`, such as `unresolved: NH: no transport
label, and its IGP next hop GW dev D is not the BGP next hop nor a php
adjacency (RFC 4364 section 5)` (`next hops GW1 dev D1, GW2 dev D2
are` for a multipath route), `show.vpn`'s row has `resolved` false
and the same reason in `unresolved`, and the route
comes back with both labels when the transport does. `php` is bound to
the adjacency, gateway and device, and not to the next hop alone, so
the same PE rerouted through a P router with no label is unresolved
again. Each member of a multipath route counts: when the member
`ip route get` picks is not usable, `ip -j route get fibmatch` lists
them all, and the first with a label is taken, else the first usable
one without; a member the kernel flags `dead` or `linkdown` is neither.
That holds for the hop `ip route get` answers too, which carries no
flags even when its link is down, so every lookup also asks `fibmatch`;
with every member down the route is unresolved and the row says which
are down. `fibmatch` is the later of the two reads, so its member on
that gateway and device gives the labels: a label withdrawn between
them is not used, and a route gone between them, or replaced by an
`unreachable`, `blackhole` or `prohibit` route, is no route: the kernel
refusing `fibmatch` (exit 2, `RTNETLINK answers:`) is an answer, where
iproute2 failing to ask (exit 1) leaves `ip route get`'s hop standing.
A VRF chooses from every path the VPN table did not set aside, not
only each RD and prefix's winner, so when the winner's transport goes
a backup path for the same RD with a whole label stack is installed;
`candidates` in `show.vrf` counts them. A delete the kernel refuses is
asked again a few seconds later, until a delete succeeds or a read of
the VRF's routes no longer finds it; a read that fails proves nothing,
so the delete stays pending. `ip monitor route` tells bgp4rd when the kernel's
routes change, and the VRFs follow the IGP. Routes go in with `proto
bgp`; at start and stop bgp4rd flushes its own and nothing else. A VRF
whose device is missing, or not on its table, gets nothing, and
`show.vrfs` says why. What is installed is read from the kernel at each
sync (`ip -j route show vrf A proto bgp`, both families, and the bgp
label routes), so a route removed or changed by hand is put back by the
sync its change starts: on `l3vpn-lab`, a flush of VRF A, a deleted
label and a changed label stack were all back within 0.1 s. `vrfs` and `l3vpn` are read once, at start.

A VRF with an `rd` and `export` targets sends its routes (RFC 4364
section 4.3.2): its connected prefixes, read from its table (`ip -j
route show vrf A proto kernel scope link`), and its `prefixes`. It gets
one label from the `labels` block, and bgp4rd pops it into the VRF for a
lookup there: `ip -f mpls route replace 24000 dev A proto bgp`. The
routes go to every Established session whose two OPENs carried AFI 1 /
SAFI 128, with no Route Target filtering at the sender: next hop
`local_address` (else the session's own address), the VRF's RD and
label, its Export Targets as Route Targets. A gone route is withdrawn
with RFC 8277's Compatibility field, 0x800000. A VRF whose device is
unusable, or whose label route the kernel refused, sends nothing, since
a label nothing pops would drop the far PE's traffic; `show.vpn_labels`
says why. An exporting VRF with no `labels` block stops bgp4rd at start.

**IPv6 VPNs** (RFC 4659, pull request 5). A session whose OPENs both
carry `mbgp_ipv6_mpls_vpn_unicast` exchanges VPN-IPv6 routes, AFI 2 /
SAFI 128, into the same VPN table and VRFs. A VRF sends its IPv6
connected prefixes (not `fe80::/64`) and IPv6 `prefixes` with the same
RD, label and Route Targets; the next hop is `local_address`
IPv4-mapped, `::ffff:10.255.0.1`, as section 3.2.1.2 asks over an IPv4
core. A received route's mapped next hop is resolved as the IPv4 one.
**The kernel will not install an IPv6 route with an IPv4 gateway**, so
bgp4rd sends it to the same neighbor's IPv6 link-local:
`ip route replace vrf A 2001:db8:2::/64 encap mpls 17003/19 via
fe80::a8c1:abff:fe93:d7c0 dev eth1 proto bgp`. The link-local is the
IPv6 neighbor entry with the IPv4 gateway's MAC, else the EUI-64
address made from it; `show.vrf`'s `gateway_from` says which. Until the
gateway's MAC is in the ARP table the route waits, and the VRFs are
synced again every 5 seconds. A next hop that is a real IPv6 address
needs an IPv6 transport, which bgp4rd does not have: the route is
unreachable and the row says so. `docs/design/l3vpn-pe.md`, decision 6.

**VPN routes over SRv6** (RFC 9252; `docs/design/srv6-services.md`,
pull requests 3 and 4). With an `srv6:` block, each exporting VRF gets
an SRv6 SID from a locator, and a neighbor with `srv6: true` is sent the
VRF's routes with it:

```yaml
srv6:
  locator: main                    # a locator isisd advertises, by name
  isisd: /run/isis4r/isisd.sock    # the default: where show.srv6 is read
  functions: { start: 0xe000, size: 4096 }   # the default range
  encap: encap                     # or encap.red, for routes received
  transposition: true              # RFC 9252 section 4, the default
  next_hop: fc00:0:1::1            # the IPv6 next hop of section 5
  global: { ipv4: true, ipv6: true }   # the global table, pull request 5
  main_vrf: gmain                  # the VRF device on table 254
vrfs:
  - name: A
    table: 100
    rd: 65000:1
    import: [65000:100]
    export: [65000:100]
    srv6: dt46                     # End.DT46, the default; per_af: End.DT4 and End.DT6
neighbors:
  - address: fc00:0:2::1
    as: 65000
    capabilities: [as4_byte, mbgp_ipv4_mpls_vpn_unicast, mbgp_ipv6_mpls_vpn_unicast,
                   {extended_nexthop: [1, 128, 2]}]
    srv6: true
```

**The locator is isisd's**: bgp4rd reads it by name from isisd's
`show.srv6`, at start and on each `srv6` event, and reconnects when
isisd goes. A node with no isisd writes `locator: { prefix: fc00:0:1::/48,
structure: { block: 32, node: 16, function: 16, argument: 0 } }`, and the
lab routes the prefix. The functions come from `functions`, one per
exporting VRF in configuration order, two with `per_af`, skipping any
isisd holds. Each SID goes on its VRF's device, `ip -6 route replace
fc00:0:1:e000:: encap seg6local action End.DT46 vrftable 100 dev A proto
bgp`, which needs `net.vrf.strict_mode` 1 (the lab sets it; with 0 no
SID goes in, and `show.srv6_sids` says why), and is read back at each
sync, so one removed by hand is put back. `stop` removes them.

A neighbor with `srv6: true` gets a route only once its SID is
installed: the Prefix-SID with one SRv6 L3 Service TLV, one SID
Information and one SID Structure, the next hop `next_hop` (else
`local_address` or the session's address, when IPv6), and the function
in the label field (transposed) or label 3 with the whole SID
(`transposition: false`). Every other neighbor gets the MPLS form, so a
VRF keeps its label too. With VPN-IPv4, `srv6: true` needs the Extended
Next Hop capability for AFI 1 SAFI 128 (RFC 8950), and bgp4rd stops at
start without it. A VPN route received with an SRv6 L3 Service TLV goes
over SRv6, `encap seg6`, to its SID (pull request 3). `srv6`, the
neighbor's and the block, is read once, at start.

**The global table over SRv6** (RFC 9252 sections 5.3 and 5.4, pull
request 5). `global: { ipv4: true, ipv6: true }` and `main_vrf: gmain`,
a VRF device the lab binds to table 254, give the global table one SID
per family, End.DT4 and End.DT6, `vrftable 254` on `gmain` (measured:
End.DT6 with the legacy `table 254` decapsulates and the reply is lost).
A route bgp4rd originates goes to a neighbor with `srv6: true` with that
SID, whole (no label field, so no transposition, section 7), and the
`next_hop`; an IPv4 route then goes in MP_REACH_NLRI with its IPv6 next
hop (RFC 8950), which needs `{extended_nexthop: [1, 1, 2]}`, refused at
start without it. `next_hop` is also the IPv6 next hop of the export
rules unless `export: next_hops` names one. A unicast route received
with an SRv6 L3 Service TLV is installed by the `fib:` toward its SID,
`ip route replace P encap seg6 mode encap segs SID via inet6 GW dev D
table 254 proto bgp`. One section 7 refuses is `srv6_sid_invalid`; one
whose SID has no route, or only a default route, is
`srv6_sid_unreachable`, asked through the FIB's `ip` and asked again
every 2 seconds, so the route comes back when the SID resolves. A route
bgp4rd learned and passes on is sent as it came; only its own carry a
SID.

**A VPN route reflector** (RFC 4364 section 4.3.3, pull request 6). A
speaker that reflects unicast, by a neighbor's `route_reflector_client:
true` or `export: { route_reflector: true }`, reflects VPN routes too,
with the same clients and `cluster_id`. Each [RD, prefix] the VPN table
chose goes to every established internal session that negotiated its
family, by RFC 4456's rules (`Rib::Export#for`): a client's route to
everyone but the sender, a non-client's to clients only, ORIGINATOR_ID
added and our CLUSTER_ID prepended. Its next hop, RD and labels go as
they came. Every Route Target is kept: no filter at the reflector. On
`l3vpn-lab`, p1-bgp reflects for pe1 (bgp4rd) and pe2 (FRR).
`show bgp summary` counts unicast only, so a VPN reflector's prefix
columns read 0.

**An EVPN route reflector** (`docs/design/evpn.md`, pull request 4). The
same speaker reflects EVPN routes too, types 2 and 3, by the same rules
and with the same clients and `cluster_id`. The EVPN table keeps every
route, whatever its Route Targets, so the reflector needs no
`macvrfs:`. Each key's best path goes on with its next hop, RD, labels,
PMSI Tunnel and communities as they came, so a leaf floods to and sends
to the leaf that sent the route. It goes without a Path Identifier, and
only to internal sessions that negotiated L2VPN EVPN. `show.peers`
counts what was reflected in the `evpn` family's `sent`.

**CEs by eBGP** (RFC 4364 section 7, pull request 7). A neighbor with
`vrf:` is a CE in that VRF:

```yaml
neighbors:
  - { address: 192.168.1.2, as: 65101, vrf: A, as_override: true, soo: "65000:11" }
```

Its session is bound to the VRF device (`SO_BINDTODEVICE`), dialled or
accepted on a listener of that VRF's own, since a listener in the
default VRF never sees it. It is attached to nothing global: not the
RIB, the VPN table or BGP-LS, and the `announce` blocks are not sent to
it. Its routes go into the VRF: installed as `ip route replace vrf A P
via CE proto bgp`, winning over a VPN route for the same prefix, and
sent as VPN routes with the CE's AS_PATH and ORIGIN and `soo:` as a
Route Origin extended community. Each CE gets the VRF's installed
routes back, IPv4 only, with our AS first: never its own routes, never
one whose Site of Origin is its own, and with `as_override` its AS
replaced by ours, so every site can use one ASN. `show.vrf` lists a CE
route with `transport` `ce`. A `vrf:` that is not in `vrfs:` stops
bgp4rd at start.

**MAC-VRFs, for EVPN over VXLAN** (`docs/design/evpn.md`, pull
requests 2 and 3). With a `macvrfs:` block, bgp4rd imports the EVPN
routes it receives into one MAC-VRF per VNI, writes them into vtep4rd,
and sends routes for the MACs vtep4rd learns:

```yaml
local_address: 10.255.0.12           # the RD's default, else router_id
evpn:
  vtep: /run/vtep4r/vtep4rd.sock     # vtep4rd's socket, the default
  duplicate: { moves: 5, seconds: 180 }   # RFC 7432 section 15.1's N and M
  vtep_hold: 30                      # seconds a lost vtep4rd's routes are kept
  seq_memory: 180                    # seconds a gone MAC's last sequence is kept; duplicate: seconds by default
macvrfs:
  - vni: 100
    rd: 10.255.0.12:100              # the default is local_address:vni
    import: [65000:100]              # the default is as:vni
    export: [65000:100]              # the default is as:vni
```

A MAC-VRF imports the best path of each EVPN route that carries one of
its import Route Targets. A type 3 route makes its PMSI Tunnel
Identifier a flood VTEP (`vni.flood.add`). A type 2 route puts its MAC
behind its next hop (`mac.add`, with the MAC Mobility sequence). Where
routes under two RDs bring one MAC, a sticky MAC wins, then the higher
sequence (compared as RFC 1982 serial numbers), then the lower address.
A route is kept and not installed when its encapsulation is not VXLAN,
its VNI is not the MAC-VRF's, its ESI is not zero, a type 3 route's
tunnel is not Ingress Replication, or it is this VTEP's own;
`show.evpn` says which as `invalid`.

At each sync bgp4rd reads vtep4rd's flood list and MACs for the VNI
and sends only the difference. It owns every flood VTEP and every MAC
with `origin: api` in an `evpn` VNI, and deletes what no route asks
for. It syncs when the EVPN table changes, when vtep4rd sends a `mac`
event (on a second connection, subscribed to `mac`), and every 10
seconds, so a vtep4rd that started late or restarted is filled again.
A VNI vtep4rd lacks, or has in `learn` mode, gets nothing, and
`show.status` gives the reason under `evpn`.

**What it sends.** For each MAC-VRF whose VNI vtep4rd has, a type 3
route: Ingress Replication to `local_address`, the VNI as the PMSI
Tunnel's label. For each MAC vtep4rd learned on a port, a type 2 route
with no IP and the VNI in Label1. Both carry the export Route Targets
and the Encapsulation community VXLAN, with `local_address` as next
hop, to every session that negotiated L2VPN EVPN. `show.evpn` lists
them with `peer` null and `reason` `local`, and `show.peers` counts
them as `sent`.

**MAC-VRFs over MPLS** (`docs/design/evpn-mpls.md`, pull request 1).
A MAC-VRF with `encapsulation: mpls` carries its frames over the MPLS
core through vtep4rd's MPLS edge (vtep4r `docs/mpls.md`, since vtep4r
#18), which pushes the transport labels the IGP put on the route to each
remote PE:

```yaml
evpn:
  labels: { start: 25000, size: 1000 }   # this PE's labels; may not overlap l3vpn: labels
macvrfs:
  - vni: 300                             # vtep4rd's bridge domain, which must be encap mpls
    encapsulation: mpls                  # vxlan, the default, mpls or srv6
```

- **Two labels each**, unicast then BUM, from `evpn: labels:` in the
  order of the list: the first MPLS MAC-VRF takes 25000 and 25001. They
  are fixed for a run, since `macvrfs:` needs a restart. bgp4rd gives
  them to vtep4rd with `vni.labels` and advertises them: unicast in
  Label1 of its type 2 routes, BUM as its type 3 route's PMSI label,
  each in the field's high 20 bits, with no Encapsulation community.
  bgp4rd cannot see the SRGB: a lab keeps the two blocks apart.
- **Receiving.** A route with no Encapsulation community, or one naming
  MPLS (tunnel type 10), is taken; one naming VXLAN is `invalid`
  `encapsulation`. Label1 and the PMSI label are the remote PE's labels,
  read as 20 bits; one absent or reserved (below 16) is `invalid`
  `label`. `mac.add` and `vni.flood.add` carry the remote label, and a
  new label is sent again.
- **vtep4rd** must have the VNI in `evpn` mode as `encap: mpls`; a VNI
  it has as VXLAN, or a vtep4rd from before EVPN over MPLS, is
  `vtep_state` `encap` in `show.macvrfs`.
- **FRR is no MPLS data plane peer.** FRR 10.7.1 imports EVPN routes
  from an MPLS PE into its VXLAN VNIs, with or without an Encapsulation
  community naming MPLS, and sends them VXLAN (vtep4r `docs/mpls.md`).
  An FRR VXLAN leaf must not share a Route Target with an MPLS MAC-VRF.

**MAC-VRFs over SRv6** (`docs/design/evpn-srv6.md`, pull request 1).
A MAC-VRF with `encapsulation: srv6` carries its frames over SRv6
through vtep4rd's SRv6 edge (vtep4r `docs/srv6.md`, since vtep4r #24),
which sends each frame to the far PE's SID and lets the kernel route
it:

```yaml
srv6:
  locator: main                          # srv6-services.md's block, unchanged
  next_hop: fc00:0:1::1                  # the PE's IPv6 address
macvrfs:
  - vni: 100                             # vtep4rd's bridge domain, which must be encap srv6
    encapsulation: srv6
neighbors:
  - address: fc00:0:9::1
    srv6: true                           # gets the SRv6 routes; one without gets none
```

- **Two SIDs each**, End.DT2U for unicast and End.DT2M for BUM (RFC
  8986 sections 4.11 and 4.12), from `srv6: functions` after the VRFs'
  and the global table's, so adding a MAC-VRF moves no SID a PE gives
  out today. Each is a local route, `ip -6 route replace local SID dev
  lo proto bgp`, since the kernel has neither behaviour: it hands the
  packet up and vtep4rd's raw socket reads it. A local route needs no
  VRF, so `net.vrf.strict_mode` does not hold one back. They are in
  `show.srv6_sids` with `macvrf` set, read back and put back at each
  sync, and given to vtep4rd with `vni.sids`.
- **Exporting.** The next hop, type 3's Originating Router's IP and its
  PMSI Tunnel Identifier are `srv6: next_hop` (else an IPv6
  `local_address`); Label1 and the PMSI label carry the function at the
  top of the 24-bit field, or 0x000030 with `transposition: false`; the
  Prefix-SID carries the SRv6 L2 Service TLV (RFC 9252 sections 6.2 and
  6.3); there is no Encapsulation community. Only a neighbor with `srv6:
  true` gets these routes (section 3.2.1's per-neighbor control).
- **Receiving.** A route must carry an L2 Service TLV, or it is `invalid`
  `encapsulation`; the far PE's SID, put back together from the 24-bit
  field when transposed, goes to vtep4rd whole with `mac.add` and
  `vni.flood.add`. A VXLAN or MPLS MAC-VRF sets aside a route with an L2
  Service TLV as `encapsulation` (the spec's decision 6). A SID section 7
  refuses is `srv6_sid_invalid` and one that does not resolve, no route
  or only a default route, `srv6_sid_unreachable`: either keeps the
  route out of the EVPN table's best path selection, and the SID's route
  is asked again every 2 seconds.
- **vtep4rd** must have the VNI in `evpn` mode as `encap: srv6`, and
  `srv6: { source: }` the PE's IPv6 address; otherwise `vtep_state`
  `encap` in `show.macvrfs`.
- **No released router is a data plane peer**: FRR 10.7.1 has no EVPN
  over SRv6 and its VXLAN leaf reads an SRv6 PE's routes as VXLAN, so an
  FRR VXLAN leaf must not share a Route Target with an SRv6 MAC-VRF
  either (the spec's "Measured").

**MAC Mobility** (RFC 7432 section 15). Each MAC has one place: a port
here, or one remote VTEP. A MAC first learned here is sent with no MAC
Mobility community. A MAC learned here that a remote route holds is
sent with that route's sequence plus one, wrapping at 2^32. A remote
route with a higher sequence, or the same sequence from a lower
address, takes the MAC away: bgp4rd withdraws its route and puts the
MAC behind the remote VTEP in vtep4rd. A MAC learned here after its
remote route went is sent with that route's last sequence plus one,
until the MAC has been gone from every table (no route, not learned
here, not duplicate) for `seq_memory` seconds; after that it is sent
as if for the first time, so a lab can claim it again with the same
sequence. A sticky remote MAC learned
here stays remote, and an `evpn` event says so. Every change of place
is an `evpn` event `moved`. `duplicate: moves` changes of place in
`duplicate: seconds`, the last a local learn, mark the MAC duplicate:
its route is withdrawn, routes for it are no longer processed, and
`evpn.clear_duplicate` with `vni` and `mac` clears the mark (section
15.1).

**A lost vtep4rd.** bgp4rd keeps sending what vtep4rd last gave it for
`vtep_hold` seconds, then withdraws it. A vtep4rd back within the hold
is read again and only the difference is sent.

**A table is always on, which `lab/speaker.rb` differs from.** `rib`
defaults to true here, because a daemon is a router by definition and
`show.routes` has to answer; in the lab speaker a table has to be asked
for, or every topology written before #231 would start deciding routes.
A file saying `rib: false` turns it off deliberately, and then the two
RIB views answer an empty page rather than failing.

## The command line

```
bgp4rd -f FILE [--socket PATH] [--state FILE] [--log FILE] [--interact] [-d] [-v] [-h]
```

`--interact` opens an irb prompt on the daemon, whose verbs are the
control socket's methods; the socket still answers beside it, and `exit`
sends Cease 6/2 to each peer and stops the daemon. docs/console.md
section 10 is the guide.

`-d` logs at debug. `--log -` is standard output, which is what a
container wants, and is the default. `--state FILE` wins over
`state_file` in the configuration.

**The socket path, which both programs work out the same way** so that
neither has to be told, in `BGP::Daemon::Client.default_socket`:
`$BGP4R_SOCKET` if it is set, else the first of `/run/bgp4r`,
`$XDG_RUNTIME_DIR/bgp4r` and `$TMPDIR/bgp4r` whose parent this process
can write, with `/run/bgp4r/bgp4rd.sock` when none of them is, since a
path that cannot be created still names the place to look. The
fallbacks are the recorded requirement that there is no root in the
ordinary case: `/run` needs root, so an unprivileged standalone run
works with no arguments beyond the file.

**`SIGHUP` is a reload**, through `config.replace` and `config.commit`;
see the SIGHUP heading under "The candidate configuration" for what it
can and cannot apply. `INT` and `TERM` stop.

```
bgp4r-cli [--socket PATH] [--style NAME] [--pretty] -c 'COMMAND' | COMMAND... | METHOD [JSON | KEY=VALUE...]
```

With no command and no method, on a terminal, it opens a prompt where
the operator commands are typed without quotes, shortened, and listed
with `?` or `help`. docs/bgp4r-cli.md says how to use it, and
docs/design/bgp4r-cli-shell.md is the design.

Two forms on purpose. `-c` takes an operator command and prints text, so
a person types what they would type at a router:

```sh
# in the VM
bgp4r-cli -c 'show bgp summary'
bgp4r-cli -c 'show bgp 10.255.10.0/24'
bgp4r-cli -c 'show fib'
bgp4r-cli -c 'show link-state'
bgp4r-cli -c 'show configuration'
bgp4r-cli -c 'show configuration candidate'
bgp4r-cli -c 'clear bgp 10.0.10.1'
```

`show configuration` asks for the **set lines**, where the method form
with no `format` answers YAML: a person typing an operator command wants
the form a driver diffs, one leaf per line, and `bgp4r-cli
show.configuration` gives them the file.

`clear bgp PEER` is the one operator command that changes something, and
it is there because the line above is an example a person types. The rest
of the write side is the method form: `peer.stop` and `route.originate`
take parameters a one line command grammar would have to invent a syntax
for, and `bgp/daemon/cli.rb` is a string match against a short list and
not a parser.

The method form takes an API method and prints JSON, so a script and a
driver read data rather than parse a table:

```sh
# in the VM
bgp4r-cli show.peers
bgp4r-cli show.rib '{"prefix":"10.255.10.0/24"}'
bgp4r-cli show.adj_in '{"peer":"10.0.10.1"}'
bgp4r-cli peer.stop '{"peer":"10.0.10.1"}'
bgp4r-cli route.originate '{"prefixes":["10.255.0.0/24"],"med":10}'
```

**`events.subscribe` prints every line as it arrives** rather than one
reply and nothing, which is the whole point of a stream, so there is no
`--pretty` for it: a line a reader pipes into `jq` has to be one line.
`Ctrl-C` ends it with `events.unsubscribe`, so the daemon is not left
with a subscriber behind:

```sh
# in the VM
bgp4r-cli events.subscribe
bgp4r-cli events.subscribe '{"kinds":["session"],"since":0}'
```

`show bgp` renders through `bgp/rib/show.rb`, which already prints the
Loc-RIB in three styles: `rib.show`, `rib.show(:junos)` and
`rib.show(:iosxr)`. So `-c 'show bgp'` is IOS style and `--style junos`
switches it. Those are **in the style of** those commands and not copies,
and no test may depend on the text byte for byte.

**The daemon renders it and the client asks for the text, which is one
method beyond the read list and is a departure from ospfv2.**
`ospf-cli` renders every view client side from the data, and copying
that here would mean a second IOS, Junos and IOS-XR renderer in
`bgp/daemon/cli.rb` beside `bgp/rib/show.rb`, which has samples behind
its three styles and a column test per style. Two renderers of one
format is the shape CLAUDE.md records drifting three times, and `Show`
takes a `Rib::Table` which lives in the daemon. So `show.text` exists
and is `rib.show(style, prefix)` and nothing else. A driver still reads
`show.routes` and `show.rib`, which is what `bgp/rib/view.rb` is for; a
console must not parse this text.

**`show bgp summary` is the exception and the client renders it**,
because `Show` has **no** summary form: no vendor sample was found
behind one, so adding a fourth thing to those three styles would be
inventing a format inside the file that says it never does. Its columns
are `bgp/daemon/cli.rb`'s own and no test depends on them. `show fib`
is rendered there too, for the same reason: no style in `Show` has a
forwarding table, and its layout is bgp4r's own. `show link-state` is
rendered there too: BGP-LS is not in `Show`, and its layout is bgp4r's
own.

**`show.text` is not paged**, which is honest rather than tidy: a
vendor's `show bgp` prints the table and this prints the table. A
million prefixes of it is a million prefixes of it, which is what
`| head` is for, and a paged vendor style would be a format no router
has. The paged methods are the five named under the page envelope.

## The control API

A Unix socket, one JSON object per line, request and reply, as ospfd's
is. Dotted method names so a reader can guess them.

### The envelope

**Exact, because routescope's client is one line and a mismatch is a
wrong answer rather than a missing one.** `Drivers::Ospfd::CLIENT`, read
in routescope at commit **`7eabde1`**, opens the socket, writes one line
and reads one line:

```ruby
s.write(JSON.generate(id: 1, method: ARGV[0], params: JSON.parse(ARGV[1])) + "\n")
r = JSON.parse(s.gets || abort("ospfd closed the connection"))
r["error"] ? abort(r["error"]) : puts(JSON.generate(r["result"]))
```

The bgp4r driver will be that line with the paths changed. So:

```
-> {"id":1,"method":"show.status","params":{}}
<- {"id":1,"result":{...}}
<- {"id":1,"error":"unknown method \"show.foo\"; this bgp4rd answers ..."}
```

One JSON object per line in each direction, the reply carrying the id it
was asked with. `params` is optional and anything that is not an object
is read as none, since every read method answers something with none. A
line that is not JSON, a line that is JSON but not an object, and a line
longer than 1 MiB each get an error line of their own with no `id`, and
the daemon goes on answering: **a daemon a console can kill by accident
is worse than one with no API.** The socket is born mode 0660, so access
is by file permission.

### The page envelope

**Five methods are paged and nothing else is**: `show.routes`,
`show.rib`, `show.adj_in`, `show.adj_out` and `show.fib`. A full table is
about a million prefixes and the recorded requirement is that no endpoint
builds a million element array, and an Adj-RIB-In, an Adj-RIB-Out and a
FIB are each as large as the table; a peer list is bounded by the
configuration file and a log by its ring. All five answer one shape, from
one builder in `bgp/daemon/views.rb`, because a second envelope would be
a second set of rules about what `next_offset` nil means:

```json
{ "rows": [ ... ], "total": 7, "offset": 0, "limit": 500, "next_offset": null }
```

`offset` and `limit` are params, `limit` defaults to 500 and is clamped
to 1 to 10000, and the answer carries the limit it used so a caller can
see what it got. **`next_offset` is the cursor and nil is what says the
walk is over**, which is why the envelope exists at all: a caller handed
a short list cannot tell the end of the table from a truncated answer,
and `total` beside it says which. A `prefix` param answers that one
prefix and ignores `offset`, since a caller naming a prefix is asking a
question with one answer.

The whole page is built inside one `Table#synchronize`, so it is a
coherent snapshot rather than N reads of a RIB that is deciding in
between; the lock is reentrant and public for exactly that. What is
still materialised is the sorted key list, because that is where
`View#prefixes` and its three siblings sort, and it is read **inside**
the lock rather than handed in from outside it. The rows, which are the
expensive part, are built for one page only.

**Two of the five carry one key beside the envelope**, which is additive:
`show.adj_out` carries `skipped` and `show.fib` carries `fib`. Both hold
facts that are not keyed by the prefixes the page walks, since a skipped
prefix is by definition not in the Adj-RIB-Out, and `configured` and
`table` are not per prefix at all. A reader keyed on `rows`, `total` and
`next_offset` is unaffected. `skipped` carries its own total and is
capped at the same limit, so a caller can see there is more than it got.
`show.adj_out` carries a third, `hand`, in the same shape and **only
when there is something in it**: what was sent to that peer by hand,
below.

### The methods

| Method | Answers | Status |
|---|---|---|
| `api.info` | version, the method list, the event sequence | built |
| `show.status` | router id, AS, uptime, the peers, a summary | built |
| `show.peers` | one row per configured neighbor | built |
| `show.routes` | the Loc-RIB, one row per prefix, its best path | built |
| `show.rib` | every candidate path per prefix, with the decision | built |
| `show.text` | the Loc-RIB as a router prints it, for `bgp4r-cli -c` | built |
| `show.adj_in` | one peer's Adj-RIB-In, as received | built |
| `show.adj_out` | what was sent to one peer, and what was skipped | built |
| `show.fib` | what the daemon believes is in the kernel table, and what failed | built |
| `show.link_state` | BGP-LS routes: sent as a Producer, and received per peer | built |
| `show.unreachability` | Unreachability reports, SAFI 81 and EVPN route type 254: those this speaker makes, and those received per peer, with their reporters | built |
| `show.vpn` | the VPN-IPv4 and VPN-IPv6 routes received (AFI 1 and 2 / SAFI 128), one row each: RD, prefix, peer, next hop, labels, Route Targets, Site of Origin (`soo`), `originator_id` and `cluster_list`, best; and those this PE sends, with peer null, reason `local` and their `vrf`. A route with an SRv6 L3 Service TLV (RFC 9252) has `srv6`: `sid` (whole, put back together when transposed), `behavior`, `structure`, `transposed`, and `invalid` when section 7 makes it ineligible. An own row has `srv6` too when the route goes to an `srv6: true` neighbor, the SID as sent, and keeps its MPLS `labels`. With VRFs, a received route whose next hop a VRF resolved has `resolved` true, or false with `unresolved` saying why (RFC 4364 section 5, "VRFs" above) | built |
| `show.vpn_labels` | each exporting VRF's label: label, VRF, the action, installed or why not | built |
| `show.srv6_sids` | each SRv6 SID this PE gives out: SID, function, behaviour, VRF, table, family, installed or why not; a MAC-VRF's two, End.DT2U and End.DT2M, carry `macvrf`, its VNI (docs/design/evpn-srv6.md). `show.status` gains `srv6`, the locator, its prefix, structure and source. docs/design/srv6-services.md, pull request 4 | built |
| `show.evpn` | the EVPN routes received, types 2 and 3 (AFI 25 / SAFI 70), one row per path: RD, type, key fields, originator, VNI, `label` (the field's high 20 bits, the label over MPLS), next hop, Route Targets, encapsulation, MAC Mobility, PMSI Tunnel, best; `route_type`, `rd` and `mac` narrow it. With MAC-VRFs, `imported` (their VNIs), `valid` and `invalid` (why not installed). docs/design/evpn.md, pull requests 1 and 2 | built |
| `show.macvrfs` | the MAC-VRFs: VNI, RD, Route Targets, vtep4rd's state for the VNI, the flood VTEPs, the local and remote MAC counts, `encapsulation`; over MPLS also `labels` (ours) and `flood_labels` (each flood VTEP's BUM label); over SRv6 `sids` (ours, nil until installed) and `flood_sids` (each flood VTEP's End.DT2M SID). docs/design/evpn.md, pull request 2; docs/design/evpn-mpls.md, pull request 1 | built |
| `show.macvrf` | one MAC-VRF's MACs, `vni` required: the remote ones from type 2 routes, with their VTEP and sequence (and over MPLS their `label`, over SRv6 their `sid`), and the local ones vtep4rd learned on its ports; a port MAC that a remote route won is remote from the sync that tells vtep4rd, not local beside it until the next | built |
| `show.vrfs` | the VRFs: name, table, RD, Route Targets, the device's state, routes imported and installed; with an `srv6:` block, each VRF that gives out a SID has `srv6`: `sid`, `behavior` and `state` (installed, or why not), or a list of those with `family` under `srv6: per_af` | built |
| `show.vrf` | each VRF's imported routes: what is pushed, where it goes, installed or why not (`error`, which starts `unresolved:` for a next hop with no usable transport, RFC 4364 section 5); `vrf` picks one. A route over SRv6 has `transport` `srv6`, its `sid` and `mode` (`encap`), and the gateway and device of the kernel's route to the SID | built |
| `show.rpki` | the RTR caches of `rpki:`, one row each: address, port, preference, state, Session ID, serial, VRP counts, the three intervals (docs/rpki.md) | built |
| `show.rpki_vrps` | the VRPs origin validation uses now | built |
| `show.bmp` | the BMP stations of `bmp:`, one row each: where, up or connecting, sessions, messages sent, since when, the views monitored (docs/bmp.md) | built |
| `show.log` | the last N lines | built |
| `events.subscribe`, `events.unsubscribe` | a stream, one event per line | built |
| `peer.clear`, `peer.stop`, `peer.start` | one session | built |
| `peer.refresh` | a ROUTE-REFRESH, RFC 2918 and the RFC 7313 subtypes | built |
| `peer.specimen`, `peer.fault`, `peer.replay` | one message sent by hand, listed and never written into the Adj-RIB-Out | built |
| `peer.resend` | the daemon's own answer for each prefix a peer was sent by hand | built |
| `route.originate`, `route.withdraw` | our own prefixes | built |
| `link_state.unreachable` | the BGP-LS Producer's `unreachable`, `keep` or `withdraw`, as one commit | built |
| `evpn.clear_duplicate` | clears one MAC's duplicate mark (RFC 7432 section 15.1); `vni` and `mac`. docs/design/evpn.md, pull request 3 | built |
| `unreach.report`, `unreach.clear` | one Unreachability report added or withdrawn, as one commit of the `unreachability` block | built |
| `show.configuration` | the running configuration, or the candidate | built |
| `config.changed` | whether the candidate differs, as a **boolean** | built |
| `config.compare` | what the candidate changes, as **lines** | built |
| `config.replace` | the candidate, from lines | built |
| `config.load` | lines on top of the candidate | built |
| `config.commit` | check it, or do it | built |
| `config.discard` | the candidate back to the running one | built |
| `config.history` | the commits, newest first | built |
| `config.rollback` | an older configuration as the candidate | built |

**This table said `config.load`, `config.commit` and `config.compare`
and that was wrong twice over.** It named three methods where
routescope's Config pane calls **nine**, and one of the three it named,
`config.load`, is the one the driver never calls. Read in
`Drivers::Ospfd` at `7eabde1`: `running_config` calls
`show.configuration` with `format: 'set'`, again with `candidate: true`
when the candidate differs, and `config.changed`; `load_candidate`
calls `config.replace`; `candidate` calls `config.compare` and
`config.commit` with `check: true`; `commit_candidate` calls
`config.commit` with `comment:`; `discard_candidate` calls
`config.discard`; `rollbacks` calls `config.history`; and
`load_rollback` calls `config.rollback`. **A driver needs all nine, not
the subset the pane's main view uses**: `Config#with_candidate` in
routescope refuses the whole pane unless the driver answers `candidate?`
true, and `discard_candidate`, `rollbacks` and `load_rollback` are each
a route in its `app.rb` and a button in `ConfigPanel.tsx`.

**`config.load` is kept even though no driver calls it**, which is a
decision rather than an oversight. ospfv2 has it, and it is the method
that makes the API usable by hand: changing one key through
`config.replace` means sending the whole configuration back, and this
document's one principle is that every action a console takes must be a
command a person can type. `config.load` is that command.

Mutating methods are separate names rather than a flag, so a read-only
client is a list of methods and not a trust decision. The reads go
through `bgp/daemon/views.rb` and the writes through
`bgp/daemon/control.rb`, which is the same split one layer down, and
`bgp/daemon/api.rb`'s own test asserts that every method is named
`show.`, `api.`, `peer.` or `route.` and that the `peer.` and `route.`
ones are exactly the write side.

An unknown method answers an error naming the methods that exist, which
is the shape `Events#publish` already answers an unknown kind with, and
is what makes a typo self correcting. A method answering nothing reads
as a feature that is broken, which is why `config.*` was left out of the
registry entirely while it was a design rather than stubbed.

`api.info` carries `event_seq` beside the stream, and it is still worth
having: it is the number a reader resumes from, so a console can watch
the stream advance and know how far behind it is without subscribing at
all. `api.info`'s `methods` lists the two stream methods with the rest,
because a reader guessing a name wants every name.

**`events.subscribe` is the one method `handle` cannot answer**, since a
stream is many lines and `handle` returns one response. So the two event
methods are registered apart, in `Api::STREAM_METHODS`, and the loop that
owns the connection dispatches them. Asked through `handle` rather than
over a socket, `events.subscribe` is an unknown method, and a unit test
pins that.

### The event stream

**Exact, because routescope's driver reads these lines**, read in its
`Drivers::Ospfd::STREAM` and in ospfv2's own `lib/ospfv2/daemon/api.rb`.
The subscriber writes the ordinary request line and then reads:

```
-> {"id":2,"method":"events.subscribe","params":{"kinds":["session"],"since":120}}
<- {"id":2,"result":{"seq":131,"replayed":11,"kinds":["session"]}}
<- {"event":{"seq":121,"time":"...","level":"info","kind":"session","peer":"10.0.0.2",...}}
<- {"keepalive":"2026-11-02T03:18:31.004Z","seq":131}
-> {"id":3,"method":"events.unsubscribe"}
<- {"id":3,"result":{"unsubscribed":true}}
```

One JSON object per line, the `result` line first, then one `event` line
each as they happen. `since` replays whatever is kept above it and
`replayed` says how many lines came back that way, which is what a
reader resuming from a sequence number needs: a short answer and a quiet
stream are otherwise the same thing, and a synthetic `overflow` event
among the replayed lines is how the answer says something was lost.
`kinds` is echoed, and null when none was named. `seq` is **where the
stream has got to** and not the `since` it was asked with, so it is the
number to resume from next time.

**`peer` is bgp4r's own key where ospfv2 has `interface`**, and a console
maps it onto its own column. Interface is OSPF's word for a circuit, BGP
has none, and a peer is named by its address; naming it `interface` here
would be borrowing another protocol's vocabulary for a thing BGP does
not have. `bgp/events.rb` carries the same note.

**The keepalive line is not decoration.** With nothing written, a reader
cannot tell a quiet lab from a socket that died, which is the
gap-against-quiet failure `bgp/events.rb` already publishes a synthetic
overflow event for one step further on. So after `Api::KEEPALIVE`
seconds of silence one line goes out carrying the time and the sequence
the stream has reached.

**`events.unsubscribe` ends the stream and the connection takes requests
again**, so a console does not need a second socket to stop watching.
The subscription is closed **before** that reply is written, not after,
so a caller that read the reply can go on to assert that the subscriber
is gone; closing it afterwards left a window a test found about one run
in five. Any other request on a streaming connection is refused with a
line of its own and the stream goes on: a request answered mid stream
would interleave with the event lines, and dropping the stream over a
stray line would lose the events the caller asked for.

**One thread per connection and no extra thread.** The connection's own
thread polls three things in turn: a line arriving, an event waiting and
the keepalive deadline, so `MAX_CLIENTS` bounds the subscribers as it
bounds everything else.

### What each new method answers, and the decisions in them

**`show.adj_in` and `show.adj_out` take a required `peer`**, the address
of one configured neighbor, and an unknown one is refused naming the ones
there are. A per peer view has no sensible default: the first configured
neighbor would be an answer about a peer nobody asked about, and every
peer at once is what the page envelope exists to prevent.

**`show.adj_in` is the routes as received**, before import policy, which
is the thing no other view answers: RFC 4271 section 5.1.5 says a
LOCAL_PREF from an external peer must be ignored and `Table#import` drops
it, so the value the peer sent is in these rows and nowhere else. Each
row carries `best`, which says whether that path is the one that won.

**`show.adj_out` is the attributes that went out and not the Loc-RIB's.**
The export rules rewrite AS_PATH, NEXT_HOP, LOCAL_PREF and MED per peer,
so a row here is what the peer was really told. It holds a
`Path_attribute` and not a `Route`, so there is no `from` and no `local`:
a key with a made up value would be worse than no key.

**`show.fib` is what the daemon believes is installed and not what the
kernel holds.** `Fib` records what a command that exited 0 did, so these
rows are bgp4r's own account; `ip route show` is the other question and a
person asks it with `ip`. `fib.configured` is what tells a daemon with no
`fib:` in its configuration from one whose table happens to be empty,
since both answer no rows.

**`show.link_state` answers BGP-LS routes, one row per route, in the
page envelope.** First the routes this daemon sent as a Producer, with
`peer` null, then the routes it received, per peer. The row is the same
on both sides, so a collector and its Producer answer the same rows
apart from `peer` and `since`. It takes `offset` and `limit` and no
`prefix`, since a BGP-LS route is not keyed by one. The table is
outside the RIB, so this view does not take the RIB's lock.
`docs/bgp-ls.md` section 12 has the row.

**`show.log` answers text, and that is where it parts company with
ospfv2's `show.log`, which answers its event list.** It can, because in
ospfv2 every non-debug log line is published as an event. bgp4r is not
built that way: `bgp/events.rb` is published from two places, a session's
state changes and a NOTIFICATION, and every other line goes straight to
`Log` from wherever it happened, so the same implementation here would
answer three entries where the log holds three hundred and call that the
log. So a ring of formatted lines sits in front of the real log
destination and sees every line the library writes;
`bgp/daemon/log_ring.rb` has the decision and the two other things it
rejected, which were reading the `--log` file back and publishing each
line as a `:log` event. A program that wants structure reads
`events.subscribe`; the log is for a person.

**`peer.clear` resets a session and `peer.stop` takes the peer
administratively down**, which is the whole difference: without the
shutdown flag the reconnect loop dials again after the retry interval and
a `peer.stop` reads as a session that flapped. A shut down passive peer
refuses the connection the listener hands it, because a passive peer
cannot be stopped by not dialling. Both are idempotent.

**Each sends a Cease first when the session is up**, which is what a
router does: RFC 4486 section 4 asks a speaker that "decides to
administratively reset the peering" for Administrative Reset, subcode 4,
and one that decides to "administratively shut down its peering" for
Administrative Shutdown, subcode 2. So `peer.clear` sends 6/4 and
`peer.stop` 6/2, and `Neighbor#stop` waits for its writer, so the Cease
reaches the wire before the socket closes. The answer gains one key,
`notification`, which is `cease/administrative_reset` or
`cease/administrative_shutdown`, and null when no session was up to send
it on. On a session that exchanged RFC 8538's N bit (`graceful_restart`,
above) the Cease may go inside a Hard Reset, named
`cease/hard_reset/administrative_shutdown`; `hard`, true or false,
chooses. `bgp4r-cli`'s `clear bgp` and `disable bgp` go through these two
methods, and so does `bgp4rd --interact`'s `clear` and `shutdown`. A
commit's bounce sends Cease 6/6, "Other Configuration Change", which RFC
4486 section 4 asks for from a speaker that resets a peering "due to a
configuration change other than the ones described above"; a `SIGHUP`
reload is a commit, so it sends the same.

**`peer.refresh` is RFC 2918 section 3's message with RFC 7313 section
3.2's Message Subtype**, which that RFC redefines out of RFC 2918's
Reserved octet: 0 a normal request, 1 the beginning of a route refresh
operation, 2 its end, 255 Reserved. `subtype` takes those numbers or the
three names `BGP::Route_refresh` answers to, `normal`, `borr` and `eorr`,
and any octet value encodes, so a router can be watched handling one the
RFC does not define. It is counted in the peer row's `refresh` and
published as a `refresh` event, as an answer's messages are. **Nothing checks that the peer advertised capability
2**, which is Conventions rather than an omission: a tool for testing the
protocol has to be able to send a refresh to a speaker that never asked
for one. What is refused is a session that is not Established, because
there is no connection to write to.

**`peer.specimen`, `peer.fault` and `peer.replay` send by hand**, and
`bgp4rd --interact` adds `ship` for a message object. A `BGP::Specimen`
by `name`, a `BGP::Fault` by `case`, octets by `hex`, each with an
optional `peer`, and the first two with `prefix` or `prefixes` and
`next_hop`. They build what `bgp4r-sim` builds for the same name, so
one name is one set of octets for both programs. **The Adj-RIB-Out is
never written for them**, because after one the daemon cannot know what
the peer holds; each prefix they touch is listed under `hand` in
`show.adj_out` and counted as `hand` on the peer's `show.peers` row,
both present only when the list is not empty. A row clears when the
daemon sends the prefix the normal way, when the session ends, or on
`peer.resend`, which sends the route where export has one and a
withdrawal where it does not, whatever the Adj-RIB-Out says. **The
configuration's `mark` goes on a specimen and never on a fault or a
replay**, since those are the message under test. docs/console.md
section 10 has the decision and bgp/daemon/hand.rb the list.

**`route.originate` takes the `originate:` block's own keys**, so the
runtime vocabulary is the configuration vocabulary and a prefix
originated here carries the same attributes, built by the same method, as
one originated at start-up. Two of them are deliberately not settable:
AS_PATH starts empty, because RFC 4271 section 5.1.2 wants it empty
toward an internal peer and our AS alone toward an external one, and
NEXT_HOP is a placeholder, because section 5.1.3 makes it ours on each
session. It validates nothing, so an ORIGIN no RFC defines goes in.

**It adds the configuration's `mark`**, a mapping of the three community
keys, to each route it makes, and `marked` in the answer says whether it
did. A route made through this method or at the `bgp4rd --interact`
prompt is one a person made by hand, and the mark lets a router that
receives it act on that. An `originate:` block in the file is not
marked. The mark is read from the running configuration on each call, so
it is a live key in a commit. A key it does not read, or a community it
cannot parse, is refused when the file is read and by a commit, naming
`mark`. docs/console.md section 10 has the decision.

**`route.withdraw` answers `not_held` rather than refusing it.**
Withdrawing a route nobody has is not an error, and a caller walking a
list wants to know which ones did nothing. Membership is read before the
withdrawal and not inferred from the change list, which is ambiguous: a
prefix another peer also advertises can be withdrawn by us and leave the
Loc-RIB unchanged, because that peer's route then wins.

**An unknown parameter name is refused by every write method**, naming
what it does take. An ignored body key is a wrong answer and not a
missing one, which is the rule `Speaker#export_options` already applies
to a node file: a typo that silently drops the MED is the worst of both.

## The candidate configuration

A second copy of the running configuration that can be edited, compared,
checked, committed, discarded and rolled back. `bgp/daemon/candidate.rb`
holds it and `bgp/daemon/config.rb` is the text it speaks.

```sh
# in the VM
bgp4r-cli -c 'show configuration'
bgp4r-cli config.load '{"lines":["set neighbors 10.0.10.1 hold_time 60"]}'
bgp4r-cli config.compare
bgp4r-cli config.commit '{"check":true}'
bgp4r-cli config.commit '{"comment":"hold time"}'
```

### Set lines, and why not YAML

bgp4rd's configuration is a YAML file and this is a second rendering of
it, one line per leaf, which is a cost worth stating a reason for.
Answering YAML text would satisfy the driver, which only normalizes and
diffs text, and it was rejected on three grounds:

* **A `config.compare` line has to mean something on its own**, because
  the pane lists those lines as the change list. `set neighbors
  10.0.10.1 hold_time 60` names its whole leaf path. The YAML diff of
  the same edit is `- hold_time: 30` and `+ hold_time: 60`, which does
  not say which neighbor, and a list of those cannot tell two neighbors
  apart.
* **`config.replace` takes lines, and YAML's lines are not
  independent.** A set line carries its own path, so their order does not
  matter and each is complete. A YAML line means what its indentation
  and the lines above it make it mean, so a caller that reflowed the file
  gets a different tree or a parse error.
* **A commit has to classify what changed**, and that is per leaf path,
  which the set-line comparison already yields.

The fourth argument is the one a reader expects and it is weaker in
fact: `Drivers::Ospfd::SECRETS` is
`/\b(key|simple-password)(\s+)(...)/`, which wants whitespace after the
key name, so it matches `set ... key hunter2` and does **not** match
YAML's `key: hunter2`, where the colon is where the `\s+` has to be. A
driver copying that regexp would leak a YAML secret. Two keys are
secrets: a neighbor's `password` and its `tcp_ao` keys' `key`. Both
renderings carry them as the file does, so `config.replace` keeps them,
and their set lines, `set neighbors ADDRESS password KEY` and `set
neighbors ADDRESS tcp_ao keys 0 key KEY`, have the whitespace a mask
wants. Masking is the reader's.

The grammar, with the four kinds of list a YAML file needs a key for,
and the two empty tokens, is in `bgp/daemon/config.rb`'s own header.
`{}` and `[]` are both there, and the second is not symmetry: `clients:
[]` and no `clients` key mean **opposite** things, measured in
`bgp/rib/export.rb`, where `Export#clients?` answers true for every
internal peer given no list and false given an empty one.

### What a commit does to a running speaker

A key is one of three things, and the commit says which rather than
hoping:

| Effect | Keys | What a commit does |
|---|---|---|
| live | `log_level`, `originate`, `mark`, `link_state unreachable`, `unreachability`, a neighbor's `description` | applies it, and nothing on the wire stops |
| bounce | a neighbor's `as`, `hold_time`, `capabilities`, `connect`, `port`, `retry`, `end_of_rib`, `graceful_restart`, `long_lived_graceful_restart` | ends that session and lets it come back |
| bounce all | `announce` | ends every session and lets them come back |
| restart | everything else | **refuses the commit**, naming the key |

**A restart-class change is refused, and that is the honest answer of
three possible ones.** A commit could apply `router_id`, which it
cannot; record it in the running configuration and warn, which makes
`show.configuration` describe a speaker that does not exist; or refuse.
The second is the one to avoid, because this document's own rule is that
a commit must not claim to apply a key it ignored, and a running
configuration that disagrees with the running speaker is that claim in
the one place a reader goes to check it. So it is refused, in `errors`,
with the mechanism in the message, and the running configuration goes on
being true.

**Each group is refused for a measured reason**, and the reasons worth
reading are `export`'s and `fib`'s, because both moved once already.
They used to be refused together, because `Table#on_change` appended to
a list of listeners and there was no way to take one off, so a stopped
`Router` went on advertising. That is fixed: `Table#off_change` exists
and `Router#stop` and `FibInstaller#stop` use it. **The two reasons now
differ.** `fib` is held up by the daemon alone: `@fib` is set in
`Speaker#initialize` and `install_fib` runs once in
`Speaker#start_rib`, and `Speaker#reconfigure` reads neither, so there
is nothing to apply the change to. The library would take it, because
stopping a `FibInstaller` flushes and a new one installs the whole
Loc-RIB. `export` is held up by the library as well, and by something
sharper: **a replacement `Router` starts with empty Adj-RIB-Outs**, so a
route the new rules refuse is never withdrawn from a peer that holds it,
since `Router#item_for` only withdraws a prefix its own Adj-RIB-Out has.
Measured by replacing a reflecting `Router` with a non-reflecting one:
the new one records `:ibgp_to_ibgp` in `skipped`, sends no withdrawal,
and the peer keeps the route. A neighbor added or taken away
is refused because `@peers` is built in `Speaker#initialize` and read
from every session thread with no lock, and whether anything listens for
a passive peer is decided once in `Speaker#start`. A neighbor's `record`
is refused because its `Recorder` counts `established_count` and `flaps`
**across** sessions, so a bounce deliberately leaves those alone and
replacing it would reset them.

**`warnings` is where a bounce is reported**, because a bounce is
something that happened to the session rather than something that went
wrong: `"the session with 10.0.10.1 was bounced after a Cease 6/6, Other
Configuration Change"`, where the Cease part is there only when a
session was up to send it on.
A `check` says it in the future tense, so a person sees what a commit
would cost before paying it, and a passive peer is named as one, since
`config.commit` can end its session and not bring it back: only the peer
can dial.

**It refuses a configuration it cannot act on, and nothing else.**
Nothing here validates what goes on the wire, per Conventions. What
`config.commit` does refuse, besides a restart-class change, is a
neighbor a session cannot be built from at all, and that check is **a
dry run of `Peer#new_neighbor`** rather than a list of rules: the method
a bounce is about to call is the one that says whether it can be called,
so a bad capability name comes back with `Neighbor#capability`'s own
message, which names every name there is. It opens no socket.

### SIGHUP

**SIGHUP is a reload**, and it is `config.replace` followed by
`config.commit` so that it cannot drift from the methods a console
calls. A key that needs a restart is refused by the commit, so the
reason goes in the log and the running configuration stays true; that is
function 9 above, "reload its configuration without dropping sessions it
need not drop", and the sessions it need not drop are the ones whose keys
did not change.

**A reload builds its configuration the same way start-up does**,
through `Server.with_defaults`. Without that the reloaded file lacks
`rib: true`, which `with_defaults` adds, so every reload of an ordinary
file compared as `delete rib` and was refused as restart class. Found by
the test rather than by reading.

## The JSON

`show.status`, which is the shape routescope's `#bgp(container)` wants:

```json
{ "router_id": "10.255.0.1", "as": 65000, "route_reflector": false,
  "cluster_id": null, "uptime": 412,
  "peers": [
    { "address": "10.0.10.1", "router_id": "10.255.10.1", "remote_as": 65010,
      "state": "established", "description": "inj1", "uptime": 380,
      "received": 4, "sent": 2, "best": 2, "type": "ebgp",
      "flaps": 0, "inq": 0, "outq": 0, "held": 0,
      "last_error": null, "updates": 6,
      "capabilities": [ { "name": "As4", "code": 65, "capability": { "as": 65010 } } ] } ],
  "summary": { "established": 1, "peers": 2, "rib": 7, "paths": 9, "originated": 1 } }
```

States are lowercase and are RFC 4271 section 8's: `idle`, `connect`,
`active`, `opensent`, `openconfirm`, `established`. `router_id` on a peer
is nil until the OPEN arrives, which is what lets a map draw a session
that has not come up.

**A route reflector says so**, RFC 4456. `route_reflector` is true
when the export rules reflect, from `export.route_reflector` or a
neighbor's `route_reflector_client` flag, and `cluster_id` is then the
ID it prepends to a CLUSTER_LIST: `export.cluster_id`, or the router ID
by default. Both are false and null otherwise. A peer row gains
`route_reflector_client` only on a reflector, true or false, from
`Export#client?`, so it says what the export rules decide. With
`route_reflector: true` and no client list that is every internal
peer, which is the single cluster case of section 6.

**A session with a socket says its own address**: its row gains
`local_address`, the local IP address of the session's TCP socket,
`"10.0.10.2"`, which is FRR's `hostLocal`. A CE's socket is bound to
its VRF device, so the address is the one in the row's `vrf`. An IPv4
peer on an IPv6 listener reads as the IPv4 address, not
`::ffff:10.0.10.2`. A row with no session, or one that ended, has no
such key. routescope's `docs/design/device-topology.md` reads it to put
the session on the port that holds the address.

**A neighbor with `bfd: true` says how its BFD session is**: its row
gains `bfd`, `up`, `down`, `init` or `admin_down` as bfdd4r last told
it, or `unknown` before it has told one and while bfdd4r is away. Other
rows have no such key. docs/bfd.md.

**A neighbor with `ttl_security` says so**: its row gains
`ttl_security`, `{"hops": 1, "min_ttl": 255}`. Other rows have no such
key.

**A neighbor with `password` or `tcp_ao` says so, and not the key**:
its row gains `auth`, `md5` or `tcp-ao`. Other rows have no such key.

**A session whose End-of-RIB has come says for which families**: its
row gains `end_of_rib_received`, `[{"afi": 1, "safi": 1}]`, in the
order they came. Other rows have no such key.

**A session that has read, sent or ignored a ROUTE-REFRESH says how
many**: its row gains `refresh`. Here a peer with capability 70 sent
three routes, a BoRR, and one of them again, and its EoRR has not come:

```json
{
  "received": {
    "borr": 1
  },
  "sent": {},
  "answered": 0,
  "ignored": 0,
  "stale": 2,
  "waiting": [
    {
      "afi": 1,
      "safi": 1
    }
  ]
}
```

where `received` and `sent` count messages by subtype (`normal`,
`borr`, `eorr`, and `other` for any other), and `answered` and
`ignored` count requests. `stale` is how many of the peer's routes are
marked stale now, in every table, and `waiting` the families whose
BoRR came and whose EoRR has not, as `{"afi": 1, "safi": 1}`. A new
session starts at zero. Other rows have no such key.

**A route marked stale says so on its row**: `stale` is `refresh`
while it waits for its EoRR, on the rows of `show.routes`, `show.rib`, `show.adj_in`,
`show.vpn`, `show.vrf`, `show.evpn`, `show.link_state` and
`show.unreachability`. A fresh route's row has no such key. `restart`
is a route kept through a peer's graceful restart; `long_lived` a route
in its LLGR period (RFC 9494). A route that carries LLGR_STALE, received
or attached, has `llgr_stale: true` too.

**A peer with `graceful_restart` says where its restart is**: its row
gains `graceful_restart`. Here the peer is away:

```json
{
  "state": "restarting",
  "families": [
    {
      "afi": 1,
      "safi": 1
    }
  ],
  "seconds_left": 120,
  "notification": false,
  "long_lived": []
}
```

`state` is `restarting` while the peer is away and its routes are kept,
with `seconds_left` on its Restart Time; `long_lived` while a family
is in its LLGR period, with `seconds_left` on the soonest LLST;
`helper` while a family waits for its End-of-RIB, with `seconds_left`
on `stale_time`; null otherwise, with no families. `notification` is
whether the last session exchanged RFC 8538's N bit. `long_lived` lists
each family in its LLGR period and the seconds its LLST has left, `[]`
when none. Other rows have no such key.

**A CE's row, and a row whose session negotiated a VPN family, say
more**, for routescope's L3VPN views (routescope
`docs/design/l3vpn-views.md`, pull request 1). A CE neighbor's row
gains `vrf`, its VRF's name. Both gain `families`, one entry per family
with what was received and sent:

```json
"families": [ { "family": "unicast",  "received": 0, "sent": 0 },
              { "family": "vpn-ipv4", "received": 4, "sent": 2 },
              { "family": "vpn-ipv6", "received": 2, "sent": 1 } ]
```

A CE's session is IPv4 unicast in its VRF and outside the RIB, so its
row's `received` stays 0, and its one entry, `ipv4`, counts the routes
the CE sent into the VRF and those sent back to it. On a VPN session
`unicast` repeats the row's `received` and `sent`, IPv4 and IPv6
together as the RIB counts them, and each VPN family the session
negotiated follows: received from the VPN table, sent by this PE's VRFs
and by the reflector. A unicast speaker's rows have neither key, as
they always had.

A session that negotiated L2VPN EVPN gains `families` too, with an
`evpn` entry: `received` counts the type 2 and 3 routes held from the
peer, and `other_types` the routes of other types it announced, which
the EVPN table does not keep (docs/design/evpn.md, decision 1). `sent`
is 0 until the speaker sends EVPN routes:

```json
"families": [ { "family": "unicast", "received": 0, "sent": 0 },
              { "family": "evpn", "received": 3, "sent": 0, "other_types": 1 } ]
```

**Every path row of every view carries `originator_id` and
`cluster_list`**, RFC 4456 section 8, as it carries the three community
lists: null and an empty list for a route that was never reflected. In
`show.adj_out` they are what the peer was sent, so a reflector's own
ORIGINATOR_ID and cluster ID show there and not in the Loc-RIB.

**A global route over SRv6 has `srv6` on its rows** (RFC 9252 sections
5.3 and 5.4), in `show.vpn`'s shape: `sid`, `behavior`, `structure`,
`transposed`, and `invalid` when section 7 makes it ineligible. A
received route has it in `show.routes`, `show.rib` and `show.adj_in`,
read from its Prefix-SID; `show.adj_out` has the SID a route was sent
with; `show.fib` has the SID a prefix was installed toward; and a route
this daemon originates has, in `show.routes` and `show.rib`, the global
SID it is sent with while a neighbor has `srv6: true` and the SID is
installed. A route with no SRv6 L3 Service TLV has no such key.

**Measured on 2026-11-02 rather than assumed: every state bgp4r's FSM
reaches is in that list once downcased.** The ones it sets are `:Idle`,
`:Active`, `:OpenSent`, `:OpenConfirm` and `:Established`. It never
enters `:Connect`, going straight to `:Active` when it opens the socket,
and `:OpenRecv` is in `Neighbor`'s `is_*?` helpers and is never set.
That matters because routescope validates against the closed list and
**drops** a value outside it, so a wrong case or a stray name shows as
an empty peer list rather than an error.

**`capabilities` is the structured form and not a list of names**, which
is a correction to the example this document carried. A name like
`as4_byte` is what a script *asks* for, and `Neighbor::CAPABILITIES` maps
six such spellings onto `CAP::As4` alone, so there is no reverse mapping
to answer with. What is here is each capability's class name and its own
`to_hash`, which is what the lab state file already carries and is
strictly more information than a name. #228's entry in `lab/README.md`
has the shape.

**Which keys are whose, because a Table has no session state.** The view
in `bgp/rib/view.rb` answers `address`, `remote_as`, `router_id`,
`type`, `received`, `best` and, in router mode, `sent`. The daemon adds
`state`, `description`, `uptime`, `flaps`, `last_error`, `updates` and
`capabilities`, which come from the sessions, and `uptime` and
`summary.established` of its own.

**`inq`, `outq` and `held` say whether this speaker is done with its
work**, which is what routescope's `bgp_drained` asks. BGP does not
converge the way a link state protocol does: what matters for one
speaker is that its sessions are up, it has sent what it has to send,
and it has processed what it received. So:

* `inq` is what was received and is not in the table yet: events the
  session has not dispatched, plus its UPDATEs the RIB worker has not
  applied (`Rib::PeerFeed#unapplied`).
* `outq` is what is not on the wire yet: the session's output queue,
  plus the RIB worker's items that send something
  (`Rib::PeerFeed#unsent`). Those belong to no one peer, since one
  Loc-RIB change goes to every peer, so they count against each.
* `held` is what the MinRouteAdvertisementInterval holds back for this
  peer (RFC 4271 section 9.2.1.1). It still has to go, so a speaker
  holding one is not done. nil with no router.

nil means not reported, never 0: a session with no Neighbor yet has no
queues to read.

Two more things the daemon does rather than the view, each because the
view answers a different question:

* **The peer list is every configured neighbor**, where the view lists
  the peers the table has seen. A neighbor that has never come up has no
  Adj-RIB-In and no Adj-RIB-Out, so the view does not list it at all,
  and a peer table that hides the peers that are down hides the
  interesting ones. Such a peer still answers `received`, `sent` and
  `best` as 0, which is the view's own rule that a key with a value is
  an answer: a peer with no session holds no routes.
* **`summary.peers` is the configured count**, for the same reason.

`show.routes`, one row per prefix, inside the page envelope above:

```json
{ "rows": [
    { "prefix": "10.255.10.0/24", "next_hop": "10.0.10.1", "as_path": "65010",
      "origin": "igp", "med": 100, "local_pref": 100, "from": "10.0.10.1",
      "path_id": null, "local": false, "paths": 2, "best": true,
      "decided_by": "med" } ],
  "total": 7, "offset": 0, "limit": 500, "next_offset": null }
```

`show.rib`, which is the daemon's own answer and has no counterpart in
any router's output:

```json
{ "rows": [
    { "prefix": "10.255.10.0/24", "decided_by": "med",
      "paths": [
        { "from": "10.0.10.1", "next_hop": "10.0.10.1", "as_path": "65010",
          "local_pref": 100, "med": 100, "best": true, "usable": true,
          "lost_at": null, "reason": "best path, decided at the med step" },
        { "from": "10.0.11.1", "next_hop": "10.0.11.1", "as_path": "65010",
          "local_pref": 100, "med": 200, "best": false, "usable": true,
          "lost_at": "med",
          "reason": "higher MED from the same neighbouring AS" } ] } ],
  "total": 7, "offset": 0, "limit": 500, "next_offset": null }
```

`Decision::Result` is `Struct.new(:best, :reason, :eliminated)` with
`eliminated` a path to step map, so this is a serialisation and not a new
computation. `reason` is words for a person.

**Both examples above are what the library answers**, measured against
it rather than written from the design. Two things in the shapes this
document first gave were wrong and are corrected in them, both found in
#230:

* The `show.rib` example gave the **best** path `"reason": "med"`, the
  step symbol, where the prose says `reason` is words for a person. The
  view makes every `reason` words and puts the step in `decided_by` on
  the prefix row, which is where `Decision::Result` keeps it: one step
  per prefix rather than one hidden in whichever path won.
* `show.status`'s peer row is mostly a **session** fact, and the split is
  written out above the `show.routes` example.

`lost_at` is one of **twenty** values the decision process already uses,
measured on 2026-11-01 rather than written from memory, and this said
fourteen until the fifteenth was measured in #230. Twelve tie-break steps,
in `Decision::STEPS` order:

```
llgr_stale  rpki_invalid  local_pref  as_path_length  origin  med
ebgp_over_ibgp  igp_cost  router_id  cluster_list_length  peer_address
path_id
```

Seven that drop a path before any comparison, `Decision::INELIGIBLE`:

```
srv6_sid_invalid  srv6_sid_unreachable  next_hop_unreachable  as_loop
originator_id_loop  cluster_list_loop  rpki_reject
```

`srv6_sid_invalid` and `srv6_sid_unreachable` are RFC 9252's, for a VPN
route carrying an SRv6 L3 Service TLV whose SID cannot be used (section
7) or does not resolve (section 5). Only `show.vpn` and `show.vrf` file
them, as a path's `reason` and a route's `error`: no unicast route asks
for a SID (docs/design/srv6-services.md, "Receiving").

`rpki_invalid` and `rpki_reject` are origin validation's, `rpki:` with
`invalid: prefer_less` and `invalid: reject` (docs/rpki.md); without
them neither is filed. `llgr_stale` is long-lived graceful restart's,
`long_lived_graceful_restart` (RFC 9494 section 4.4): a path carrying
LLGR_STALE from a peer bgp4rd helps loses to any that does not.

And `duplicate`, the twentieth, which `Decision#best` files when only
identical routes are left after every step. **No Table can produce it**,
because an imported route is keyed by its peer and its Path Identifier
and a `Peer` is its address, so two candidates always differ at
`peer_address` or at `path_id`; `Decision#best` is public and pure, so a
caller can. A reader of this list wants it anyway, since the daemon will
answer it the day something else feeds the decision process.

Two things in that list are worth a reader's attention. `igp_cost` is
always 0 here unless a resolver is given, because the daemon has no IGP.
And `cluster_list_length` sits between `router_id` and `peer_address`,
which is RFC 4456 section 9 putting it between RFC 4271's steps f and g.

`show.adj_in`, one row per path the peer sent, inside the page envelope:

```json
{ "rows": [
    { "prefix": "10.255.10.0/24", "from": "10.0.10.1", "next_hop": "10.0.10.1",
      "as_path": "65010", "origin": "igp", "local_pref": 120, "med": 100,
      "path_id": null, "local": false, "best": true } ],
  "total": 4, "offset": 0, "limit": 500, "next_offset": null }
```

**That `local_pref` is the point of the view.** An external peer sent it,
so RFC 4271 section 5.1.5 says to ignore it and `Table#import` drops it;
`show.routes` for the same prefix answers null. The Adj-RIB-In is what
the peer sent, so it is here.

`show.adj_out`, one row per prefix and Path Identifier, with `skipped`
beside the page:

```json
{ "rows": [
    { "prefix": "10.255.10.0/24", "path_id": null, "next_hop": "10.0.20.1",
      "as_path": "65000 65010", "origin": "igp", "local_pref": null,
      "med": null, "communities": ["65000:1"],
      "extended_communities": [], "large_communities": [],
      "originator_id": null, "cluster_list": [] } ],
  "total": 1, "offset": 0, "limit": 500, "next_offset": null,
  "skipped": { "total": 1,
               "rows": [ { "prefix": "10.255.11.0/24",
                           "reason": "back_to_sender" } ] } }
```

**The three examples above were measured against the library** rather
than written from this design, which is the rule #230 earned when two of
the shapes here turned out wrong. `med` and `local_pref` are null in the
`adj_out` row because MULTI_EXIT_DISC does not cross into another AS (RFC
4271 section 5.1.4) and LOCAL_PREF never goes to an external peer
(section 5.1.5): those two nulls are the export rules showing through,
not missing data.

`show.fib`, with the facts that are not per prefix beside the page:

```json
{ "rows": [ { "prefix": "10.255.10.0/24", "next_hop": "10.0.10.1" } ],
  "total": 1, "offset": 0, "limit": 500, "next_offset": null,
  "fib": { "configured": true, "backend": "ip route, table 100, proto bgp",
           "total": 1,
           "failed": [ { "prefix": "10.255.11.0/24",
                         "error": "Error: Nexthop has invalid gateway." } ],
           "skipped": [] } }
```

`skipped` names a prefix the FIB chose not to install, with a reason.
`originated` is a prefix this daemon originates: its NEXT_HOP is the
router ID until the export step replaces it per session, so the kernel's
own route for it, connected or static, is what forwards to it.
`no_next_hop` is a route with no NEXT_HOP, which a live table never
decides as best.

`show.log`, the last lines, oldest first:

```json
{ "lines": ["02:13 INFO -- : bgp4rd 0.5.0 up, AS 65000, ..."],
  "kept": 1, "keeps": 2000 }
```

`keeps` 0 says nothing is kept at all, which is a daemon that set up no
logging rather than one whose log is empty.

The write methods, each answering what it did, so a caller can assert on
it rather than reading a view back:

```json
peer.clear    {"peer":"10.0.10.1","cleared":true,"was":"established","state":"idle","shutdown":false,"notification":"cease/administrative_reset"}
peer.stop     {"peer":"10.0.10.1","was":"established","state":"idle","shutdown":true,"notification":"cease/administrative_shutdown"}
peer.start    {"peer":"10.0.10.1","state":"idle","shutdown":false,"connect":true}
peer.refresh  {"peer":"10.0.10.1","afi":1,"safi":1,"subtype":0,"sent":true}
route.originate {"originated":["10.255.0.0/24"],"total":1,"changes":1,"rib":7,"marked":false}
route.withdraw  {"withdrawn":["10.255.0.0/24"],"not_held":[],"total":1,"changes":1,"rib":6}
```

Sending by hand, measured against the library, then what `show.adj_out`
answers under `hand` and the `resend` that follows. The replayed octets
are not a message, so their row is the whole peer and `resend` keeps it,
since only the session ending can settle it:

```json
peer.specimen {"specimen":"large_communities","prefixes":["10.30.0.0/24"],"marked":false,"sent":[{"peer":"10.0.10.1","prefixes":["10.30.0.0/24"]}]}
peer.fault    {"case":"origin_value","prefixes":["10.10.0.0/24"],"sent":[{"peer":"10.0.10.1","prefixes":["10.10.0.0/24"]}]}
peer.replay   {"octets":2,"sent":[{"peer":"10.0.10.1","prefixes":[null]}]}
"hand": {"total":3,"rows":[{"prefix":"10.30.0.0/24","verb":"specimen large_communities","at":"2026-11-05T01:42:52.161Z"},
                           {"prefix":"10.10.0.0/24","verb":"fault origin_value","at":"2026-11-05T01:42:52.161Z"},
                           {"prefix":null,"verb":"replay","at":"2026-11-05T01:42:52.161Z"}]}
peer.resend   {"peer":"10.0.10.1","resent":[],"withdrawn":["10.30.0.0/24","10.10.0.0/24"],"hand":1,
               "kept":[{"prefix":null,"verb":"replay","at":"2026-11-05T01:42:52.161Z"}]}
```

`resent` is empty there because that daemon has no `export:`, so its
answer for every prefix is a withdrawal.

`changes` is how many Loc-RIB changes it caused, which is not always the
same as `total`: see `route.withdraw` above.

The configuration methods. `show.configuration` answers **text** and the
rest answer what their own name says:

```json
show.configuration  "set router_id 10.255.0.1\nset as 65000\n..."
config.changed      true
config.compare      ["set neighbors 10.0.10.1 hold_time 60"]
config.replace      {"errors":[]}
config.load         {"errors":[]}
config.commit       {"ok":true,"errors":[],"warnings":["the session with 10.0.10.1 was bounced after a Cease 6/6, Other Configuration Change"],"changes":["set neighbors 10.0.10.1 hold_time 60"]}
config.discard      {"discarded":true,"changed":false}
config.history      [{"time":"2026-11-02T03:18:31.004Z","comment":"hold time","changes":1}]
config.rollback     {"rollback":1,"changed":true}
```

**Four of those shapes are not bgp4r's to choose**, and a mismatch is a
wrong answer rather than a missing one. `config.changed` is a **bare
boolean**, which `Drivers::Ospfd#running_config` uses as one directly.
`config.compare` is a **bare Array of lines**, which the driver maps over
to mask. `config.replace` answers a Hash with an `errors` key, which the
driver reads and treats as success when it is empty. And
`config.commit`'s four keys are read one by one: `ok` to decide whether
to raise, `errors` and `changes` through the mask, `warnings` as they
are.

**`show.configuration` answers YAML unless asked for `set`**, which is
the other way round from ospfd's curly braces: this configuration **is**
a YAML file, so the form a person recognises is the one they get with no
argument, and the driver passes `format: 'set'` already. `candidate:
true` answers the candidate instead of the running one.

**`config.history` row `i` describes rollback `i`**, which is what
`Drivers::Ospfd#rollbacks` relies on when it labels each row with its
own index: rollback 0 is the running configuration, rollback 1 is what
was running before the newest commit. The oldest kept configuration is
the file as it was read and has no history row of its own.
`Candidate::ROLLBACKS` bounds both.

# bgp4r-sim, the injector, with routegen

**Built**, in `bgp/sim/` over `exe/bgp4r-sim`, with `bgp4r sim` and
`bgp4r routegen` on the umbrella. Everything in this part of the
document describes what runs; where the implementation found this design
wrong it is corrected in place and says so.

```
bgp/sim.rb               requires the rest; not loaded by bgp4r.rb
bgp/sim/sent.rb          what it has sent: the counters and the feeds,
                         which is BGP::Daemon::Recorder's five keys for
                         the send side
bgp/sim/injector.rb      the eleven actions, over a BGP::Daemon::Speaker's
                         sessions
bgp/sim/views.rb         the five reads; a subclass of
                         bgp/daemon/views.rb, so `status` and `peers`
                         are the daemon's own shape and cannot drift
bgp/sim/http.rb          the HTTP server and the two path tables
bgp/sim/server.rb        bgp4r-sim itself
bgp/sim/routegen.rb      bgp4r routegen
exe/bgp4r-sim
```

One test file each under `test/unit/sim/`, and
`test/functional/sim_test.rb` over the real HTTP API and a real session,
which is the only test that can say an HTTP request reaching the process
puts the octets another speaker reads.

## Functions

1. **Bring sessions up**, dialling or waiting, with any capability set,
   including ones that disagree with what it then sends.
2. **Announce and withdraw** on command: a prefix list, or a generated
   range, with any path attributes.
3. **Change an attribute** on something already announced, so a scenario
   can move one input and watch a router re-decide.
4. **Generate at scale.** This is routegen, below.
5. **Inject a fault** by name from `BGP::Fault::CATALOG`, which is the
   eighteen RFC 7606 cases the matrix already drives.
6. **Replay** a captured UPDATE byte for byte, which is what the
   keep-what-you-cannot-read work exists to make possible.
7. **Fault a session**: stop, start, flap on a count and an interval, or
   send a NOTIFICATION with any code and subcode, including ones RFC 4271
   does not define.
8. **Report** what it has sent, its rate and its sessions.

Three things the building of it added to that list, each because leaving
it out was a wrong answer rather than a missing one:

* **`session.stop` keeps a session down.** `Neighbor#stop` does not:
  the active side dials again every `retry` seconds for as long as the
  speaker runs, so an injector that only stopped would watch the session
  come back two seconds later having reported that it stopped it. So a
  Peer has an administrative flag, checked in both directions in, and
  `session.start` clears it. For a **passive** peer `session.start` is a
  permission and not a dial, because nothing here can make the other
  side connect; the answer says which peers that applies to.
* **What was announced goes again when a session comes back.** A node
  file's `announce` block gets that for free, since the Speaker replays
  it on every establishment, and an action did not: without it a
  `session.flap` loses for good everything a scenario had announced and
  the scenario reads as a convergence failure. `Speaker#on_established`
  is the seam. A **generated** feed is not replayed, which is the fire
  and forget rule: there is no list of its prefixes and rebuilding one
  would be the Adj-RIB-Out the generator exists to avoid.
* **A program that sends and then stops has to drain first.**
  `send_message` queues and `BGP::IO::Output#exit` closes the queue
  rather than draining it, so `bgp4r routegen` lost the last UPDATE of
  every range it sent until `Injector#drain` was there: 15 prefixes of
  20 arrived and the report said 20. `Neighbor#pending` is new and is
  what a caller waits on.

**It starts silent.** No announcement happens until asked, because a
baseline the configuration created is a baseline no assertion can rest
on. A scenario asserts the peer holds nothing, then announces, then
asserts again.

**It validates nothing, and that is the whole product.** Any attribute,
any length, any order, any repetition, a Path Identifier on a session
that negotiated none. The library's first Convention is what makes this
program possible and the injector must not grow a check.
`test_nothing_validates` in `test/unit/sim/injector_test.rb` pins five
specific things no RFC allows, and every one of them goes out.

**What it does refuse is a request it cannot carry out, never one it
disapproves of.** An unknown body key, a fault name the catalog does not
have, a prefix that was never announced, an address that is not a
configured peer, hex that is not an even number of digits, no session to
send on. Each is a 4xx with a reason, which is the difference between a
scenario that fails and a scenario that passes having done nothing. An
unknown key is refused rather than ignored for the reason
`Speaker#export_options` already refuses one in a node file: a typo that
silently changes nothing is worse than both an error and a wrong value.

**`path_id` on a `generate` block goes in front of every prefix of the
range**, for an announce and a withdrawal alike (RFC 7911 section 3).
It used to be refused, because `Speaker#each_update` handed
`RouteGenerator` no Path Identifier and the key would have been dropped
in silence; phase 0 of `docs/route-generation.md` carried it through. A
value that is not an integer or does not fit in 4 octets is refused
before the feed starts.

## routegen

The generator exists: `BGP::RouteGenerator.new(start, count, per_update,
path_attribute, nexthop:, mp_reach:, path_id:)` with
`each_update(session_info) { |u| }`. It streams, so a million prefixes
never sit in memory. `examples/routegen` drives it from a YAML file today
and keeps working.

It becomes reachable three ways, one implementation behind all three.

**As an action**, which is what a scenario uses:

```json
POST /api/announce
{ "generate": { "start": "11.0.0.0/28", "count": 200000, "per_update": 127 },
  "med": 100, "communities": ["100:1"], "as_path": [90, 80] }
```

**As a subcommand**, for pointing at a real router with no container:

```sh
# in the VM
bgp4r routegen examples/sim.yml
bgp4r routegen --peer 10.0.0.2 --peer-as 65002 --count 200000 --per-update 127
```

**The file is a node file and this said `examples/routegen.yml`**, which
is a different format: that one has `neighbor:` and `routes:` sections
with loosely matched key names and its own loader in
`examples/routegen`, which keeps working for whoever has the old file.
Reading both would mean two loaders for one subcommand, where the whole
argument for folding routegen in is that there is one vocabulary.
`examples/sim.yml` is the node file version of it.

**Its `announce` blocks are moved out of the config and sent as
actions**, which is what makes this the same implementation rather than
a second one: left in the config the Speaker would send each block by
itself on establishment, so each would go twice and the report would
count one of them.

**As a configuration block**, for a lab that wants a feed at start-up,
which is the one case where the start-silent rule is waived and has to be
written down in the node file.

Two requirements the generator imposes on the injector, and both are
easy to get wrong:

**No Adj-RIB-Out for generated routes.** Recording a million prefixes to
know what was sent defeats the streaming and is the whole reason
`RouteGenerator` builds and sends one UPDATE at a time. So a generated
feed is fire and forget, and `withdraw` of a generated range regenerates
the same prefixes rather than reading a list back.

**The packing is arithmetic, not measurement.** RFC 4271 section 4 caps a
message at 4096 octets, which is `BGP::Message::MAX_SIZE`, and the prefix
cost is `1 + (len + 7) / 8`, four more with a Path Identifier.
Re-encoding per candidate prefix would be the difference between a second
and an hour. Every finished message is still measured once, so a slip
raises rather than reaching the wire.

What it reports, so a console can show a feed rather than a spinner:
`prefixes_sent`, `updates_sent`, `started_at`, `finished_at` and
`prefixes_per_second`. `bgp/daemon/speaker.rb`'s Recorder already
computes those for the receive side, and `bgp/sim/sent.rb` is the send
side of it: the timestamp format is `Recorder.iso`, which is now a class
method so there is one of it rather than two copies of a format string.

**`finished_at` is nil while a feed runs and that is what makes a feed a
feed rather than a spinner**: a reader polling `/api/sent` sees
`prefixes_sent` climbing with no `finished_at` and no rate, so it cannot
take a total off something that is still going. A `generate` action
answers at once with the feed's record and streams on a thread of its
own, which is also what keeps a 200000 prefix range out of an HTTP
request; `bgp4r routegen` runs the same action inline, which is the one
difference between the two.

## The console, `bgp4r routegen --interact`

An irb prompt on a live session, for playing with the library by hand
while developing and testing. The session comes up, then irb opens with
a `BGP::Sim::Console` as `self`, so a verb needs no receiver.
**`docs/console.md` is the full guide**: what the flags become, every
default they leave to the Speaker, and what the router at the far end
needs to match them.

```sh
# in the VM
bgp4r routegen --peer 10.0.0.2 --peer-as 65002 --interact
```

```ruby
verbs                                       # what to type
announce '10.1.0.0/24', med: 10, as_path: [90, 80]
withdraw '10.1.0.0/24'
specimen :large_communities, '10.2.0.0/24'  # specimens lists the names
fault :origin_value, '10.3.0.0/24'          # faults lists the names
watch                                       # print what arrives
received 20                                 # the last 20 messages in
last.path_attribute                         # the last one, as an object
n.send_message Update.new(Path_attribute.new(Origin.new(0)), Nlri.new('10.4.0.0/24'))
ship(['ff' * 16].pack('H*') + "\x00\x13\x04")   # a KEEPALIVE by hand
notification 6, 2                           # a Cease first, when wanted
exit                                        # closes the session, no NOTIFICATION
```

**Every verb that sends goes through `Injector#act`**, inline, which is
the path `POST /api/...` takes. So what a person types is what a
scenario sends, with the same eBGP rules and the same refusals. `ship`
and `n` are the way past that: any message or String goes out as it is.

**It starts silent**, as the injector does, unless `--start` or
`--count` asks for a range. A node file with no `announce` block is
accepted with `--interact` and refused without it.

**The log goes to a file** in the temporary directory unless `-l` names
one, because a session logs from its own threads and every line would
land in the middle of what the person is typing. The path is printed.

**No verb is named after an irb command**, which wins over a method of
the same name. That is why the list is `verbs` and not `help`, and
`test/unit/sim/console_test.rb` asks irb for its command names.

**Ruby 4.0 made irb a bundled gem**, so under Bundler it loads only
because the `Gemfile` names it. A program run without the Gemfile's
gems and without irb is told so before any session starts.

`bgp4r sim --interact` and `bgp4rd --interact` are built, the second as
a Console of its own whose verbs are the daemon's control methods rather
than the injector's actions; docs/console.md section 10 has both. A
remote prompt over a socket is not planned: it would be arbitrary code
execution reachable from a lab network.

## Configuration

```yaml
router_id: 10.255.10.1
as: 65010
api: 127.0.0.1:8080
log_level: info

neighbors:
  - address: 10.0.10.2
    as: 65000
    connect: true
    hold_time: 30
    capabilities: [as4_byte, {add_path: [3, 1, 1]}]

# No announce block. An injector starts silent, on purpose.
```

`api:` is where it binds, and the loopback is the default for the reason
below. It is written `HOST:PORT`, or `[IPV6]:PORT`, or a bare `PORT`; an
IPv6 address needs the brackets because the last colon of `::1:8080` is
part of the address as readily as it is the separator. `--api` on the
command line wins over the key.

`examples/sim.yml` is this file with an `announce` block in it, which is
the waiver above, and the command line is
`bgp4r-sim FILE [--api HOST:PORT] [--log FILE] [--interact] [-d] [-v] [-h]`,
with `-f FILE` accepted too. `--interact` opens an irb prompt on the
injector while the API serves; docs/console.md section 10 has it.

**The keys are the Speaker's, which is the node file `lab/README.md`
documents, plus `api`, and the four that would build a Loc-RIB are
refused by name.** `rib`, `originate`, `export` and `fib` are
`bgp4rd`'s: an injector quietly deciding routes would make it a worse
daemon and void every assertion a scenario makes about what it sent. A
key no injector reads is refused as well, naming the ones it does.

## The HTTP API

`Drivers::Sim`'s shape, so routescope's driver is a copy with the paths
changed: HTTP on `127.0.0.1:8080`, GET for reads, POST for actions, and a
header on every POST.

**It binds the loopback by default.** An API on `0.0.0.0` is reachable
from every other node on the lab segment, which turns an injector into
something any container can drive and makes a scenario's record of what
happened incomplete. A lab reaches it with `docker exec`, which needs no
address.

**A POST carries `X-BGP4R: routescope`.** ospfv2 added the equivalent so
a cross-site form in a browser cannot flap a lab's links, and the same
reasoning holds for an action that tears a session down.

**The header name is matched case insensitively and that is not
tidiness.** Measured on 2026-11-02 by reading what `Net::HTTP` puts on a
socket: it capitalises a header name per word, so the `X-BGP4R` a driver
writes arrives as **`X-Bgp4r`**. A case sensitive match refuses every
POST routescope makes, with a 403 and nothing anywhere saying why; 13 of
the 23 cases in `test/functional/sim_test.rb` fail when the downcasing
is taken out, which is how that is kept true.

**There is no web framework and no `webrick`.** The library has one
runtime gem and means to keep it, and `webrick` left the standard
library: `Gem::Specification.find_by_name('webrick')` raises
`Gem::MissingSpecError` on the Ruby this was written on, which is the
check Conventions requires before requiring any standard library. So
`bgp/sim/http.rb` is HTTP/1.1 over `TCPServer`, which for ten paths on a
loopback is a few hundred lines. What it does not do is written in that
file: one connection at a time, no keep-alive, no chunked request body,
no compression, no TLS, no authentication beyond the header.

Reads:

| Path | Answers |
|---|---|
| `GET /api/status` | the same shape `bgp4rd` answers, so one driver reads both |
| `GET /api/peers` | one row per configured neighbor |
| `GET /api/sent` | what it has announced, the feeds, and the rate |
| `GET /api/topology` | what it is configured to be able to send |
| `GET /api/events?since=N` | its events, in `bgp/events.rb`'s own shape |
| `GET /` | the paths, so `curl` needs no document |

**`/api/events` answers `Event#to_h` and this document said "Sim's own
shape"**, which is a correction worth the sentence. ospfv2's simulator
answers `{seq, time, kind, text}` with a clock time, so `Drivers::Sim`'s
event script has to invent a level, an interface and an empty data hash,
and carries a lambda that rebuilds a date from a time of day and
subtracts a day when the result lands in the future. `bgp/events.rb`
already carries `seq`, `time`, `level`, `kind`, `peer`, `message` and
`data` with a full ISO 8601 time, so answering that shape loses nothing,
invents nothing, and leaves a driver with one rename to do, `peer` to
its own interface column. Read against routescope at `7eabde1`.

**`summary.rib` is 0 and `announced` is beside it.** routescope's state
contract is `summary: { established:, peers:, rib: }` and an injector
holds no Loc-RIB: zero routes in a table it does not have is true, where
leaving the key out would show a console a blank and putting the
announced count there would call a list of what it sent a RIB.

**`/api/sent`'s rows are what it announced by name**, in routescope's
`bgp_routes` shape with `best` nil rather than false, since an injector
runs no decision process and false would claim a comparison it never
made. A row says everything the announcement was given: the three kinds of
community, `as_path_literal` and `path_id` beside the rest, and nil or an
empty list for what was not given. **`exact` says whether the row is the
whole announcement**, so that sending it again changes nothing. It is false
when peers hold different announcements of the prefix, since one is kept
per prefix, and when an AS path or a community is not a plain value. They
are paged in the same envelope `show.routes` uses. A
generated range is **not** rows: it is one `feeds` record with its range
and its counts, because listing a million prefixes to say what was sent
is what the streaming generator exists to avoid.

Actions, as `action => [path, body keys]`, which is the table
`Drivers::Sim::ACTIONS` already is:

| Action | Path | Body |
|---|---|---|
| `announce` | `/api/announce` | `prefixes` or `generate`, `next_hop`, `as_path`, `as_path_literal`, `med`, `local_pref`, `communities`, `extended_communities`, `large_communities`, `path_id`, `peer`; or one of `spec` (with `churn`), `mp_reach`, `specimen` |
| `withdraw` | `/api/withdraw` | the same selectors, or `spec` or `mp_unreach` |
| `attribute` | `/api/attribute` | a prefix set and the attributes to change |
| `fault` | `/api/fault` | `case` from `BGP::Fault::CATALOG` with `prefixes` and `next_hop`, from `BGP::Fault::REFRESH` with `afi` and `safi`, from `BGP::Fault::SRV6` with one prefix and `next_hop`, or `mac` and `next_hop` for its EVPN cases, or from `BGP::Fault::GR` or `BGP::Fault::LLGR` alone |
| `replay` | `/api/replay` | `hex`, the octets to send unchanged |
| `notification` | `/api/notification` | `code`, `subcode`, `data` |
| `session.stop` | `/api/session/stop` | `peer` |
| `session.start` | `/api/session/start` | `peer` |
| `session.flap` | `/api/session/flap` | `peer`, `count`, `interval` |
| `refresh` | `/api/refresh` | `peer`, `afi`, `safi`, `subtype` |
| `behaviour` | `/api/behaviour` | `peer`, `name` from `BGP::Fault::BEHAVIOURS`, `afi`, `safi`; for a `gr_` or `llgr_` one `away` and `drop`; for `llgr_no_llgr_route` `prefixes`; and for an `srv6_` one `spec`, a VPN spec with `srv6`, with `by` for `srv6_sid_moves`, `locator` for `srv6_sid_unroutable` and `label` for `srv6_tlv_dropped` |

The first ten are routescope's `Drivers::Sim::ACTIONS`. `behaviour` is
newer, from `docs/design/bgp-operations.md`, and routescope does not
send it yet. `/api/topology` lists the names of each kind: `faults`,
`refresh_faults`, `gr_faults`, `llgr_faults`, `srv6_faults` and `behaviours`.
**Its `catalogs` key holds the same lists whole**, for a reader that
shows them to a person: each entry's `name`, `description`, `rfc` and
what the RFC expects (`action` and `subcode` for a fault, `expected`
for the others), without the block that builds it. It also holds
`specimens` whole (name, description, and `afi` and `safi` or the
attribute `type`) and `mp_reach_families`, which is
`BGP::Mp_reach::FAMILIES`. The name lists stay as they are, since
routescope's driver reads them. routescope's scenario reference reads
`catalogs` (routescope `docs/design/scenario-reference.md`).
An `srv6_` case (`BGP::Fault::SRV6`, docs/design/srv6-services.md) is a
VPN route carrying a faulty Prefix-SID: it takes one prefix and a
`next_hop`, the session's own address unless given, and no `afi` or
`safi`.

**An `srv6_` behaviour announces a VPN spec with `srv6` again,
changed** (RFC 9252; docs/design/srv6-services.md pull request 6), and
the receiver's answer is what is tested. `srv6_sid_moves` steps the
function by `by` (1), so the SID moves and the receiver should
re-encapsulate (section 5); `srv6_sid_unroutable` puts the SID in
`locator`, by default `2001:db8:dead::/48`, documentation space no lab
routes, so the route should be ineligible until it resolves (section 5);
`srv6_tlv_dropped` sends the same routes with no SRv6 L3 Service TLV and
`label` (3), so the receiver moves them to MPLS or finds them unusable.
The spec announced first is the caller's, with `announce`. Each runs
inline and answers the feed's record, as `announce` does.

**A `gr_` behaviour makes the sim the speaker that restarts** (RFC 4724
section 4.2, RFC 8538). The sim's peer must list a GR capability of its
own, its families after the two fields:

```yaml
neighbors:
  - address: 10.0.0.1
    as: 65000
    connect: true
    capabilities:
      - as4_byte
      - graceful_restart: [4, 120, [1, 1, 128]]   # N, 120 s, IPv4 unicast with F
```

The sim drops its session with no NOTIFICATION (or sends the one the
case names first), stays down `away` seconds (1 unless given), and comes
back with the Restart State bit set and each family's F bit as the case
says. It sends its routes again and End-of-RIB, unless the case says
otherwise. `drop` lists prefixes the sim announced (the `announce`
action) that it does not send again, which End-of-RIB or a timer should
then purge. A node file's own `announce` blocks always go again. The
action answers at once and the behaviour runs on a thread; its `log`
event `behaviour NAME done on PEER` says when it ended. A sim that dials
comes back at once; a passive one waits for its peer to dial.

The changed capability is for the one session: `Peer#next_session`
holds `capabilities`, `end_of_rib` and `quiet` (send nothing once
Established) until a session reaches Established. `Peer#redial` makes
a second connection while the session is up, for `gr_new_connection`;
it runs once the peer has closed the old session, or is closed after
`open_timeout` if the peer keeps the old one.

**An `llgr_` behaviour is a restart a long-lived helper sees** (RFC
9494). The sim's peer lists an LLGR capability beside its GR one, one
tuple or a list of them, each `[afi, safi, flags, llst]`:

```yaml
    capabilities:
      - as4_byte
      - graceful_restart: [0, 2, [1, 1, 128]]   # a Restart Time of 2 s
      - llgr: [1, 1, 128, 60]                   # IPv4 unicast, F, an LLST of 60 s
```

`llgr_long_restart` drops the session and comes back after `away`
seconds, which the caller sets past the receiver's Restart Time and
before the end of the LLST. `llgr_never_back` drops it and stays away.
`llgr_no_llgr_route` first announces `prefixes` again with NO_LLGR
beside the communities they had, then restarts as `llgr_long_restart`
does; the prefixes must be ones the sim announced. Coming back, the sim
sets R in its GR capability and F in each GR and LLGR family, since
section 4.2 has a helper drop what it kept for a family whose F is
clear.

**A `BGP::Fault::LLGR` case brings the session up again with an odd
OPEN**, for that one session: `llgr_without_gr` lists the LLGR
capability with no GR one (section 4.5), and `llgr_reserved_flags` sets
the seven reserved bits in each LLGR family's flags (section 3.1). The
sim first sends a NOTIFICATION that has the receiver flush and not help:
a Hard Reset when it lists N, a Cease 6/2 when not. Its routes go again
on the new session. The `log` event `fault NAME done on PEER` says when
the session is back. What the receiver does with the capability shows
at the next drop, `session.stop`.

**The body keys are the node file's own keys.** `prefixes`, `med`,
`as_path`, `communities`, `next_hop`, `local_pref`, `path_id` are what
`lab/README.md` already documents for an announce block. So the
injector's runtime vocabulary is bgp4r's configuration vocabulary, there
is one thing to learn, and `lab/README.md` is already its reference.

**`as_path_literal: true` sends `as_path` exactly as written.** Over eBGP
the speaker puts its own AS in front of `as_path` by default, which is
right for a node file and leaves no way to send an AS_PATH whose leftmost
AS is not the sender's, a receive check RFC 4271 section 6.3 asks a
router to make. The key is a JSON boolean and anything else is refused,
because a string `"true"` would prepend in silence. `attribute` takes it
too, so a scenario can flip one announced prefix to a literal path. It
changes nothing over iBGP, where nothing is prepended.

**Three selectors are not an announce block, and each refuses the
announce keys that do not go with it**, since a `med` beside a `spec`
would change nothing in silence. Phase 3 of `docs/route-generation.md`
added them:

* **`spec`** is a `BGP::Gen` spec, that document's section 4, handed to
  the library unchanged under its own key. The injector adds the
  session: our AS in front of the path over eBGP unless
  `as_path_literal`, our address as next hop when the spec gives none,
  and LOCAL_PREF to an internal peer only, 100 by default. Those are
  `Speaker#path_attribute`'s rules for an announce block, applied in
  `bgp/gen/sender.rb`. A spec is a feed, like `generate`: one record
  in `/api/sent`, counted and not listed, and not resent after a flap.
  **`churn` beside it sends that spec's churn instead**, section 8 of
  the same document: one UPDATE per event, paced at its `rate`, to
  routes the spec already announced. The answer carries the churn's
  `summary`. **A String `spec` is a name** looked up in the node file's
  `specs` block, so a lab defines its traffic beside the node and a
  scenario sends `spec: feed`. `withdraw` and `POST /api/plan` take the
  name too. Naming a spec sends nothing, so the node still starts
  silent. Each spec is read by `BGP::Gen` at start-up, so one it cannot
  read stops the node, and an unknown name is refused with the names
  there are. `GET /api/topology` lists them under `specs`.
* **`mp_reach` and `mp_unreach`** take the Hash `Mp_reach.new` and
  `Mp_unreach.new` read, so one message in any family the library
  builds. JSON keys are Strings and the constructors read Symbols, at
  every depth, which the injector converts. **The forms are in
  `BGP::Mp_reach::FAMILIES`** (`bgp/path_attributes/mp_reach.rb`): one
  entry per AFI and SAFI, with its RFC section and an example in this
  JSON form, each one built and round-tripped by
  `test/unit/path_attributes/mp_reach_families_test.rb`.
  `GET /api/topology` sends the table under
  `catalogs.mp_reach_families`. `mp_unreach` takes the same example
  without its `nexthop`.
* **`specimen`** names a `BGP::Specimen` entry and sends it in the
  envelope `Fault.update` uses, so the valid catalog and the faulty one
  reach a wire the same way. `prefixes` is its NLRI; a family specimen
  carries its own and takes none.

**`POST /api/plan` is a dry run**: the same `spec`, `peer` and
`as_path_literal`, and `offset` and `limit` for a page. With a `churn`
the rows are what the peer holds after it, and each plan carries the
churn's summary under `churn`. It sends
nothing and answers `{"plans": [{"peer", "rows", "total", "offset",
"limit", "next_offset"}]}`, one entry per target, where the rows are
`BGP::Gen#expected` with that session's rules. **Per peer, because the
answer differs per peer**: the prepend and LOCAL_PREF are the
session's. It takes the action header, so a driver writes every POST
one way. This is what lets routescope assert a router's RIB against a
spec without loading bgp4r.

**`fault` and `replay` are the point.** An injector that ships without
them is a worse FRR, and the argument for building any of this is gone.

Three things about those two, found in the building:

* **`fault` injects onto the session it has, where
  `lab/fault_matrix.rb` gives every case a session of its own**,
  because for the matrix a case the router answers with a reset leaves
  nothing to reuse and waiting for the next session is its whole per
  case cost. An injector is long lived: a case that resets takes that
  session down, the active side reconnects on its own `retry` timer, and
  what was announced goes again when it comes back. Nothing waits for
  any of that, which is why a scenario asserting the session survived
  reads the session state afterwards, as section 9.4's scenario C does.
* **One catalog name is one set of octets for both programs.**
  `BGP::Fault.update` is new in `bgp/fault.rb` and the matrix calls it,
  so "which attributes does a plain UPDATE need" has one answer; two
  copies of it is how two programs come to disagree about a case with no
  way to tell which was right. The move was checked rather than assumed:
  all 18 cases build byte for byte what the matrix built before it.
* **`replay` needed no new path.** `Neighbor#send_message` queues a
  String and `BGP::IO::Output` writes it, measured rather than assumed.
  The one thing refused is a string that is not an even number of hex
  digits, because that is not octets at all; the Marker, the Length and
  the Type are not looked at, which is the point.

A refused action answers 4xx with `{"error": "..."}`, and the exit status
of the `docker exec` carries it, because `exit(code < 300 ? 0 : 1)` is
how a driver tells a refusal from a success when all it gets is an exit
status. **Two codes, told apart by class and not by wording**: 400 for a
request the caller can fix and **409 for a session that is not there**,
which is the commonest thing to meet because the session is still coming
up. Both are 4xx, so a driver treats them alike, and a person reading the
body can tell "you asked for something odd" from "it is not up yet".

**`session.flap` answers before it has finished.** Three flaps at five
seconds is thirty seconds and a POST that blocked for it would sit
inside a driver's HTTP timeout for no gain, so it runs behind and a
scenario waits on a condition with `within:`.

# Capture

**Built.** `bgp/capture/` holds it and `bgp4r capture` runs it.

`bgp4r capture -i IFACE` prints newline-delimited JSON, the same envelope
as ospfv2's so a console's decoder pane needs no second shape:

```
{"capture":{"interface":"eth1","file":null,"link":"ethernet","filter":"tcp port 179","unit":"message"}}
{"packet":{"seq":1,"time":"...","flow":"10.0.0.1:179 > 10.0.0.2:51234","length":29,"hex":"...","summary":"OPEN AS 65001 holdtime 30s id 10.0.0.1","fields":[...],"errors":[]}}
{"error":"..."}
```

An `error` line is the last line and the exit status is 1. Flags:
`-i IFACE` (default `eth0`), `-r FILE` for a pcap file with `-` for
standard input, `-f EXPR` for the filter and `-c N` to stop after N
messages. A file is read with no filter, since the filter is tcpdump's.

**Two keys differ from ospfv2's, and both follow from BGP being a byte
stream.** OSPF is one packet per datagram, so there a frame's octets and
a packet's octets are the same thing. BGP is not, so:

* **`unit` is `message`.** A `packet` line is one BGP message, `hex` is
  that message's own octets, `length` is their count, and every offset in
  `fields` is from the message's first octet. A consumer that read `hex`
  as a frame would be wrong about every offset, so the header says which
  it is rather than leaving it to be found out.
* **`flow` is the direction**, as `src:port > dst:port`. The frame
  headers are not octets of the message, so they are not byte offset
  fields; a reader that wants the transport gets it here.

**The framing is the work and `bgp/capture/stream.rb` is where it is.**
RFC 4271 section 4.1: 16 octets of Marker, a 2 octet Length that is "the
total length of the message, including the header", and a 1 octet Type. A
message can arrive in two segments and two can share one, so there is one
buffer per direction, appended to in arrival order, and messages are cut
off the front of it. A Length at or above 19 is honoured even when it is
wrong, because that is what the octets say and a receiving speaker reads
them the same way; a Length **below** 19 is the one case framing cannot
continue from, so the stream resynchronises to the next all ones Marker
and the octets skipped on the way are emitted rather than dropped.

**It is not a TCP stack and must not become one.** Each direction is read
in arrival order. A retransmission is trimmed by sequence number, because
that one artifact is common and cheap to spot. Reordered segments are
not: that needs held segments, timers and a reassembly queue, which is a
TCP implementation. A forward gap in the sequence number is a capture that
dropped a frame, and the octets that did arrive are appended rather than
the rest of the session lost.

**Nothing verifies a checksum, and the reason is worth recording** because
the obvious thing is to verify TCP's. A message is reassembled from
segments, so there is no single checksum over its octets; and a capture
taken on a host with checksum offload carries a wrong or zero TCP
checksum on every frame it sent, so verifying it would fill an ordinary
lab capture with false errors. RFC 4271 gives a message no checksum of
its own. The `check` key of ospfv2's field shape is carried and unused.

**An UPDATE is read with its session's AS number size.** RFC 6793
section 3: AS_PATH and AGGREGATOR carry 4-octet AS numbers when both
OPENs of the session carried the 4-octet AS capability, and nothing in
the UPDATE says which. `bgp/capture/sessions.rb` notes each connection's
OPENs, both directions of one flow, and the UPDATE is read to match. A
capture that started after the OPENs, which is how a console opens one
on a lab that is already up, reads it with 4 octets, then 2, and keeps
the reading with fewer findings, so a real fault is still reported. An
UPDATE's `packet` line says which with two keys: `as_octets`, 2 or 4,
and `as_octets_from`, `open` or `guess`.

**Three kinds of entry land in the one `errors` list**, and the wording is
what tells them apart, since the envelope has one channel: a finding from
`validation.rb` says the sender got something wrong, and a decoder that
raised or an `Attr::Gap` says bgp4r could not read it. Conventions keep
those apart inside the library and a capture that called bgp4r's own
coverage a protocol error would give a confident wrong verdict about a
correct router.

**routescope runs the capture in its own container** with
`--network container:NAME`, and the image is
`ROUTESCOPE_CAPTURE_IMAGE`, default `ospfv2:latest`, which dissects IP
protocol 89 only. A BGP capture has to run the bgp4r image. That is a
routescope change and it is in `docs/routescope-labs.md`.

The `capture` stage of the Dockerfile is the image for it: its entrypoint
is the `bgp4r` command, so `IMAGE capture -i IFACE` works as routescope
writes it, and it adds `tcpdump`. **That stage has not been built**, since
no Docker daemon was reachable where it was written, and it is the only
part of this work nothing has run.

# bgp4r lab new

**Built.** `BGP::Capture::CLI#lab` is it, and
`docs/routescope-labs.md` section 6 is the design: it copies a topology
folder and git-inits it, because a lab somebody edits in place is a lab
whose history is the repository's, and the git init is what makes a
saved configuration diffable.

```
bgp4r lab new DIR [NAME] [--no-git]
```

`DIR` must not exist, or must be empty. `NAME` is a folder under
`lab/topologies/`, defaulting to `two-speakers`, which is the only one
that needs nothing but bgp4r. `--no-git` copies and stops there.

**The routescope labs, in `routescope/labs/`, are made with
routescope's `routescope-labs install bgp4r/<lab>` now.** `lab new`
still copies them for one release, so scripts keep working, and prints
one line on standard error naming that command. The Compose topologies
in `lab/topologies/` are this repository's test suite and get no such
line.

**The topologies are discovered and not listed, and that is the one
deliberate difference from `ospfv2 lab new`.** That command keeps a
`CLAB_LABS` table beside its templates, so a template added to the
repository is invisible until somebody edits the table too. Here a
folder under `lab/topologies/` is offered the day it lands, and the
usage and the refusal for an unknown name both print what was found
rather than a list written down anywhere. That is also why the design's
`--routescope` flag is not here: a flag per topology is one more flag,
one more arm of a `fetch` and one more table row each time, where a
positional name against the discovered folders is none of them.

**How to start it comes from the folder's own files too.** A
`*.clab.yml` makes it a containerlab topology, which is containerlab's
own convention and what every routescope lab is; a `compose.yml` makes
it a Compose one. So a topology added later says which it is by what is
in it rather than by a second table, and that was not a hypothetical
for long: `bgp4r-lab` landed the same day and took the containerlab arm
with no change to `cli.rb`. A `README.md` in the folder is named when
there is one, which `add-path` and `bgp4r-lab` have and the other three
do not.

**What a `.gitignore` in the folder leaves out is read in three shapes**:
a trailing slash is a directory and takes everything under it, a
pattern holding a slash is matched against the relative path, and
anything else matches a basename at any depth. `bgp4r-lab`'s own file
is why: it carries `recordings/` and `clab-*/`, so a basename-only
match, which is what ospfv2's `copy_lab` does, would have copied
containerlab's working directory into every lab made from a template
somebody had deployed in place. `!` negation is not read; that one is
in CLAUDE.md under "Known issues to work on".

**A copied Compose topology cannot be built where it landed, and that is
a real limit rather than a caveat.** Every Compose topology here has
`build.context: ../../..`, the repository root, so the copy resolves
that context three directories above wherever it went. The image is
named, though, and `docker compose up` builds only when the named image
is missing, so the message says to build it once in a checkout and then
run the copy without `--build`. The image to name is read out of the
compose file, because `fault-matrix` builds `bgp4r-conformance` where
the other Compose topologies build `bgp4r-speaker`. `bgp4r-lab` is
containerlab and has none of this.

**Everything that can go wrong is a message, and only two of them are a
non-zero status.** A destination that is not empty, an unknown name, a
missing `lab/topologies/`, a folder that cannot be made and an unknown
flag each print why and exit 1. A git that is not installed, or a commit
that fails, prints a line and exits **0**: the copy is what was asked
for and it happened, and a lab with no history is still a lab.

**The topologies ship.** The gemspec's `s.files` is `git ls-files` and
its `require_paths` is `["."]`, so `lab/topologies/` sits beside `bgp/`
in an installed gem. Measured on 2026-11-02 by building the gem,
installing it into a throwaway `GEM_HOME` and running `bgp4r lab new`
from it. No packaging change was needed. Where the folder is absent
anyway, the command names the path it looked in.

# What is not here

**No policy language.** Import and export take a Ruby block, which is
the recorded decision, so a daemon's configuration cannot express a route
map. A lab that needs one uses FRR for that node.

**No IGP.** The daemon does not resolve a BGP next hop recursively, so
the next hop reaches the kernel as it arrived and the kernel decides
whether it can be reached. Said in `bgp/rib/ip_route.rb` too, because a
reader will come looking.

**No ECMP and no multipath.** The Loc-RIB holds one best route per
prefix. Reading the whole candidate set into a FIB is its own piece of
work.

**No new address family in a RIB.** `BGP::Rib::Route` keys on the prefix
and the Path Identifier, and a flow spec rule or an EVPN route is not a
prefix. The daemon's RIB holds IPv4 and IPv6 unicast. That is the
recorded decision and the lab labels say `bgp`, not the family.

Three families have a table of their own beside the RIB, outside it.
**EVPN**, since `docs/design/evpn.md`'s pull request 1: types 2 and 3
of AFI 25 / SAFI 70 (`bgp/rib/evpn_table.rb`), keyed on the RD and
RFC 7432's key fields (sections 7.2 and 7.3), with the unicast decision
process per key. It is filled only on a session whose two OPENs carried
the family, routes of other types are counted and not kept, and
`show.evpn` reads it. The other two:
BGP-LS (`bgp/daemon/link_state_table.rb`) and, since
`docs/design/l3vpn-pe.md`'s pull request 1, VPN-IPv4, AFI 1 / SAFI 128
(`bgp/rib/vpn_table.rb`). The VPN table keys a route on its Route
Distinguisher and prefix and runs the unicast decision process per key.
It is filled only on a session whose two OPENs carried that family (RFC
4364 section 4.3.4), and `show.vpn` reads it. Since pull request 2, VRFs
import from it (`bgp/rib/l3vpn.rb`), into kernel tables of their own.
Since pull request 3, VRFs send their own routes
(`bgp/daemon/vpn_exporter.rb`). Since pull request 5 the table holds
VPN-IPv6 too, AFI 2 / SAFI 128 (RFC 4659), read on a session only when
that family was negotiated.

**VPN routes over SRv6, received** (docs/design/srv6-services.md, pull
request 3; RFC 9252). A route carrying an SRv6 L3 Service TLV goes over
SRv6 whatever its next hop: the SID is read from the first L3 Service
TLV's first SID Information sub-TLV, put back together from the label
field when transposed (section 4), and the VRF route is `ip route
replace vrf V P encap seg6 mode encap segs SID via GW dev D proto bgp`,
GW and D the kernel's route to the SID (`ip -j -6 route get fibmatch
SID`). A SID section 7 makes unusable is `srv6_sid_invalid`, filed by
the VPN table; one with no route, or only a default route, is
`srv6_sid_unreachable` (section 5), filed by the VRF. A malformed
Service TLV withdraws the route it came with (RFC 7606 section 2), as
any treat-as-withdraw finding on a VPN UPDATE now does. bgp4rd sends no
SRv6 route yet: that is pull request 4.

**A PE whose SID decapsulates IPv4 needs `rp_filter` 0**, set by the lab
as it sets `net.vrf.strict_mode`: with `net.ipv4.conf.all.rp_filter` 2,
the default on GitHub's runners, End.DT4 and End.DT46 drop the inner
IPv4 packet and the SID counts it under `errors`. Measured on the runner
(kernel 7.0.0-1020-azure) and reproduced on ospflab by setting it.
