#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
#
# This file is part of BGP4R.
#
# BGP4R is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# BGP4R is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with BGP4R.  If not, see <http://www.gnu.org/licenses/>.
#++

# What routescope reads, **copied** from routescope, so the containerlab
# labs under routescope/labs/ can be held to it with no routescope here.
# Three topology tests read it: bgp4r_lab_topology_test.rb,
# rr_lab_topology_test.rb and fwd_lab_topology_test.rb. One copy, so they
# cannot drift apart.
#
# docs/routescope-labs.md section 12 is why this is a copy: every fact in
# this repository about that one is a read at a commit, and this suite
# cannot assert one. Not named *_test.rb, so run_lab.rb does not load it
# as a test.
module RoutescopeVocabulary

  # `Lab::KINDS`, read at routescope b8e2704 on 2026-11-03.
  # `Drivers.for` is `BY_KIND.fetch(node.kind, Linux)`, so an unknown
  # kind is a plain Linux node that answers nothing about BGP.
  KINDS = %w[ospfd frr ospfv2-sim bird srlinux
             bgp4r bgp4r-sim linux].freeze

  # The scenario language: `Scenario::BGP_ACTIONS`, `Scenario::BGP_KEYS`,
  # `Scenario::CONDITIONS` and `Scenario::COMMON`, read at routescope
  # 7eabde1 on its `claude/bgp4r-driver` branch on 2026-11-02, and then
  # from its `claude/bgp-panes` branch on 2026-11-03, which added
  # `extended_communities` and `large_communities` to the body keys,
  # `bgp_drained` and the `community` key of `bgp_prefix`. `spec`,
  # `churn`, `mp_reach`, `mp_unreach`, `specimen` and `as_path_literal`
  # are routescope #53, claude/injector-spec at 9966920, read on
  # 2026-11-05; until it merges a scenario with `spec` is refused there.
  # `link_state.unreachable` and its key `unreachable` are routescope
  # #126, read at its main 675d1ef on 2026-11-13: a scenario switches a
  # bgp4rd Producer to keep or withdraw (this repo's #325).
  BGP_ACTIONS = %w[announce attribute fault link_state.unreachable notification peer.clear peer.refresh
                   peer.start peer.stop refresh replay route.originate
                   route.withdraw session.flap session.start session.stop
                   withdraw].freeze
  BGP_KEYS = %w[afi as_path as_path_literal case churn code communities count data
                extended_communities generate hex interval large_communities
                local_pref med mp_reach mp_unreach next_hop node origin path_id peer
                prefix prefixes safi spec specimen subcode subtype unreachable].freeze
  CONDITIONS = { 'bgp_session' => %w[node peer state],
                 'bgp_routes' => %w[node count],
                 'bgp_prefix' => %w[node prefix present next_hop med as_path local_pref community],
                 'bgp_best' => %w[node prefix reason],
                 'bgp_drained' => %w[node],
                 # `ping` and `traceroute` check forwarding from inside a
                 # node, read at routescope claude/ping-traceroute on
                 # 2026-11-06. Until that merges, a scenario using either
                 # is refused there, which is fwd-lab's four.
                 'ping' => %w[node to from count reachable],
                 'traceroute' => %w[node to from hops through] }.freeze
  COMMON = %w[name continue].freeze

  # What a `pause:` step takes beside its text, `Scenario#step`'s `when
  # 'pause'` arm, read at routescope main 2026-11-06. A run with nobody
  # to press Resume skips it, so a pause costs a CI run nothing.
  # `shell` and `guided_only` are read from `Scenario`'s step key table
  # at routescope main 5dc982b on 2026-12-09. `shell` is up to four
  # `{ node, terminal, run }` hints, `terminal` being `shell` or `cli`.
  PAUSE_KEYS = %w[for shell guided_only].freeze
  PAUSE_SHELL_KEYS = %w[node terminal run].freeze
  PAUSE_TERMINALS = %w[shell cli].freeze

  # What an `interface:` step takes beside its NODE:IFACE value,
  # `Scenario#step`'s `when 'interface'` arm, read at routescope main
  # 9615aa0 on 2026-11-06. The state is up or down, and the runner sets
  # it on the containerlab link with `Links#set`.
  INTERFACE_KEYS = %w[state].freeze

  # What routescope reads from bgp4rd's API: each method its Bgp4rd
  # driver calls, and the keys it reads from the answer, as paths: "a.b"
  # a key under a key, "[]" every element of an array. A method with none
  # is one whose answer goes to the page whole, or whose success is all
  # that is read. routescope's docs/design/api-contract.md, part 3.
  #
  # Written by `rake vocabulary` in routescope, which notes what the
  # driver reads while routescope's unit tests run, and copied here
  # unchanged: the "bgp4rd" section of its tmp/vocabulary.json. First at
  # routescope be270f3 (its #129) on 2026-11-14; again at routescope
  # d5030e6 on 2026-12-17, 28 methods and 384 key paths where the first
  # copy had 16 and 137: the VPN, VRF, EVPN, MAC-VRF, SRv6, RPKI and BMP
  # tables, and on the peers TCP authentication, GTSM, End-of-RIB, route
  # refresh, graceful restart, families and local_address. To refresh,
  # run that in routescope and copy the section again; do not edit by
  # hand.
  #
  # routescope's recorder notes a key only when the answer has it, so
  # every path here was in an answer of a real bgp4rd that routescope
  # recorded. Some are there only on some rows, or in some states.
  #
  # Some reads have keys in two shapes, because routescope reads both:
  # show.link_state as a page (rows[]) and as the bare array ([]) of a
  # bgp4rd from before it was paged; a VRF's srv6 as one object and, with
  # `srv6: per_af`, as a list. routescope_api_test.rb checks every key it
  # can make bgp4rd answer, and names the ones it cannot, with why.
  BGP4RD = {
    "events.subscribe" => [].freeze,
    "evpn.clear_duplicate" => [].freeze,
    "link_state.unreachable" => [].freeze,
    "peer.clear" => [].freeze,
    "peer.refresh" => [].freeze,
    "peer.start" => [].freeze,
    "peer.stop" => [].freeze,
    "route.originate" => [].freeze,
    "route.withdraw" => [].freeze,
    "show.adj_in" => [
      "next_offset", "rows", "rows[].as_path", "rows[].best", "rows[].communities",
      "rows[].extended_communities", "rows[].from", "rows[].large_communities",
      "rows[].local", "rows[].local_pref", "rows[].med", "rows[].next_hop",
      "rows[].origin", "rows[].prefix", "rows[].srv6", "rows[].srv6.behavior",
      "rows[].srv6.sid", "rows[].srv6.structure", "rows[].srv6.transposed", "total"
    ].freeze,
    "show.adj_out" => [
      "next_offset", "rows", "rows[].as_path", "rows[].communities",
      "rows[].extended_communities", "rows[].large_communities", "rows[].local_pref",
      "rows[].med", "rows[].next_hop", "rows[].origin", "rows[].prefix", "rows[].srv6",
      "rows[].srv6.behavior", "rows[].srv6.sid", "rows[].srv6.structure",
      "rows[].srv6.transposed", "total"
    ].freeze,
    "show.bmp" => [
      "next_offset", "rows", "rows[].connected_at", "rows[].last_error",
      "rows[].messages", "rows[].monitor", "rows[].state", "rows[].station", "total"
    ].freeze,
    "show.evpn" => [
      "next_offset", "rows", "rows[].best", "rows[].cluster_list", "rows[].encap",
      "rows[].eth_tag", "rows[].imported", "rows[].invalid", "rows[].ip",
      "rows[].label", "rows[].mac", "rows[].next_hop", "rows[].originator",
      "rows[].originator_id", "rows[].peer", "rows[].rd", "rows[].reason",
      "rows[].route_targets", "rows[].route_type", "rows[].seq", "rows[].srv6",
      "rows[].srv6.behavior", "rows[].srv6.sid", "rows[].srv6.structure",
      "rows[].srv6.transposed", "rows[].sticky", "rows[].valid", "rows[].vni", "total"
    ].freeze,
    "show.fib" => [
      "fib", "fib.backend", "fib.configured", "fib.failed", "fib.failed[].error",
      "fib.failed[].prefix", "fib.skipped", "fib.skipped[].prefix",
      "fib.skipped[].reason", "fib.total", "next_offset", "rows", "rows[].next_hop",
      "rows[].prefix", "rows[].srv6", "rows[].srv6.behavior", "rows[].srv6.sid",
      "rows[].srv6.structure", "rows[].srv6.transposed", "total"
    ].freeze,
    "show.link_state" => [
      "[].areas", "[].flags", "[].identifier", "[].local", "[].metric", "[].name",
      "[].peer", "[].prefix", "[].protocol_id", "[].remote", "[].since", "[].type",
      "next_offset", "rows", "rows[].adj_sids", "rows[].adj_sids[].label",
      "rows[].area", "rows[].areas", "rows[].flags", "rows[].forwarding",
      "rows[].identifier", "rows[].local", "rows[].metric", "rows[].name",
      "rows[].peer", "rows[].prefix", "rows[].prefix_sid", "rows[].prefix_sid.index",
      "rows[].protocol_id", "rows[].remote", "rows[].route_type", "rows[].since",
      "rows[].sr", "rows[].type", "total"
    ].freeze,
    "show.macvrf" => [
      "next_offset", "rows", "rows[].duplicate", "rows[].label", "rows[].mac",
      "rows[].moves", "rows[].place", "rows[].port", "rows[].seq", "rows[].sid",
      "rows[].since", "rows[].sticky", "rows[].vtep", "total"
    ].freeze,
    "show.macvrfs" => [
      "next_offset", "rows", "rows[].duplicates", "rows[].encapsulation",
      "rows[].error", "rows[].export", "rows[].flood", "rows[].flood_labels",
      "rows[].flood_sids", "rows[].import", "rows[].labels", "rows[].macs_local",
      "rows[].macs_remote", "rows[].rd", "rows[].sids", "rows[].vni",
      "rows[].vtep_state", "total"
    ].freeze,
    "show.peers" => [
      "[].address", "[].auth", "[].capabilities", "[].capabilities[].capability",
      "[].capabilities[].capability.safi", "[].capabilities[].code",
      "[].capabilities[].name", "[].description", "[].end_of_rib_received",
      "[].end_of_rib_received[].afi", "[].end_of_rib_received[].safi", "[].families",
      "[].families[].family", "[].families[].received", "[].families[].sent",
      "[].flaps", "[].graceful_restart", "[].graceful_restart.seconds_left",
      "[].graceful_restart.state", "[].held", "[].inq", "[].last_error",
      "[].local_address", "[].outq", "[].received", "[].refresh", "[].refresh.received",
      "[].refresh.sent", "[].refresh.stale", "[].remote_as", "[].router_id", "[].sent",
      "[].state", "[].ttl_security", "[].ttl_security.hops", "[].type", "[].uptime",
      "[].vrf"
    ].freeze,
    "show.rib" => [
      "rows", "rows[].decided_by", "rows[].paths", "rows[].paths[].as_path",
      "rows[].paths[].best", "rows[].paths[].communities",
      "rows[].paths[].extended_communities", "rows[].paths[].from",
      "rows[].paths[].large_communities", "rows[].paths[].local",
      "rows[].paths[].local_pref", "rows[].paths[].lost_at", "rows[].paths[].med",
      "rows[].paths[].next_hop", "rows[].paths[].origin", "rows[].paths[].reason",
      "rows[].paths[].stale", "rows[].prefix"
    ].freeze,
    "show.routes" => [
      "next_offset", "rows", "rows[].as_path", "rows[].best", "rows[].communities",
      "rows[].extended_communities", "rows[].from", "rows[].large_communities",
      "rows[].llgr_stale", "rows[].local", "rows[].local_pref", "rows[].med",
      "rows[].next_hop", "rows[].origin", "rows[].paths", "rows[].prefix",
      "rows[].srv6", "rows[].srv6.behavior", "rows[].srv6.sid", "rows[].srv6.structure",
      "rows[].srv6.transposed", "rows[].stale", "rows[].validation", "total"
    ].freeze,
    "show.rpki" => [
      "next_offset", "rows", "rows[].address", "rows[].expire", "rows[].last_error",
      "rows[].mode", "rows[].port", "rows[].preference", "rows[].refresh",
      "rows[].retry", "rows[].serial", "rows[].since", "rows[].state", "rows[].vrps_v4",
      "rows[].vrps_v6", "total"
    ].freeze,
    "show.rpki_vrps" => [
      "next_offset", "rows", "rows[].asn", "rows[].max_length", "rows[].prefix", "total"
    ].freeze,
    "show.srv6_sids" => [
      "next_offset", "rows", "rows[].behavior", "rows[].family", "rows[].macvrf",
      "rows[].sid", "rows[].table", "rows[].vrf", "total"
    ].freeze,
    "show.status" => [
      "as", "evpn", "evpn.errors", "evpn.macvrfs", "evpn.vtep", "peers",
      "peers[].address", "peers[].auth", "peers[].capabilities",
      "peers[].capabilities[].capability", "peers[].capabilities[].capability.afi",
      "peers[].capabilities[].capability.safi", "peers[].capabilities[].code",
      "peers[].capabilities[].name", "peers[].description",
      "peers[].end_of_rib_received", "peers[].end_of_rib_received[].afi",
      "peers[].end_of_rib_received[].safi", "peers[].families",
      "peers[].families[].family", "peers[].families[].received",
      "peers[].families[].sent", "peers[].flaps", "peers[].graceful_restart",
      "peers[].graceful_restart.seconds_left", "peers[].graceful_restart.state",
      "peers[].held", "peers[].inq", "peers[].last_error", "peers[].outq",
      "peers[].received", "peers[].refresh", "peers[].refresh.received",
      "peers[].refresh.sent", "peers[].refresh.stale", "peers[].remote_as",
      "peers[].router_id", "peers[].sent", "peers[].state", "peers[].ttl_security",
      "peers[].ttl_security.hops", "peers[].uptime", "peers[].vrf", "router_id", "rpki",
      "rpki.caches", "rpki.synced", "rpki.vrps_v4", "rpki.vrps_v6", "srv6",
      "srv6.locator", "srv6.prefix", "summary", "summary.established", "summary.peers",
      "summary.rib"
    ].freeze,
    "show.vpn" => [
      "next_offset", "rows", "rows[].as_path", "rows[].best", "rows[].cluster_list",
      "rows[].labels", "rows[].local_pref", "rows[].next_hop", "rows[].originator_id",
      "rows[].peer", "rows[].prefix", "rows[].rd", "rows[].route_targets", "rows[].soo",
      "rows[].vrf", "total"
    ].freeze,
    "show.vpn_labels" => [
      "next_offset", "rows", "rows[].installed", "rows[].label", "rows[].vrf", "total"
    ].freeze,
    "show.vrf" => [
      "next_offset", "rows", "rows[].dev", "rows[].error", "rows[].gateway",
      "rows[].installed", "rows[].next_hop", "rows[].peer", "rows[].prefix",
      "rows[].rd", "rows[].transport", "rows[].transport_labels", "rows[].vpn_labels",
      "rows[].vrf", "total"
    ].freeze,
    "show.vrfs" => [
      "next_offset", "rows", "rows[].device", "rows[].error", "rows[].export",
      "rows[].import", "rows[].installed", "rows[].name", "rows[].rd", "rows[].routes",
      "rows[].srv6", "rows[].srv6.sid", "rows[].srv6.state", "rows[].srv6[].family",
      "rows[].srv6[].sid", "rows[].srv6[].state", "rows[].table", "total"
    ].freeze
  }.freeze
end
