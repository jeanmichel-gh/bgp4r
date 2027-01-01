#--
# Copyright 2010, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'test/unit'
require 'bgp4r'

class Mbgp_cap_Test < Test::Unit::TestCase
  include BGP::OPT_PARM::CAP
  def test_1
    mbgp1 = Mbgp.new(1,1)
    mbgp2 = Mbgp.new(['0206010400010001'].pack('H*'))
    mbgp3 = Mbgp.new(mbgp1.encode)
    assert_equal(mbgp2.encode, mbgp3.encode)
    assert_equal "Option Capabilities Advertisement (2): [0206010400010001]\n    Multiprotocol Extensions (1), length: 4\n      AFI IPv4 (1), SAFI Unicast (1)", mbgp2.to_s
  end
  def test_mbgp_capabilities
    assert_equal(1,Mbgp.ipv4_unicast.afi)
    assert_equal(1,Mbgp.ipv4_unicast.safi)
    assert_equal(2,Mbgp.ipv6_unicast.afi)
    assert_equal(1,Mbgp.ipv6_unicast.safi)
    assert_equal(3,Mbgp.nsap_unicast.afi)
    assert_equal(1,Mbgp.nsap_unicast.safi)
    assert_equal(1,Mbgp.ipv4_multicast.afi)
    assert_equal(2,Mbgp.ipv4_multicast.safi)
    assert_equal(2,Mbgp.ipv6_multicast.afi)
    assert_equal(2,Mbgp.ipv6_multicast.safi)
    assert_equal(3,Mbgp.nsap_multicast.afi)
    assert_equal(2,Mbgp.nsap_multicast.safi)
    assert_equal(1,Mbgp.ipv4_mpls_vpn_unicast.afi)
    assert_equal(2,Mbgp.ipv6_mpls_vpn_multicast.afi)
    assert_equal(3,Mbgp.nsap_mpls_vpn_unicast.afi)
    assert_equal(128,Mbgp.ipv4_mpls_vpn_unicast.safi)
    assert_equal(129,Mbgp.ipv6_mpls_vpn_multicast.safi)
    assert_equal(128,Mbgp.nsap_mpls_vpn_unicast.safi)
  end

  # An AFI or a SAFI IANA has no name for prints its number. Both forms
  # used to interpolate a nil: to_s said "AFI  (999), SAFI  (77)" and
  # to_s_brief said "MBGP , ". Building is never validated, so any AFI and
  # any SAFI can be sent and a Capability message then showed a row that
  # named nothing.
  def test_an_unnamed_address_family_prints_its_number
    cap = Mbgp.new(999, 77)
    assert_equal('MBGP 999, 77', cap.to_s_brief)
    assert_match(/AFI 999, SAFI 77/, cap.to_s)
    # A named one is unchanged.
    assert_equal('MBGP IPv6, Labeled VPN Unicast', Mbgp.new(2, 128).to_s_brief)
    assert_match(/AFI IPv4 \(1\), SAFI Unicast \(1\)/, Mbgp.new(1, 1).to_s)
  end

  # The third build path, which was missing: a Hash reached IANA.afi and
  # raised TypeError. Both the nested form to_hash writes and the bare
  # inner hash are taken.
  def test_builds_from_its_own_hash
    [[1, 1], [2, 1], [1, 128], [2, 128]].each do |afi, safi|
      cap = Mbgp.new(afi, safi)
      assert_equal({ :code => 1, :capability => { :afi => afi, :safi => safi } },
                   cap.to_hash)
      assert_equal(cap.encode, Mbgp.new(cap.to_hash).encode, "#{afi}/#{safi}")
      assert_equal(cap.encode, Mbgp.new(:afi => afi, :safi => safi).encode)
    end
  end

  # RFC 9552 section 5.2 puts BGP-LS on AFI 16388 / SAFI 71, and both
  # registries call their entry BGP-LS. The name used to split into AFI
  # `bgp` and SAFI `ls`, so `{mbgp: bgp_ls}` in a node file built an
  # AFI with no SAFI. Every way a name reaches the class is checked.
  def test_bgp_ls_is_a_named_family
    [Mbgp.new(:bgp_ls), Mbgp.new('bgp_ls'), Mbgp.bgp_ls].each do |cap|
      assert_equal([16388, 71], [cap.afi, cap.safi])
      assert_equal(Mbgp.new(16388, 71).encode, cap.encode)
    end
    assert_equal([16388, 72], [Mbgp.bgp_ls_vpn.afi, Mbgp.bgp_ls_vpn.safi])
    assert_equal([16388, 72], [Mbgp.new(:bgp_ls_vpn).afi, Mbgp.new(:bgp_ls_vpn).safi])
  end

  # The node file form goes through Neighbor#capability, with a name and
  # its arguments as YAML gives them, and through the one-word form.
  def test_a_neighbor_builds_bgp_ls_by_name
    n = BGP::Neighbor.new(4, 100, 180, '1.1.1.1', '127.0.0.1', '127.0.0.1')
    [['mbgp', :bgp_ls], ['mbgp_bgp_ls']].each do |args|
      cap = n.capability(*args).last
      assert_equal([16388, 71], [cap.afi, cap.safi], args.inspect)
    end
  end
end
