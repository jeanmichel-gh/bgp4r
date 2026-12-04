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

# Which lab test goes in which CI job.
#
# The lab tests used to run as one serial suite, which made the lab job
# the sum of every file and the whole workflow's clock: 12m42s on
# 95fe87b where no other job reached 50s. They are independent, so CI
# runs them as a matrix and the job's cost becomes the slowest group
# rather than the total.
#
# **The grouping lives here and not in the workflow**, for one reason: a
# list in the YAML would let a new lab test run in no job at all, and
# nothing would say so. `test/unit/lab_groups_test.rb` requires every
# file under test/functional/lab to be in exactly one group, so a new
# one fails the unit suite until it is assigned. That is the same guard
# shape as the discovered tables in evpn_doc_test.rb.
#
# Each group's name says the rule for where a new file goes, and the
# split is balanced against measured times so no group dominates. The
# times are from 2026-10-31, gobgpd 3.23.0 and bgpd 8.4.4, and are
# comments rather than assertions because a runner is not this machine.
module LabGroups

  DIR = 'test/functional/lab'

  GROUPS = {
    # Needs a Docker daemon. The fault matrix here is the GoBGP **4**
    # measurement, where gobgp-matrix below is GoBGP 3, which is
    # deliberate: the two versions do not answer alike.
    'compose' => %w[
      fault_matrix_test
      routegen_test
      two_speakers_test
    ],

    # The RFC 7606 fault matrix against a native gobgpd. One file, and
    # still the heaviest: 18 cases, each on a session of its own. 123s.
    'gobgp-matrix' => %w[
      fault_matrix_native_test
    ],

    # What GoBGP makes of something bgp4r learned to speak. A new EVPN,
    # flow spec or RT-constrain test goes here, and so does an
    # attribute's, which `attr_set_gobgp_test` is: the group is about
    # where the outside opinion comes from, not about the NLRI. **399s
    # as a group**, measured on 2026-11-01, where it was 139s with two
    # files, 223s with three, 273s with four and 291s with five. Each
    # entry costs 30 to 85s, because every case wants a session of its
    # own.
    #
    # The rule stays the rule, so a new one goes here even though that
    # makes this group the lab job's clock. **Splitting it is overdue
    # rather than merely the next lever**: at 399s it is 3.2 times
    # gobgp-matrix, the next group, where the note here said "roughly
    # double" at 291s, and the whole lab job now costs what this group
    # costs. The split is a line here plus a matrix entry, and the
    # obvious cut is by direction, since `link_state_gobgp_test` is the
    # only entry whose router encodes the family under test.
    # Rebalancing instead by moving a file into a group whose name does
    # not describe it is not an option, because the names are what tell
    # the next person where to put things.
    #
    # `mcast_vpn_gobgp_test` is the odd one and belongs here all the
    # same: it measures an **absence**, since GoBGP has no SAFI 5, so
    # what it asserts is how the router says it does not have the
    # family. The group is about where the outside opinion comes from,
    # and that is still GoBGP.
    #
    # So is `link_state_gobgp_test`, for the same reason and one more:
    # it is the only lab test here that measures **both** directions,
    # since GoBGP can originate a BGP-LS route, so GoBGP's opinion is
    # also GoBGP's encoder. **87s run on its own**, and the group went
    # from 291s to 399s when it was added, which is what took it past
    # the split threshold above.
    #
    # This said "124s of the group on its own" until part 5a, and that
    # number came from the red run CLAUDE.md's own part 7 entry
    # disowns: two cases failing and waiting out their 30s timeouts, so
    # it measured the timeouts. The correction landed in CLAUDE.md and
    # not here, which is the ordinary way a number drifts in this
    # repository. Measure the file, and fix every copy.
    'gobgp-families' => %w[
      attr_set_gobgp_test
      evpn_gobgp_test
      evpn_srv6_gobgp_test
      flow_spec_gobgp_test
      link_state_gobgp_test
      mcast_vpn_gobgp_test
      rt_constrain_gobgp_test
      srv6_fault_gobgp_test
    ],

    # Against GoBGP **4**, where every group above is GoBGP 3.23.0. Its
    # job installs 4.10.0 the same way, so a file measured against 4
    # runs rather than omitting itself. `link_state_sr_gobgp_test` is
    # RFC 9085 and RFC 9086 in BGP-LS, which GoBGP 3 has no client
    # grammar for, at the codec and with bgp4rd itself (its Producer and
    # its show.link_state). 39s, measured on 2026-11-22.
    'gobgp4' => %w[
      link_state_sr_gobgp_test
      tcp_ao_gobgp_test
    ],

    # What GoBGP makes of our export side and of RFC 7911. A new
    # send-side lab test against GoBGP goes here. 74s.
    #
    # gen_gobgp_test is here because it is a send-side test of the
    # same shape: bgp4r sends, GoBGP reads, the RIB is compared.
    'gobgp-router' => %w[
      add_path_gobgp_test
      gen_gobgp_test
      rib_router_gobgp_test
    ],

    # Everything needing FRR's bgpd. Small enough to stay one group:
    # 101s all together, measured on 2026-11-01 and under every group
    # above, where `mcast_vpn_frr_test` is 7s of it and
    # `link_state_frr_test` 6s. Those two are the cheap ones because
    # they measure an **absence**: FRR has neither family, so there is
    # no RIB to wait on. The two answer differently from their GoBGP
    # twins in both cases; see docs/mcast-vpn.md section 9 and
    # docs/bgp-ls.md section 11.
    'frr' => %w[
      capabilities_frr_test
      cease_frr_test
      end_of_rib_frr_test
      evpn_frr_test
      fault_matrix_frr_test
      flow_spec_frr_test
      gen_frr_test
      link_state_frr_test
      mcast_vpn_frr_test
      md5_frr_test
      route_refresh_frr_test
      route_refresh_fault_frr_test
      graceful_restart_frr_test
      llgr_frr_test
      gr_fault_frr_test
      llgr_fault_frr_test
      srv6_fault_frr_test
      rib_router_frr_test
      rpki_frr_test
      bmp_frr_test
      bmp_bgp4rd_frr_test
      rtr_fault_frr_test
      vpn_frr_test
    ],

    # Needs **both** gobgpd and FRR's bgpd, which is why it is a group
    # of its own: a `bgp4rd` route reflector with one client of each
    # kind, so two real routers read one reflector's UPDATE. A new lab
    # test that wants both routers at once goes here. 7s, measured on
    # 2026-11-05.
    'reflector' => %w[
      reflector_test
    ],

    # No router binary and no Docker. fib_test is here and needs
    # CAP_NET_ADMIN, which is why this group's job runs it a second time
    # under sudo; see the workflow. 10s.
    #
    # add_path_topology_test reads lab/topologies/add-path's own files and
    # never starts anything, so it belongs here rather than in `compose`
    # beside the Compose test of the topology it describes.
    # bgp4r_lab_topology_test is the same shape for the containerlab
    # topology, and is here for the same reason: it parses that folder and
    # loads each node file through the program that reads it, with no
    # Docker daemon, no router binary and no socket. Hundredths of a
    # second. rr_lab_topology_test is the same again for routescope/labs/
    # rr-lab, the route reflection lab, and fwd_lab_topology_test for
    # fwd-lab. fwd_lab_netns_test runs fwd-lab's own files in network
    # namespaces and pings across them, so like fib_test it needs
    # CAP_NET_ADMIN and runs again under sudo. About 30s.
    # srv6_vrf_netns_test is the same for VPN routes over SRv6: four
    # namespaces, routes bgp4r put in a VRF toward a SID, and pings
    # across them, again under sudo. About 6s. srv6_pe_netns_test is two
    # bgp4rd PEs in process with their kernels in namespaces, each
    # giving out its SID and sending its routes with it. About 8s.
    # evpn_srv6_netns_test is EVPN over SRv6: two bgp4rd PEs and two
    # vtep4rd, the real program from a vtep4r checkout, pinging across a
    # MAC-VRF, again under sudo. About 12s.
    'local' => %w[
      add_path_topology_test
      bfd_frr_lab_topology_test
      bmp_lab_topology_test
      bgp4r_lab_topology_test
      evpn_srv6_netns_test
      fib_test
      fwd_lab_netns_test
      fwd_lab_topology_test
      generate_test
      gr_lab_topology_test
      log_level_test
      routegen_loopback_test
      rpki_lab_topology_test
      rr_lab_topology_test
      speaker_router_test
      speaker_test
      srv6_labs_topology_test
      srv6_pe_netns_test
      srv6_vrf_netns_test
    ],
  }.freeze

  class << self

    # Every lab test file on disk, as paths. This is a glob and not the
    # union of GROUPS, so `ruby test/run_lab.rb` with no argument runs a
    # new file the day it lands, whether or not it has been assigned.
    # The guard test is what makes the assignment happen.
    def all_files
      Dir["#{DIR}/*_test.rb"].sort
    end

    # The basenames on disk, without the extension, which is the form
    # GROUPS lists.
    def present
      all_files.collect { |f| File.basename(f, '.rb') }.sort
    end

    def groups
      GROUPS.keys
    end

    # The paths of one group. Raises on a name that is not a group,
    # rather than running nothing and exiting 0, which would read as a
    # passing job.
    def files(group)
      names = GROUPS[group]
      unless names
        raise ArgumentError,
          "unknown lab group #{group.inspect}, have #{groups.join(', ')}"
      end
      names.sort.collect { |n| "#{DIR}/#{n}.rb" }
    end

    # The group a file belongs to, or nil. Used by the guard test to
    # name what is unassigned.
    def group_of(name)
      GROUPS.each { |g, names| return g if names.include?(name) }
      nil
    end

  end

end
