#!/usr/bin/env bash
# The gate of srv6-l3vpn-ruby: an L3VPN and the global table over SRv6
# (RFC 9252), isis4r and bgp4rd as both PEs (bgp4r
# docs/design/srv6-services.md, "The labs"). It prints what the nodes
# answer and one `CHECK ok` or `CHECK FAIL` line per fact, as rpki-lab's
# gate does, and exits 1 at the end if any failed.
#
#   1. pe1 and pe2 Established over their IPv6 loopbacks, and pe1 to inj.
#   2. Each PE's SIDs installed: pe1 End.DT46 per VRF, pe2 End.DT4 and
#      End.DT6 per VRF (per_af), and each an End.DT4 and End.DT6 for the
#      global table, from isisd's locator.
#   3. Each PE's VRF routes go over SRv6 to the other's SIDs, and the
#      kernel holds them as `encap seg6`.
#   4. ce1a reaches ce2a and ce1b reaches ce2b, IPv4 and IPv6, on the
#      same addresses in two VRFs.
#   5. The global table: pe1's 10.254.0.1 and 2001:db8:fe::1 reach pe2's,
#      over pe2's End.DT4 and End.DT6 (sections 5.3 and 5.4).
#   6. inj announces VPN routes with an SRv6 SID, then srv6_sid_moves:
#      pe1 follows the SID (section 5).
#   7. p's link to pe2 goes down: the SIDs no longer resolve, and pe1
#      takes the VRF routes out (srv6_sid_unreachable, section 5). It
#      comes back, and so do they and the pings.
#
# It changes the running lab and leaves it as it found it: inj's routes
# are withdrawn and p's link is up at the end.
#
#   LAB=srv6-l3vpn-ruby routescope/labs/srv6-l3vpn-ruby/gate.sh
set -uo pipefail
LAB="${LAB:-srv6-l3vpn-ruby}"
N() { echo "clab-$LAB-$1"; }

FAILED=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILED=1; fi
}
jq_rb() { ruby -rjson -e "d = (JSON.parse(STDIN.read) rescue exit(1)); exit((begin; $1; rescue StandardError; false; end) ? 0 : 1)"; }
cli() { docker exec "$(N "$1")" bgp4r-cli "${@:2}"; }
show() { echo "===== $1"; shift; "$@" 2>&1; echo; }
wait_for() {
  local n=$1; shift
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
  return 1
}
# inj's HTTP API on its loopback; a POST carries X-BGP4R, as routescope's
# driver sends it.
api() {
  docker exec "$(N inj)" ruby -rnet/http -e 'r = Net::HTTP.post(URI("http://127.0.0.1:8080/api/#{ARGV[0]}"), ARGV[1],
    "Content-Type" => "application/json", "X-BGP4R" => "routescope"); puts r.body; exit(r.code == "200" ? 0 : 1)' "$1" "$2"
}
ping4() { docker exec "$(N "$1")" ping -c 2 -W 1 -i 0.2 "${@:2}"; }
ping6() { docker exec "$(N "$1")" ping -6 -c 2 -W 1 -i 0.2 "${@:2}"; }

up() { cli "$1" show.peers | jq_rb "d.find { |r| r['address'] == '$2' }['state'] == 'established'"; }
# SIDs of one PE: behaviour and VRF (or global) of each installed one.
sids_are() { cli "$1" show.srv6_sids | jq_rb "d['rows'].all? { |r| r['state'] == 'installed' } && d['rows'].collect { |r| [r['behavior'], r['vrf']] }.sort == $2.sort"; }
# A VRF route over SRv6, installed, toward sid.
vrf_route() {
  cli "$1" show.vrf "{\"vrf\":\"$2\"}" | jq_rb "r = d['rows'].find { |x| x['prefix'] == '$3' }; r['transport'] == 'srv6' && r['sid'] == '$4' && r['installed']"
}
kernel_seg6() { docker exec "$(N "$1")" ip -j route show vrf "$2" "$3" | jq_rb "d.first['encap']['segs'] == ['$4']"; }

# 1. Sessions.
check "pe1: pe2 Established, over IPv6" wait_for 180 up pe1-bgp 2001:db8:ff::2
check "pe2: pe1 Established" wait_for 30 up pe2-bgp 2001:db8:ff::1
check "pe1: inj Established" wait_for 60 up pe1-bgp 2001:db8:19::2

# 2. SIDs, from isisd's locator.
check "pe1: End.DT46 for A and B, End.DT4 and End.DT6 global, installed" wait_for 60 sids_are pe1-bgp \
  "[['End.DT46', 'A'], ['End.DT46', 'B'], ['End.DT4', 'global'], ['End.DT6', 'global']]"
check "pe2: End.DT4 and End.DT6 for A and B (per_af) and global, installed" wait_for 60 sids_are pe2-bgp \
  "[['End.DT4', 'A'], ['End.DT6', 'A'], ['End.DT4', 'B'], ['End.DT6', 'B'], ['End.DT4', 'global'], ['End.DT6', 'global']]"
show "pe1 SIDs" cli pe1-bgp -c 'show bgp summary'
show "pe1 show.srv6_sids" cli pe1-bgp show.srv6_sids
show "pe2 show.srv6_sids" cli pe2-bgp show.srv6_sids

# 3. VRF routes to the other PE's SIDs: pe2's per family, pe1's per VRF.
check "pe1: A 192.168.2.0/24 to pe2's End.DT4 fc00:0:2:e000::" wait_for 60 vrf_route pe1-bgp A 192.168.2.0/24 fc00:0:2:e000::
check "pe1: A 2001:db8:2::/64 to pe2's End.DT6 fc00:0:2:e001::" wait_for 30 vrf_route pe1-bgp A 2001:db8:2::/64 fc00:0:2:e001::
check "pe1: B 192.168.2.0/24 to fc00:0:2:e002::" wait_for 30 vrf_route pe1-bgp B 192.168.2.0/24 fc00:0:2:e002::
check "pe2: A 192.168.1.0/24 to pe1's End.DT46 fc00:0:1:e000::" wait_for 60 vrf_route pe2-bgp A 192.168.1.0/24 fc00:0:1:e000::
check "pe2: A 2001:db8:1::/64 to the same End.DT46" wait_for 30 vrf_route pe2-bgp A 2001:db8:1::/64 fc00:0:1:e000::
check "pe2: B to pe1's fc00:0:1:e001::" wait_for 30 vrf_route pe2-bgp B 192.168.1.0/24 fc00:0:1:e001::
check "pe1 kernel: VRF A 192.168.2.0/24 encap seg6 to fc00:0:2:e000::" kernel_seg6 pe1 A 192.168.2.0/24 fc00:0:2:e000::
show "pe1 VRF A" docker exec "$(N pe1)" ip route show vrf A
show "pe1 VRF A, IPv6" docker exec "$(N pe1)" ip -6 route show vrf A proto bgp

# 4. The sites, same addresses, two VRFs.
check "ce1a reaches ce2a, IPv4" wait_for 20 ping4 ce1a 192.168.2.2
check "ce1a reaches ce2a, IPv6" wait_for 20 ping6 ce1a 2001:db8:2::2
check "ce2a reaches ce1a, IPv4" ping4 ce2a 192.168.1.2
check "ce1b reaches ce2b, IPv4" ping4 ce1b 192.168.2.2
check "ce1b reaches ce2b, IPv6" ping6 ce1b 2001:db8:2::2

# 5. The global table.
check "pe1 main table: 10.254.0.2 encap seg6 to pe2's End.DT4" wait_for 60 sh -c \
  "docker exec $(N pe1) ip -j route show 10.254.0.2 | ruby -rjson -e 'exit(JSON.parse(STDIN.read).first[\"encap\"][\"segs\"] == [\"fc00:0:2:e004::\"] ? 0 : 1)'"
check "pe1 reaches pe2's 10.254.0.2 from 10.254.0.1" wait_for 20 ping4 pe1 -I 10.254.0.1 10.254.0.2
check "pe1 reaches pe2's 2001:db8:fe::2 from 2001:db8:fe::1" wait_for 20 ping6 pe1 -I 2001:db8:fe::1 2001:db8:fe::2
show "pe1 main table, proto bgp" docker exec "$(N pe1)" ip route show proto bgp

# 6. inj's routes, and its SID moving.
inj_sid() { cli pe1-bgp show.vrf '{"vrf":"A"}' | jq_rb "r = d['rows'].find { |x| x['prefix'] == '10.9.0.0/24' }; r['sid'] == '$1' && r['installed']"; }
check "inj announces 4 routes under RD 65000:9" api announce '{"spec":"vrf_a"}'
check "pe1: inj's 10.9.0.0/24 in VRF A to fc00:0:2:f000::" wait_for 30 inj_sid fc00:0:2:f000::
check "inj: srv6_sid_moves" api behaviour '{"name":"srv6_sid_moves","spec":"vrf_a"}'
check "pe1: the route follows, to fc00:0:2:f001::" wait_for 30 inj_sid fc00:0:2:f001::
api withdraw '{"spec":"vrf_a"}' >/dev/null
check "pe1: inj's routes withdrawn" wait_for 30 sh -c \
  "docker exec $(N pe1-bgp) bgp4r-cli show.vrf '{\"vrf\":\"A\"}' | ruby -rjson -e 'exit(JSON.parse(STDIN.read)[\"rows\"].none? { |x| x[\"prefix\"].start_with?(\"10.9.\") } ? 0 : 1)'"

# 7. The SID unreachable, then back (section 5).
no_route() { cli pe1-bgp show.vrf '{"vrf":"A"}' | jq_rb "r = d['rows'].find { |x| x['prefix'] == '192.168.2.0/24' }; !r['installed'] && r['error'].to_s.include?('no route to SID')"; }
docker exec "$(N p)" ip link set eth2 down
check "p to pe2 down: pe1's VRF A route out, 'no route to SID'" wait_for 60 no_route
check "pe1 kernel: no route in VRF A to 192.168.2.0/24" sh -c "! docker exec $(N pe1) ip route show vrf A proto bgp | grep -q 192.168.2.0"
docker exec "$(N p)" ip link set eth2 up
check "p to pe2 up: pe1's VRF A route back" wait_for 120 vrf_route pe1-bgp A 192.168.2.0/24 fc00:0:2:e000::
check "ce1a reaches ce2a again" wait_for 40 ping4 ce1a 192.168.2.2

[ "$FAILED" = 0 ] && echo "GATE ok" || echo "GATE FAIL"
exit "$FAILED"
