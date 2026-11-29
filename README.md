# bgp4r

bgp4r is BGP written in Ruby. It started as a library to build and
parse BGP messages, where every message, path attribute, NLRI and
capability is a Ruby class. It is now a set of tools on that library:
a BGP daemon, an injector, a capture decoder and tools for protocol
testing.

## What bgp4r has

| Program | What it does |
| --- | --- |
| `bgp4rd` | runs BGP, with a RIB, the decision process and a FIB |
| `bgp4r-cli` | talks to `bgp4rd`, with IOS-style commands and a JSON API |
| `bgp4r-sim` | holds sessions and sends routes when its HTTP API asks |
| `bgp4r-rtr` | serves RPKI VRPs to routers over RTR |
| `bgp4r-bmp` | listens as a BMP station and writes what routers send as JSON lines |
| `bgp4r` | does the rest: `capture`, `routegen`, `console`, `lab new`, `version` |

**The library** encodes every message to the wire and decodes it back.
It reads and writes IPv4 and IPv6 unicast, labeled unicast, L3VPN,
RT-Constrain, EVPN (all eleven route types), Flow Spec, MCAST-VPN,
BGP-LS with SR, and the Unreachability SAFI draft.

**`bgp4rd`** can be a route reflector, an L3VPN PE, an EVPN PE over
VXLAN or MPLS, and a BGP-LS Producer. It does End-of-RIB, route
refresh, the graceful restart and LLGR helpers, TCP MD5, TCP-AO, GTSM,
RPKI origin validation, BMP, and BFD through bfd4r. Every refusal has a
reason, and `show` says why each losing path lost.

**Protocol testing.** A script can be a peer that sends exactly what
you tell it, malformed messages included, and checks how the router
under test answers. `BGP::Fault::CATALOG` names the RFC 7606 cases and
`lab/fault_matrix.rb` sends them all to a router.

**Labs** run all of this in containers, alone or against FRR, BIRD and
GoBGP. `bgp4r lab new DIR NAME` copies one into a folder of your own,
and `bgp4r lab new` lists them.

## The APIs

Every server answers JSON, and each one lists its own API when asked.

| Program | API | Ask it |
| --- | --- | --- |
| `bgp4rd` | JSON over a Unix socket | `bgp4r-cli --pretty api.info` |
| `bgp4r-sim` | HTTP on 127.0.0.1:8080 | `curl 127.0.0.1:8080/api` |
| `bgp4r-rtr` | HTTP on 127.0.0.1:8080 | `curl 127.0.0.1:8080/api` |
| `bgp4r-bmp` | HTTP on 127.0.0.1:8080 | `curl 127.0.0.1:8080/api` |

`api.info` lists `bgp4rd`'s methods and event kinds. `/api` lists a
server's read paths, its action paths, and in `post_header` the header
a POST needs, which a page from another site cannot send. `bgp4r-cli`
calls any method by name, such as `bgp4r-cli --pretty show.peers`;
`bgp4r-cli show bgp summary` is the same data as text. The three HTTP
servers share a default port, so give each its own with `--api` to run
them side by side.

In a container, ask with `docker exec`. The servers listen on the
container's loopback, and the image runs from `/app` with no `curl`,
so use `exe/bgp4r-cli` and Ruby's own HTTP client:

```sh
docker exec NODE exe/bgp4r-cli --pretty api.info
docker exec NODE ruby -rnet/http -e 'puts Net::HTTP.get(URI("http://127.0.0.1:8080/api"))'
```

In a containerlab lab, `NODE` is `clab-LAB-NODE`, such as
`clab-bgp4r-lab-rtr`.

The servers list names only. What each method takes and answers is in
`docs/daemon.md` ("The control API" and "The HTTP API"),
`docs/rpki.md` and `docs/bmp.md`.

## Install

bgp4r needs Ruby 3.2 or later. CI tests 3.3, 3.4 and 4.0.

Install from git. The `bgp4r` gem on rubygems.org dates from 2014 and
has none of the commands above. bgp4r needs
[bfd4r](https://github.com/jeanmichel-gh/bfd4r), which is not on
rubygems.org either, so install it first.

```sh
git clone https://github.com/jeanmichel-gh/bfd4r.git
git clone https://github.com/jeanmichel-gh/bgp4r.git
(cd bfd4r && gem build bfd4r.gemspec && gem install ./bfd4r-*.gem)
(cd bgp4r && gem build bgp4r.gemspec && gem install ./bgp4r-*.gem)
```

## A session in five minutes

`bgp4r-sim` sends 1000 routes to `bgp4rd`. Both use loopback
addresses and port 1179, so this needs no root and no containers.

`r1.yml`, the daemon:

```yaml
router_id: 10.0.0.1
as: 65000
local_address: 127.0.0.1
port: 1179
neighbors:
  - address: 127.0.0.2
    as: 65010
```

`sim.yml`, the injector:

```yaml
router_id: 10.0.0.2
as: 65010
local_address: 127.0.0.2
neighbors:
  - address: 127.0.0.1
    as: 65000
    port: 1179
    connect: true
announce:
  - generate: { start: 11.0.0.0/24, count: 1000 }
    as_path: [64512]
```

```sh
bgp4rd -f r1.yml -l r1.log &
bgp4r-sim sim.yml -l sim.log &
bgp4r-cli show bgp summary
```

```
BGP router identifier 10.0.0.1, local AS number 65000
1 peer(s), 1 established, 1000 prefix(es) in the Loc-RIB

Neighbor             AS       State             Up/Down   PfxRcd   PfxSnt Description
127.0.0.2            65010    established            6s     1000        0
```

Announce one more route through the injector's HTTP API. It listens on
127.0.0.1 port 8080; `--api HOST:PORT` moves it.

```sh
curl -X POST -H 'X-BGP4R: routescope' \
     -d '{"prefixes":["192.0.2.0/24"],"med":50}' \
     127.0.0.1:8080/api/announce
bgp4r-cli show bgp 192.0.2.0/24
```

```
   Network          Next Hop            Metric LocPrf Weight Path
*> 192.0.2.0/24     127.0.0.2               50             0 65010 i
```

`kill %1 %2` stops both.

## The library

```ruby
require 'bgp4r'
include BGP

update = Update.new(
  Path_attribute.new(
    Origin.new(:igp),
    As_path.new(65010, 64512),
    Next_hop.new('192.0.2.1'),
    Multi_exit_disc.new(50)
  ),
  Nlri.new('198.51.100.0/24', '203.0.113.0/24')
)

puts update
wire = update.encode
puts Update.new(wire).encode == wire ? "decoded back: same bytes" : "decoded back: different"
```

```
Update Message (2), length: 58
Path Attributes:
  Origin (1), length: 1, Flags [T]: igp
   0x0000:  00
  As Path (2), length: 6, Flags [T]: 65010 64512
   0x0000:  0202 fdf2 fc00
  Next Hop (3), length: 4, Flags [T]: 192.0.2.1
   0x0000:  c000 0201
  Multi Exit Disc (4), length: 4, Flags [O]: (0x0032) 50
   0x0000:  0000 0032
Network Layer Reachability Information:
198.51.100.0/24
203.0.113.0/24

0x0000:  ffff ffff ffff ffff ffff ffff ffff ffff
0x0001:  003a 0200 0000 1b40 0101 0040 0206 0202
0x0002:  fdf2 fc00 4003 04c0 0002 0180 0404 0000
0x0003:  0032 18c6 3364 18cb 0071
decoded back: same bytes
```

## Tests

Run them from the clone, with plain `ruby`.

```sh
ruby test/run_unit.rb
```

There are three tiers. The unit tier, measured on 2026-11-29, has 206
files and 4678 tests, and runs in about a minute. The functional tier,
38 files, opens sessions on loopback. The lab tier runs against FRR and
GoBGP, in containers or as root.

Every test file is tagged with the BGP feature it tests, so the tests
are also examples of every class:

```sh
ruby test/run_feature.rb                 # every feature
ruby test/run_feature.rb evpn --list     # its files, and what each needs
ruby test/run_feature.rb evpn --unit     # its unit tests
```

`docs/running-tests.md` has the features and the lab groups.

## Documentation

- [The wiki](https://github.com/jeanmichel-gh/bgp4r/wiki) is the user
  guide: getting started, the library, the daemon, the injector,
  protocol testing, capture, labs and the tests. Every example in it
  was run before it went in.
- [`docs/`](docs/) has one document per feature, with the RFC detail:
  `daemon.md`, `bgp4r-cli.md`, `protocol-testing.md`,
  `route-generation.md`, `evpn.md`, `flow-spec.md`, `bgp-ls.md`,
  `rpki.md`, `bmp.md`, `bfd.md` and more. `docs/design/` holds the
  designs.
- [`CLAUDE.md`](CLAUDE.md) is the guide for contributors, people and
  agents: the layout, the conventions and where the work is going.

## License

bgp4r is free software. You may use it under the GPL, version 3 or
later ([`COPYING`](COPYING)), or under the conditions in
[`LICENSE.txt`](LICENSE.txt).
