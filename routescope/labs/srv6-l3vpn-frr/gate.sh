#!/usr/bin/env bash
# The gate of srv6-l3vpn-frr: an L3VPN over SRv6 (RFC 9252) between
# bgp4rd and FRR 10.7.1, the interop lab of bgp4r
# docs/design/srv6-services.md. It prints what the routers answer and
# one `CHECK ok` or `CHECK FAIL` line per fact, as rpki-lab's gate does,
# and exits 1 at the end if any failed.
#
#   1. pe1's bgp4rd and pe2's FRR Established over their IPv6 loopbacks.
#   2. bgp4rd reads FRR's routes: VRF A to pe2's End.DT46, VRF B to its
#      End.DT4 and End.DT6, each SID put back together from FRR's
#      transposed form, and installed as `encap seg6`.
#   3. FRR reads bgp4rd's: its own table holds the SID with the function
#      zeroed and the function in the label, and its kernel the SID put
#      back together, fc00:0:1:e000:: for A and fc00:0:1:e001:: for B.
#   4. The sites reach each other across both, both VRFs, IPv4 and IPv6.
#
#   LAB=srv6-l3vpn-frr routescope/labs/srv6-l3vpn-frr/gate.sh
set -uo pipefail
LAB="${LAB:-srv6-l3vpn-frr}"
N() { echo "clab-$LAB-$1"; }

FAILED=0
check() {
  if "${@:2}" >/dev/null 2>&1; then echo "CHECK ok   $1"; else echo "CHECK FAIL $1"; FAILED=1; fi
}
jq_rb() { ruby -rjson -e "d = (JSON.parse(STDIN.read) rescue exit(1)); exit((begin; $1; rescue StandardError; false; end) ? 0 : 1)"; }
cli() { docker exec "$(N pe1-bgp)" bgp4r-cli "$@"; }
vt() { docker exec "$(N pe2)" vtysh -c "$1"; }
show() { echo "===== $1"; shift; "$@" 2>&1; echo; }
wait_for() {
  local n=$1; shift
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 0.5; done
  return 1
}
ping4() { docker exec "$(N "$1")" ping -c 2 -W 1 -i 0.2 "$2"; }
ping6() { docker exec "$(N "$1")" ping -6 -c 2 -W 1 -i 0.2 "$2"; }

pe1_up() { cli show.peers | jq_rb "d.find { |r| r['address'] == '2001:db8:ff::2' }['state'] == 'established'"; }
pe2_up() { vt 'show bgp neighbor 2001:db8:ff::1 json' | jq_rb "d['2001:db8:ff::1']['bgpState'] == 'Established'"; }
vrf_route() {
  cli show.vrf "{\"vrf\":\"$1\"}" | jq_rb "r = d['rows'].find { |x| x['prefix'] == '$2' }; r['transport'] == 'srv6' && r['sid'] == '$3' && r['installed']"
}
# FRR's kernel route in a VRF toward a SID.
frr_kernel() { docker exec "$(N pe2)" ip -j route show vrf "$1" "$2" | jq_rb "d.first['encap']['segs'] == ['$3']"; }
frr_kernel6() { docker exec "$(N pe2)" ip -6 -j route show vrf "$1" "$2" | jq_rb "d.first['encap']['segs'] == ['$3']"; }
# What bgpd holds of bgp4rd's route: the SID as sent and the label.
frr_vpn() {
  vt "show bgp ipv4 vpn rd $1 192.168.1.0/24 json" | jq_rb "p = d['$1']['paths'].first; p['remoteSid'] == 'fc00:0:1::' && p['remoteLabel'] == $2"
}

# 1. The session.
check "pe1 (bgp4rd): pe2 Established, over IPv6" wait_for 240 pe1_up
check "pe2 (FRR): pe1 Established" wait_for 30 pe2_up

# 2. FRR's routes, as bgp4rd reads them.
check "pe1: A 192.168.2.0/24 to FRR's End.DT46 fc00:0:2:1::" wait_for 60 vrf_route A 192.168.2.0/24 fc00:0:2:1::
check "pe1: A 2001:db8:2::/64 to the same End.DT46" wait_for 30 vrf_route A 2001:db8:2::/64 fc00:0:2:1::
check "pe1: B 192.168.2.0/24 to FRR's End.DT4 fc00:0:2:2::" wait_for 30 vrf_route B 192.168.2.0/24 fc00:0:2:2::
check "pe1: B 2001:db8:2::/64 to FRR's End.DT6 fc00:0:2:3::" wait_for 30 vrf_route B 2001:db8:2::/64 fc00:0:2:3::
show "pe1 show.vpn" cli -c 'show bgp vpnv4 unicast all'
show "pe1 VRF A" docker exec "$(N pe1)" ip route show vrf A

# 3. bgp4rd's routes, as FRR reads them: transposed, function 0xe000 at
# the top of the label (0xe0000 for A, 0xe0010 for B), and put back
# together in its kernel.
check "pe2 (FRR): RD 65000:11, SID fc00:0:1:: and label 917504" wait_for 60 frr_vpn 65000:11 917504
check "pe2 (FRR): RD 65000:12, label 917520" frr_vpn 65000:12 917520
check "pe2 kernel: A 192.168.1.0/24 encap seg6 to fc00:0:1:e000::" wait_for 30 frr_kernel A 192.168.1.0/24 fc00:0:1:e000::
check "pe2 kernel: A 2001:db8:1::/64 to fc00:0:1:e000::" wait_for 30 frr_kernel6 A 2001:db8:1::/64 fc00:0:1:e000::
check "pe2 kernel: B 192.168.1.0/24 to fc00:0:1:e001::" wait_for 30 frr_kernel B 192.168.1.0/24 fc00:0:1:e001::
show "pe2 show bgp ipv4 vpn" vt 'show bgp ipv4 vpn'
show "pe2 SIDs" docker exec "$(N pe2)" ip -6 route show proto bgp

# 4. The sites.
check "ce1a reaches ce2a, IPv4" wait_for 20 ping4 ce1a 192.168.2.2
check "ce2a reaches ce1a, IPv4" wait_for 20 ping4 ce2a 192.168.1.2
check "ce1a reaches ce2a, IPv6" wait_for 20 ping6 ce1a 2001:db8:2::2
check "ce2a reaches ce1a, IPv6" wait_for 20 ping6 ce2a 2001:db8:1::2
check "ce1b reaches ce2b, IPv4" wait_for 20 ping4 ce1b 192.168.2.2
check "ce2b reaches ce1b, IPv4" wait_for 20 ping4 ce2b 192.168.1.2

[ "$FAILED" = 0 ] && echo "GATE ok" || echo "GATE FAIL"
exit "$FAILED"
