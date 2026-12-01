#!/usr/bin/env bash
# The gate of gr-lab: r1, a bgp4rd, as the graceful restart and
# long-lived graceful restart helper (RFC 4724, RFC 9494), against FRR
# and bgp4r-sim, with r3 reading r1. It prints what the routers answer
# and one `CHECK ok` or `CHECK FAIL` line per fact, as bfd-frr-lab's
# gate does, and exits 1 at the end if any failed.
#
#   1. Every session is Established: r1 to r2 with TCP MD5 and GTSM, r1
#      to r3 with TCP-AO, s1 to r1, and s1 to r2, multihop through r1.
#   2. FRR restarts: its bgpd is killed and watchfrr starts it again. r1
#      keeps r2's route stale (`restart`) while r2 is away, takes it
#      fresh again at End-of-RIB, and sends r3 nothing: r3's count of
#      updates from r1 does not move.
#   3. s1 restarts for longer than its Restart Time of 5 s, with
#      `llgr_long_restart`. r1 keeps its route stale, then past the
#      Restart Time as `long_lived` with LLGR_STALE, which r3 reads
#      (community 65535:6); s1 comes back and the community goes.
#   4. Route refresh both ways: FRR's `clear bgp soft in` is answered by
#      r1, and r1's `peer.refresh` reaches FRR.
#   5. FRR as the LLGR helper: s1 announces 10.5.0.0/24 to r2 only, then
#      stays away from r2 past its Restart Time. r2 keeps the route stale
#      with LLGR_STALE and its seconds left, and takes it fresh when s1
#      comes back.#
# It changes the running lab and leaves it as it found it: s1's routes
# are withdrawn at the end.
#
#   LAB=gr-lab routescope/labs/gr-lab/gate.sh
set -uo pipefail
LAB="${LAB:-gr-lab}"
R1="clab-$LAB-r1"
R2="clab-$LAB-r2"
R3="clab-$LAB-r3"
S1="clab-$LAB-s1"

FAILED=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILED=1; fi
}
jq_rb() { ruby -rjson -e "d = (JSON.parse(STDIN.read) rescue exit(1)); exit((begin; $1; rescue StandardError; false; end) ? 0 : 1)"; }
val_rb() { ruby -rjson -e "d = JSON.parse(STDIN.read); puts($1)"; }
peers() { docker exec "$1" bgp4r-cli show.peers; }
rib() { docker exec "$1" bgp4r-cli show.rib; }
vt() { docker exec "$R2" vtysh -c "$1"; }
show() { echo "===== $1"; shift; "$@" 2>&1; echo; }
# s1's HTTP API, on its loopback. A POST carries X-BGP4R, as
# routescope's driver sends it.
api() {
  docker exec "$S1" ruby -rnet/http -e 'r = Net::HTTP.post(URI("http://127.0.0.1:8080/api/#{ARGV[0]}"), ARGV[1],
    "Content-Type" => "application/json", "X-BGP4R" => "routescope"); puts r.body; exit(r.code == "200" ? 0 : 1)' "$1" "$2"
}

wait_for() {
  local n=$1; shift
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
  return 1
}

# r1's row for one peer; the path r1 holds for one prefix, and r3's.
r1_peer() { peers "$R1" | jq_rb "p = d.find { |r| r['address'] == '$1' }; $2"; }
path() { rib "$1" | jq_rb "r = d['rows'].find { |x| x['prefix'] == '$2' }; p = r && r['paths'].find { |x| x['best'] }; $3"; }
r3_updates() { peers "$R3" | val_rb 'd.first["updates"]'; }
r3_holds_both() { path "$R3" 10.255.0.2/32 'p' && path "$R3" 10.4.0.0/24 'p'; }
frr_neighbor() { vt 'show bgp neighbor 10.0.12.1 json'; }
frr_up() { frr_neighbor | jq_rb 'd["10.0.12.1"]["bgpState"] == "Established"'; }
frr_s1_up() { vt 'show bgp neighbor 10.0.14.2 json' | jq_rb 'd["10.0.14.2"]["bgpState"] == "Established"'; }
# FRR's path for 10.5.0.0/24, s1's on its own session: `stale`,
# `llgrSecondsRemaining` and the community `llgr-stale` in the LLGR
# period (measured on FRR 10.7.1).
frr_s1_path() { vt 'show bgp ipv4 unicast 10.5.0.0/24 json' | jq_rb "p = (d['paths'] || []).first; $1"; }
# Route refresh counts: the requests r1 answered from r2, and the ones
# FRR received from r1.
r1_answered() { peers "$R1" | val_rb '(d.find { |r| r["address"] == "10.0.12.2" }["refresh"] || {})["answered"].to_i'; }
frr_refreshes() { frr_neighbor | val_rb 'd["10.0.12.1"]["messageStats"]["routeRefreshRecv"].to_i'; }
more_than() { [ "$("$1")" -gt "$2" ]; }

all_up() {
  r1_peer 10.0.12.2 'p["state"] == "established"' && r1_peer 10.0.13.2 'p["state"] == "established"' &&
    r1_peer 10.0.14.2 'p["state"] == "established"' && frr_s1_up
}

# 1. Every session, with its protection.
wait_for 120 all_up
api announce '{"prefixes":["10.4.0.0/24"],"next_hop":"10.0.14.2"}' >/dev/null
wait_for 60 path "$R3" 10.4.0.0/24 'p'
wait_for 60 path "$R3" 10.255.0.2/32 'p'
show "r1 bgp4r-cli show.peers" peers "$R1"
check "r1: r2 Established, auth md5, GTSM min TTL 255" r1_peer 10.0.12.2 \
  'p["state"] == "established" && p["auth"] == "md5" && p["ttl_security"]["min_ttl"] == 255'
check "r1: r3 Established, auth tcp-ao" r1_peer 10.0.13.2 'p["state"] == "established" && p["auth"] == "tcp-ao"'
check "r1: s1 Established" r1_peer 10.0.14.2 'p["state"] == "established"'
check "FRR: session to r1 Established" frr_up
check "FRR: session to s1 Established, multihop through r1" frr_s1_up
check "r3: holds r2's 10.255.0.2/32 and s1's 10.4.0.0/24 through r1" r3_holds_both

# 2. FRR restarts.
before=$(r3_updates)
docker exec "$R2" pkill -9 bgpd
check "r1: r2 restarting, its route kept stale" wait_for 20 r1_peer 10.0.12.2 'p.dig("graceful_restart", "state") == "restarting"'
check "r1: 10.255.0.2/32 stale (restart)" path "$R1" 10.255.0.2/32 'p["stale"] == "restart"'
check "r3: still holds 10.255.0.2/32 while r2 is away" path "$R3" 10.255.0.2/32 'p'
check "r1: r2 back, 10.255.0.2/32 fresh at End-of-RIB" wait_for 120 path "$R1" 10.255.0.2/32 '!p.key?("stale")'
check "r1: r2 Established again" r1_peer 10.0.12.2 'p["state"] == "established"'
after=$(r3_updates)
echo "r3 updates from r1: $before before FRR's restart, $after after"
check "r3: no update from r1 through FRR's restart" test "$before" = "$after"

# 3. s1 away past its Restart Time.
show "s1 llgr_long_restart" api behaviour '{"peer":"10.0.14.1","name":"llgr_long_restart","away":12}'
check "r1: 10.4.0.0/24 stale (restart) inside s1's Restart Time" wait_for 8 path "$R1" 10.4.0.0/24 'p["stale"] == "restart"'
check "r1: 10.4.0.0/24 long_lived with LLGR_STALE past it" wait_for 20 path "$R1" 10.4.0.0/24 'p["stale"] == "long_lived" && p["llgr_stale"]'
check "r3: 10.4.0.0/24 carries LLGR_STALE, 65535:6" wait_for 10 path "$R3" 10.4.0.0/24 'p["communities"].include?("65535:6")'
check "r1: s1 back, 10.4.0.0/24 fresh" wait_for 60 path "$R1" 10.4.0.0/24 '!p.key?("stale") && !p["llgr_stale"]'
check "r3: 10.4.0.0/24 without LLGR_STALE again" wait_for 20 path "$R3" 10.4.0.0/24 '!p["communities"].include?("65535:6")'

# 4. Route refresh both ways.
a0=$(r1_answered); vt 'clear bgp 10.0.12.1 soft in' >/dev/null
check "r1: answers FRR's route refresh" wait_for 20 more_than r1_answered "$a0"
f0=$(frr_refreshes); docker exec "$R1" bgp4r-cli peer.refresh peer=10.0.12.2 >/dev/null
check "FRR: receives r1's route refresh" wait_for 20 more_than frr_refreshes "$f0"

# 5. FRR as the LLGR helper, of s1's session to it.
api announce '{"prefixes":["10.5.0.0/24"],"next_hop":"10.0.14.2","peer":"10.0.12.2"}' >/dev/null
check "FRR: holds s1's 10.5.0.0/24 on its own session" wait_for 60 frr_s1_path 'p && !p["stale"]'
check "r1: never receives 10.5.0.0/24" path "$R1" 10.5.0.0/24 '!p'
show "s1 llgr_long_restart toward r2" api behaviour '{"peer":"10.0.12.2","name":"llgr_long_restart","away":20}'
check "FRR: 10.5.0.0/24 stale with LLGR_STALE past s1's Restart Time" wait_for 40 frr_s1_path \
  'p["stale"] && p["llgrSecondsRemaining"].to_i > 0 && p["community"]["string"].include?("llgr-stale")'
show "r2 show bgp ipv4 unicast 10.5.0.0/24" vt 'show bgp ipv4 unicast 10.5.0.0/24'
check "FRR: s1 back, 10.5.0.0/24 fresh" wait_for 120 frr_s1_path '!p["stale"] && !p.key?("community")'

show "r1 bgp4r-cli show.peers, at the end" peers "$R1"
api withdraw '{"prefixes":["10.4.0.0/24","10.5.0.0/24"]}' >/dev/null

[ "$FAILED" -eq 0 ] && echo "gate: all checks passed" || echo "gate: a check failed"
exit "$FAILED"
