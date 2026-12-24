#!/usr/bin/env bash
# The gate of rpki-bmp-lab: r1, a bgp4rd, and r2, FRR, on route origin
# validation (RFC 6811) from the VRPs of c1, a bgp4r-rtr (RFC 8210), and
# on BMP (RFC 7854), each reporting its peer s1 to m1, a bgp4r-bmp. It
# prints what the routers and the station answer and one `CHECK ok` or
# `CHECK FAIL` line per fact, as gr-lab's gate does, and exits 1 at the
# end if any failed.
#
#   1. s1's sessions to r1 and r2 are Established.
#
# Origin validation:
#
#   2. Each router has c1's three VRPs.
#   3. s1 announces three prefixes. Each router gives each the state
#      c1's table says: 10.1.0.0/24 valid, 10.2.0.0/24 invalid,
#      10.3.0.0/24 notfound. r1 and r2 agree.
#   4. c1's table changes through its API, and both routers follow:
#      10.1.0.0/24 loses its VRP and is notfound, 10.2.0.0/24 gains one
#      for AS 65004 and is valid, 10.3.0.0/24 gains one for AS 65099 and
#      is invalid (RFC 6811 section 4: a VRP change validates again).
#   5. c1's table goes back to its file's, and so do the states. s1
#      withdraws the three.
#
# BMP:
#
#   6. m1 has a session from each router, with s1 up as its peer.
#   7. s1 announces three prefixes. m1's two pre-policy views of s1 hold
#      the same routes, with the same attributes but the next hop, which
#      is s1's address on each link. Both send the AS_PATH as received;
#      FRR 10.5.1 put its own AS first (bgp4r docs/bmp.md section 6),
#      FRR 10.7.1 does not. Neither router's messages have a finding.
#   9. s1 withdraws one, and both views drop it.
#  10. s1 stops both sessions: a Peer Down from each router, with the
#      same reason, and both views empty. s1 starts them again: a Peer
#      Up from each, and the dump fills both views again. r1 ends it
#      with an End-of-RIB (RFC 7854 section 3.3).
#
# Each router also sends its post-policy view (RFC 7854, L set) and its
# Loc-RIB (RFC 9069, peer type 3):
#
#   8. Each Loc-RIB peer is up, with the router's AS and router ID, and
#      the Loc-RIB holds what the router's own table holds, its own
#      route among them. r1's post-policy view is its pre-policy one,
#      since nothing in r1 changes a route from s1. r2's follows its
#      route-map: no 10.4.3.0/24, MED 77, community 65002:7.
#   9. The withdrawal leaves r1's three views. r2's post-policy view and
#      Loc-RIB never held 10.4.3.0/24.
#  10. When s1 goes, r1's Loc-RIB withdraws s1's routes and keeps its
#      own, and both post-policy views are empty. When s1 comes back,
#      both fill again. At the end, each Loc-RIB holds its own route
#      only.
#
# What FRR 10.7.1 does against the RFCs is printed, not checked:
# FRR's Loc-RIB keeps s1's routes when s1 goes (bgp4r
# docs/design/bgp-operations.md, "8d and 8e"); FRR sends no pre-policy
# withdrawal for 10.4.3.0/24, which its route-map denies; and its
# messages' findings at m1.
#
# It changes the running lab and leaves it as it found it: c1's table
# is its file's again and s1's routes are withdrawn at the end.
#
#   routescope/labs/rpki-bmp-lab/gate.sh
set -uo pipefail
LAB="${LAB:-rpki-bmp-lab}"
R1="clab-$LAB-r1"
R2="clab-$LAB-r2"
S1="clab-$LAB-s1"
C1="clab-$LAB-c1"
M1="clab-$LAB-m1"

FAILED=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILED=1; fi
}
jq_rb() { ruby -rjson -e "d = (JSON.parse(STDIN.read) rescue exit(1)); exit((begin; $1; rescue StandardError; false; end) ? 0 : 1)"; }
vt() { docker exec "$R2" vtysh -c "$1"; }
show() { echo "===== $1"; shift; "$@" 2>&1; echo; }
# The HTTP API of s1 or c1, on the node's loopback. A POST carries
# X-BGP4R, as routescope's driver sends it.
api() {
  docker exec "$1" ruby -rnet/http -e 'r = Net::HTTP.post(URI("http://127.0.0.1:8080/api/#{ARGV[0]}"), ARGV[1],
    "Content-Type" => "application/json", "X-BGP4R" => "routescope"); puts r.body; exit(r.code == "200" ? 0 : 1)' "$2" "$3"
}

wait_for() {
  local n=$1; shift
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
  return 1
}

# m1's HTTP API, which takes GETs only.
m1() { docker exec "$M1" ruby -rnet/http -e 'puts Net::HTTP.get(URI("http://127.0.0.1:8080/api/#{ARGV[0]}"))' "$1"; }

# s1's address on the link to each router: the peer each one reports.
PEER_R1=10.0.14.2
PEER_R2=10.0.24.2

r1_up() { docker exec "$R1" bgp4r-cli show.peers | jq_rb "d.find { |r| r['address'] == '$PEER_R1' }['state'] == 'established'"; }
r2_up() { vt "show bgp neighbor $PEER_R2 json" | jq_rb "d['$PEER_R2']['bgpState'] == 'Established'"; }

# 1. Sessions.
check "r1: s1 Established" wait_for 120 r1_up
check "r2: s1 Established" wait_for 120 r2_up

# ---- Origin validation

PREFIXES="10.1.0.0/24 10.2.0.0/24 10.3.0.0/24"
# The file's table, as c1/rtr.yml has it, to put back at the end.
FILE_VRPS='{"vrps":[{"prefix":"10.1.0.0/24","asn":65004},{"prefix":"10.2.0.0/24","asn":65099},
  {"prefix":"10.9.0.0/16","max_length":24,"asn":65099}]}'

# Each router's state for the three prefixes, one word each in the
# order of PREFIXES: bgp4rd's `validation`, and FRR's
# `rpkiValidationState` with "not found" as bgp4rd's "notfound".
r1_states() {
  docker exec "$R1" bgp4r-cli show.routes | ruby -rjson -e '
    rows = JSON.parse(STDIN.read)["rows"]
    puts ARGV.collect { |p| (rows.find { |r| r["prefix"] == p } || {})["validation"] || "-" }.join(" ")' $PREFIXES
}
r2_states() {
  for p in $PREFIXES; do
    vt "show bgp ipv4 unicast $p json" | ruby -rjson -e '
      paths = (JSON.parse(STDIN.read)["paths"] rescue nil) || []
      s = (paths.find { |x| x["bestpath"] } || paths.first || {})["rpkiValidationState"]
      print({ "valid" => "valid", "invalid" => "invalid", "not found" => "notfound" }[s] || "-")'
    echo -n ' '
  done | sed 's/ $//'
}
states_are() { [ "$(r1_states)" = "$1" ] && [ "$(r2_states)" = "$1" ]; }

r1_vrps() { docker exec "$R1" bgp4r-cli show.status | jq_rb "r = d['rpki']; r['synced'] == 1 && r['vrps_v4'] == $1"; }
r2_vrps() { vt 'show rpki prefix-table json' | jq_rb "Array(d['prefixes']).size == $1"; }

# 2. The caches.
check "r1: c1 synced, 3 VRPs" wait_for 60 r1_vrps 3
check "r2: c1's 3 VRPs" wait_for 60 r2_vrps 3
show "r1 bgp4r-cli show.rpki" docker exec "$R1" bgp4r-cli show.rpki
show "r2 show rpki cache-connection" vt 'show rpki cache-connection'

# 3. The three states.
api "$S1" announce '{"prefixes":["10.1.0.0/24","10.2.0.0/24","10.3.0.0/24"]}' >/dev/null
check "r1 and r2: valid, invalid, notfound" wait_for 60 states_are "valid invalid notfound"
echo "r1: $(r1_states)"
echo "r2: $(r2_states)"

# 4. A VRP change, followed by both.
show "c1 change" api "$C1" vrps '{"announce":[{"prefix":"10.2.0.0/24","asn":65004},{"prefix":"10.3.0.0/24","asn":65099}],
  "withdraw":[{"prefix":"10.1.0.0/24","asn":65004}]}'
check "r1 and r2 after the change: notfound, valid, invalid" wait_for 60 states_are "notfound valid invalid"
check "r1: 4 VRPs after the change" r1_vrps 4
check "r2: 4 VRPs after the change" r2_vrps 4
echo "r1: $(r1_states)"
echo "r2: $(r2_states)"

# 5. The file's table again.
api "$C1" vrps "$FILE_VRPS" >/dev/null
check "r1 and r2 with the file's table again: valid, invalid, notfound" wait_for 60 states_are "valid invalid notfound"
check "r1: 3 VRPs again" wait_for 20 r1_vrps 3

api "$S1" withdraw '{"prefixes":["10.1.0.0/24","10.2.0.0/24","10.3.0.0/24"]}' >/dev/null
check "r1 and r2 have dropped the three" wait_for 30 states_are "- - -"

# ---- BMP

# m1's row for s1 as one router reports it.
peer() { m1 "peers?router=$1" | jq_rb "p = d['peers'].find { |x| x['address'] == '$2' }; $3"; }
both_up() { peer r1 "$PEER_R1" 'p["up"]' && peer r2 "$PEER_R2" 'p["up"]'; }
both_down() { peer r1 "$PEER_R1" '!p["up"]' && peer r2 "$PEER_R2" '!p["up"]'; }
# The prefixes of s1's pre-policy view from one router, sorted, one line.
prefixes() {
  m1 "routes?router=$1&peer=$2&view=pre_policy" | ruby -rjson -e '
    puts JSON.parse(STDIN.read)["routes"].collect { |r| r["nlri"]["prefix"] }.sort.join(" ")'
}
both_hold() { [ "$(prefixes r1 $PEER_R1)" = "$1" ] && [ "$(prefixes r2 $PEER_R2)" = "$1" ]; }
# Each route of one router's view, less what differs by design: the
# next hop, s1's address on that link, and the router.
same() {
  m1 "routes?router=$1&peer=$2&view=pre_policy" | ruby -rjson -e '
    rows = JSON.parse(STDIN.read)["routes"].collect do |r|
      a = r["path_attributes"].reject { |k, _| k == 'next_hop' }
      [r["afi"], r["safi"], r["nlri"], a, r["peer"].values_at("asn", "bgp_id")]
    end
    puts JSON.generate(rows.sort_by(&:to_s))'
}
same_routes() { [ "$(same r1 $PEER_R1)" = "$(same r2 $PEER_R2)" ]; }
# Every route of one view has this next hop, and an AS_PATH that ends
# with s1's.
next_hops() { m1 "routes?router=$1&peer=$2&view=pre_policy" | jq_rb "!d['routes'].empty? && d['routes'].all? { |r| r['next_hop'] == '$2' }"; }
as_path() {
  m1 "routes?router=$1&peer=$2&view=pre_policy" | jq_rb "!d['routes'].empty? && d['routes'].all? { |r| $3 }"
}
reason() { m1 "peers?router=$1" | ruby -rjson -e 'p = JSON.parse(STDIN.read)["peers"].find { |x| x["address"] == ARGV[0] }; puts p["down_reason"]' "$2"; }

routers_are() { m1 routers | jq_rb "d['routers'].collect { |r| r['sys_name'] }.sort.join(' ') == '$1'"; }
same_reason() { [ "$(reason r1 $PEER_R1)" = "$(reason r2 $PEER_R2)" ]; }
r1_no_findings() { m1 routers | jq_rb 'd["routers"].find { |r| r["sys_name"] == "r1" }["findings"].empty?'; }
findings() { m1 routers | ruby -rjson -e 'puts JSON.generate(JSON.parse(STDIN.read)["routers"].find { |r| r["sys_name"] == ARGV[0] }["findings"])' "$1"; }
both_next_hops() { next_hops r1 "$PEER_R1" && next_hops r2 "$PEER_R2"; }

# The prefixes of one router's view, sorted, one line. The Loc-RIB has
# one peer, so it takes no ?peer=.
view() {
  m1 "routes?router=$1&view=$2" | ruby -rjson -e '
    puts JSON.parse(STDIN.read)["routes"].collect { |r| r["nlri"]["prefix"] }.sort.join(" ")'
}
holds() { [ "$(view "$1" "$2")" = "$3" ]; }
# The prefixes of each router's own table, as its CLI shows them.
r1_table() { docker exec "$R1" bgp4r-cli show.routes | ruby -rjson -e 'puts JSON.parse(STDIN.read)["rows"].select { |r| r["best"] }.collect { |r| r["prefix"] }.sort.join(" ")'; }
r2_table() { vt "show bgp ipv4 unicast json" | ruby -rjson -e 'puts JSON.parse(STDIN.read)["routes"].keys.sort.join(" ")'; }
loc_is_table() { [ "$(view "$1" loc_rib)" = "$("$1"_table)" ]; }
# The Loc-RIB peer of one router: RFC 9069 section 5.1's zero address,
# with the router's AS and router ID.
loc_peer() { m1 "peers?router=$1" | jq_rb "p = d['peers'].find { |x| x['peer_type'] == 3 }; p['up'] && p['address'] == '0.0.0.0' && p['asn'] == $2 && p['bgp_id'] == '$3'"; }
# One router's routes from s1 in one view, as JSON, less the view.
rows() {
  m1 "routes?router=$1&peer=$2&view=$3" | ruby -rjson -e '
    puts JSON.generate(JSON.parse(STDIN.read)["routes"].collect { |r| r.reject { |k, _| k == "view" } }.sort_by(&:to_s))'
}
r1_post_is_pre() { [ "$(rows r1 $PEER_R1 post_policy)" = "$(rows r1 $PEER_R1 pre_policy)" ]; }
# Every route of r2's post-policy view, and its Loc-RIB's from s1, as
# FROM-S1 sets them.
r2_policy() {
  m1 "routes?router=r2&view=$1" | jq_rb "rs = d['routes'].reject { |r| r['nlri']['prefix'] == '10.5.2.0/24' }; !rs.empty? && rs.all? { |r| r['path_attributes']['med'] == 77 && r['path_attributes']['communities'].include?('65002:7') }"
}

ALL="10.4.1.0/24 10.4.2.0/24 10.4.3.0/24"

# 6. Both routers at the station.
check "m1: a session from r1 and one from r2" wait_for 60 routers_are "r1 r2"
check "m1: s1 up as the peer of each" wait_for 60 both_up
show "m1 /api/routers" m1 routers

# 7. The same routes in both views.
api "$S1" announce '{"prefixes":["10.4.1.0/24","10.4.2.0/24","10.4.3.0/24"],"as_path":[65010],"med":10,"communities":["65004:1"]}' >/dev/null
check "m1: both views hold the three prefixes" wait_for 60 both_hold "$ALL"
check "m1: both views hold the same routes, but the next hop" same_routes
check "m1: each view's next hop is s1's address on that link" both_next_hops
check "m1: r1 sends the AS_PATH as received, 65004 65010" as_path r1 "$PEER_R1" 'r["path_attributes"]["as_path"]["sequence"] == [65004, 65010]'
check "m1: r2 sends it as received too" as_path r2 "$PEER_R2" 'r["path_attributes"]["as_path"]["sequence"] == [65004, 65010]'
check "m1: no finding in r1's messages" r1_no_findings
echo "r2's findings at m1: $(findings r2)"
show "m1 /api/routes, r2's view of s1" m1 "routes?router=r2&peer=$PEER_R2&view=pre_policy"

# 8. The post-policy views and the Loc-RIBs.
check "m1: r1's Loc-RIB peer is up, AS 65001, 10.255.0.1" loc_peer r1 65001 10.255.0.1
check "m1: r2's Loc-RIB peer is up, AS 65002, 10.255.0.2" loc_peer r2 65002 10.255.0.2
check "m1: r1's Loc-RIB holds its own route and s1's three" wait_for 30 holds r1 loc_rib "$ALL 10.5.1.0/24"
check "m1: r1's Loc-RIB is what r1's table holds" loc_is_table r1
check "m1: r2's Loc-RIB holds its own route and the two FROM-S1 lets in" wait_for 30 holds r2 loc_rib "10.4.1.0/24 10.4.2.0/24 10.5.2.0/24"
check "m1: r2's Loc-RIB is what r2's table holds" loc_is_table r2
check "m1: r1's Loc-RIB dump ends with an End-of-RIB for IPv4 and IPv6" peer r1 0.0.0.0 'p["end_of_rib"] == [{ "afi" => 1, "safi" => 1 }, { "afi" => 2, "safi" => 1 }]'
check "m1: r1's post-policy view of s1 is its pre-policy one" r1_post_is_pre
check "m1: r2's post-policy view of s1 lacks 10.4.3.0/24" holds r2 post_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r2's post-policy routes have MED 77 and 65002:7" r2_policy post_policy
check "m1: and so have its Loc-RIB's routes from s1" r2_policy loc_rib
show "m1 /api/routes, r2's Loc-RIB" m1 "routes?router=r2&view=loc_rib"

# 9. A withdrawal.
api "$S1" withdraw '{"prefixes":["10.4.3.0/24"]}' >/dev/null
check "m1: r1's pre-policy view drops 10.4.3.0/24" wait_for 30 holds r1 pre_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r1's post-policy view drops it" wait_for 10 holds r1 post_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r1's Loc-RIB drops it" wait_for 10 holds r1 loc_rib "10.4.1.0/24 10.4.2.0/24 10.5.1.0/24"
check "m1: r2's post-policy view and Loc-RIB are as they were" holds r2 post_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r2's Loc-RIB too" holds r2 loc_rib "10.4.1.0/24 10.4.2.0/24 10.5.2.0/24"
sleep 2
echo "r2's pre-policy view of s1 after the withdrawal of 10.4.3.0/24: $(view r2 pre_policy)"

# 10. s1 goes, and comes back.
api "$S1" session/stop "{\"peer\":\"10.0.14.1\"}" >/dev/null
api "$S1" session/stop "{\"peer\":\"10.0.24.1\"}" >/dev/null
check "m1: a Peer Down from each router" wait_for 60 both_down
echo "Peer Down reasons: r1 $(reason r1 $PEER_R1), r2 $(reason r2 $PEER_R2)"
check "m1: both give the same reason" same_reason
check "m1: both views empty" both_hold ""
check "m1: both post-policy views empty" holds r1 post_policy ""
check "m1: r2's too" holds r2 post_policy ""
check "m1: r1's Loc-RIB withdraws s1's routes and keeps its own" wait_for 30 holds r1 loc_rib "10.5.1.0/24"
check "m1: r1's Loc-RIB is what r1's table holds" loc_is_table r1
echo "r2's Loc-RIB with s1 gone: $(view r2 loc_rib); r2's table: $(r2_table)"
api "$S1" session/start "{\"peer\":\"10.0.14.1\"}" >/dev/null
api "$S1" session/start "{\"peer\":\"10.0.24.1\"}" >/dev/null
check "m1: a Peer Up from each router again" wait_for 120 both_up
check "m1: the dump fills both views again" wait_for 60 both_hold "10.4.1.0/24 10.4.2.0/24"
check "m1: and they hold the same routes" same_routes
check "m1: r1's dump ends with an End-of-RIB for IPv4 unicast" peer r1 "$PEER_R1" 'p["end_of_rib"] == [{ "afi" => 1, "safi" => 1 }]'
check "m1: r1's post-policy view fills again" wait_for 30 holds r1 post_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r2's post-policy view fills again" wait_for 30 holds r2 post_policy "10.4.1.0/24 10.4.2.0/24"
check "m1: r1's Loc-RIB fills again" wait_for 30 holds r1 loc_rib "10.4.1.0/24 10.4.2.0/24 10.5.1.0/24"
check "m1: r2's Loc-RIB holds them again" wait_for 30 holds r2 loc_rib "10.4.1.0/24 10.4.2.0/24 10.5.2.0/24"
show "m1 /api/peers" m1 peers

api "$S1" withdraw '{"prefixes":["10.4.1.0/24","10.4.2.0/24"]}' >/dev/null
check "m1: at the end, r1's Loc-RIB holds its own route only" wait_for 30 holds r1 loc_rib "10.5.1.0/24"
check "m1: and r2's" wait_for 30 holds r2 loc_rib "10.5.2.0/24"
echo "r2's findings at m1 at the end: $(findings r2)"

[ "$FAILED" -eq 0 ] && echo "gate: all checks passed" || echo "gate: a check failed"
exit "$FAILED"
