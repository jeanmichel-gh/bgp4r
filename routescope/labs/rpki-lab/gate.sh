#!/usr/bin/env bash
# The gate of rpki-lab: route origin validation (RFC 6811) on r1, a
# bgp4rd, and r2, FRR, from the VRPs of c1, a bgp4r-rtr (RFC 8210). It
# prints what the routers answer and one `CHECK ok` or `CHECK FAIL`
# line per fact, as gr-lab's gate does, and exits 1 at the end if any
# failed.
#
#   1. s1's sessions to r1 and r2 are Established, and each router has
#      c1's three VRPs.
#   2. s1 announces three prefixes. Each router gives each the state
#      c1's table says: 10.1.0.0/24 valid, 10.2.0.0/24 invalid,
#      10.3.0.0/24 notfound. r1 and r2 agree.
#   3. c1's table changes through its API, and both routers follow:
#      10.1.0.0/24 loses its VRP and is notfound, 10.2.0.0/24 gains one
#      for AS 65004 and is valid, 10.3.0.0/24 gains one for AS 65099 and
#      is invalid (RFC 6811 section 4: a VRP change validates again).
#   4. c1's table goes back to its file's, and so do the states.
#
# It changes the running lab and leaves it as it found it: c1's table
# is its file's again and s1's routes are withdrawn at the end.
#
#   LAB=rpki-lab routescope/labs/rpki-lab/gate.sh
set -uo pipefail
LAB="${LAB:-rpki-lab}"
R1="clab-$LAB-r1"
R2="clab-$LAB-r2"
S1="clab-$LAB-s1"
C1="clab-$LAB-c1"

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

r1_up() { docker exec "$R1" bgp4r-cli show.peers | jq_rb 'd.find { |r| r["address"] == "10.0.14.2" }["state"] == "established"'; }
r2_up() { vt 'show bgp neighbor 10.0.24.2 json' | jq_rb 'd["10.0.24.2"]["bgpState"] == "Established"'; }
r1_vrps() { docker exec "$R1" bgp4r-cli show.status | jq_rb "r = d['rpki']; r['synced'] == 1 && r['vrps_v4'] == $1"; }
r2_vrps() { vt 'show rpki prefix-table json' | jq_rb "Array(d['prefixes']).size == $1"; }

# 1. Sessions and caches.
check "r1: s1 Established" wait_for 120 r1_up
check "r2: s1 Established" wait_for 120 r2_up
check "r1: c1 synced, 3 VRPs" wait_for 60 r1_vrps 3
check "r2: c1's 3 VRPs" wait_for 60 r2_vrps 3
show "r1 bgp4r-cli show.rpki" docker exec "$R1" bgp4r-cli show.rpki
show "r2 show rpki cache-connection" vt 'show rpki cache-connection'

# 2. The three states.
api "$S1" announce '{"prefixes":["10.1.0.0/24","10.2.0.0/24","10.3.0.0/24"]}' >/dev/null
check "r1 and r2: valid, invalid, notfound" wait_for 60 states_are "valid invalid notfound"
echo "r1: $(r1_states)"
echo "r2: $(r2_states)"

# 3. A VRP change, followed by both.
show "c1 change" api "$C1" vrps '{"announce":[{"prefix":"10.2.0.0/24","asn":65004},{"prefix":"10.3.0.0/24","asn":65099}],
  "withdraw":[{"prefix":"10.1.0.0/24","asn":65004}]}'
check "r1 and r2 after the change: notfound, valid, invalid" wait_for 60 states_are "notfound valid invalid"
check "r1: 4 VRPs after the change" r1_vrps 4
check "r2: 4 VRPs after the change" r2_vrps 4
echo "r1: $(r1_states)"
echo "r2: $(r2_states)"

# 4. The file's table again.
api "$C1" vrps "$FILE_VRPS" >/dev/null
check "r1 and r2 with the file's table again: valid, invalid, notfound" wait_for 60 states_are "valid invalid notfound"
check "r1: 3 VRPs again" wait_for 20 r1_vrps 3

api "$S1" withdraw '{"prefixes":["10.1.0.0/24","10.2.0.0/24","10.3.0.0/24"]}' >/dev/null

[ "$FAILED" -eq 0 ] && echo "gate: all checks passed" || echo "gate: a check failed"
exit "$FAILED"
