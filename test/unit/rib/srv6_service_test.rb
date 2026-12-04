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

require 'test/unit'
require 'bgp/rib'
require 'bgp/rib/srv6_service'

# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
#
# The SRv6 service a received VPN route asks for (RFC 9252), and the
# section 7 conditions that make one unusable without being malformed.
class TestBgpRibSrv6Service < Test::Unit::TestCase

  # FRR 10.7.1's VPNv4 UPDATE, as captured for pull request 1
  # (test/unit/path_attributes/prefix_sid_srv6_test.rb): 192.168.1.0/24,
  # End.DT4 from locator fc00:0:1::/48, function 1 transposed into a
  # Label Value of 16.
  FRR_V4 = 'ffffffffffffffffffffffffffffffff00900200000079900e002c000180180000000000000000fd5e000000000000000000000000000100700001030000fde800000001c0a80140010102500200008004040000000040050400000064c010080002fde800000064c028250500220001001e00fc00000000010000000000000000000000001300010006201010001030'

  PEER = BGP::Rib::Peer.new(:address => 'fd5e::1', :remote_as => 65000, :router_id => '1.1.1.1', :local_as => 65000)

  def info(sid = 'fc00:0:2::', behavior = 'End.DT46', structure = [32, 16, 16, 0, 16, 48], **kw)
    BGP::Prefix_sid::Srv6_sid_information.new(sid, behavior, BGP::Prefix_sid::Srv6_sid_structure.new(*structure), **kw)
  end

  def pa(*tlvs)
    BGP::Path_attribute.new(BGP::Origin.new(0), BGP::Prefix_sid.new(*tlvs))
  end

  def l3(i = info) ; BGP::Prefix_sid::Srv6_l3_service.new(i) ; end

  def service(i = info, labels: [0xe0000])
    BGP::Rib::Srv6Service.of(pa(l3(i)), labels)
  end

  # FRR's own route, through the adapter as bgp4rd reads it: the SID
  # comes back whole, fc00:0:1:1::, function 1 put back at bit 48.
  def test_frr_s_route_composes_its_sid
    u = BGP::Update.new([FRR_V4].pack('H*').is_packed, BGP::Update::Info.new(true))
    v = BGP::Rib::PeerAdapter.vpn_operations(u, PEER).first.last
    s = v.srv6
    assert(s.ok?, s.invalid.to_s)
    assert_equal(['fc00:0:1:1::', 19, 'End.DT4', true], [s.sid, s.behavior, s.behavior_name, s.transposed])
    assert_equal({ 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0,
                   'transposition_length' => 16, 'transposition_offset' => 48 }, s.structure)
    assert_equal({ 'sid' => 'fc00:0:1:1::', 'behavior' => 'End.DT4', 'structure' => s.structure, 'transposed' => true },
                 s.to_h)
  end

  # Section 4, the arithmetic vector of section 3.2.1: function 0xe000,
  # 16 bits at offset 48, sent as the top 16 bits of the Label Value.
  def test_a_transposed_sid_takes_its_bits_from_the_label
    s = service(info('fc00:0:2::'), labels: [0xe0000])
    assert(s.ok?)
    assert_equal('fc00:0:2:e000::', s.sid)
  end

  # Not transposed: the SID as sent, whatever the label (section 5.1's
  # Implicit NULL, 3).
  def test_a_whole_sid_is_used_as_sent
    s = service(info('fc00:0:2:e000::', 'End.DT46', [32, 16, 16, 0, 0, 0]), labels: [3])
    assert_equal(['fc00:0:2:e000::', false, nil], [s.sid, s.transposed, s.invalid])
  end

  # A SID Information sub-TLV with no SID Structure: nothing is
  # transposed, and there is nothing to check.
  def test_no_structure_is_no_transposition
    i = BGP::Prefix_sid::Srv6_sid_information.new('fc00:0:2:e000::', 'End.DT46')
    s = service(i, labels: [3])
    assert_equal(['fc00:0:2:e000::', nil, false, nil], [s.sid, s.structure, s.transposed, s.invalid])
  end

  def test_no_l3_service_tlv_is_no_service
    assert_nil(BGP::Rib::Srv6Service.of(BGP::Path_attribute.new(BGP::Origin.new(0)), [16]))
    assert_nil(BGP::Rib::Srv6Service.of(nil, [16]))
    # Section 8.1: type 4 is deprecated, and is no SRv6 service.
    tlv4 = BGP::Prefix_sid::Tlv.new(BGP::Prefix_sid::SRV6_VPN_DEPRECATED, ['00'].pack('H*'))
    assert_nil(BGP::Rib::Srv6Service.of(pa(tlv4), [16]))
    # The L2 Service TLV is EVPN's, not an L3 VPN route's.
    l2 = BGP::Prefix_sid::Srv6_l2_service.new(info)
    assert_nil(BGP::Rib::Srv6Service.of(pa(l2), [16]))
  end

  def test_an_l3_service_tlv_with_no_sid_information_is_invalid
    s = BGP::Rib::Srv6Service.of(pa(BGP::Prefix_sid::Srv6_l3_service.new), [16])
    assert_equal('an SRv6 L3 Service TLV with no SID Information', s.invalid)
    assert(!s.ok?)
  end

  # Section 7: "all but the first instance MUST be ignored".
  def test_the_first_l3_service_tlv_is_the_one_used
    s = BGP::Rib::Srv6Service.of(pa(l3(info('fc00:0:2::')), l3(info('fc00:0:9::'))), [0xe0000])
    assert_equal('fc00:0:2:e000::', s.sid)
  end

  # Section 3.1: "An unrecognized SRv6 Endpoint Behavior MUST NOT be
  # considered invalid".
  def test_an_unknown_behaviour_with_no_argument_is_used
    s = service(info('fc00:0:2::', 0x7777), labels: [0xe0000])
    assert(s.ok?)
    assert_equal(0x7777, s.to_h['behavior'], 'unnamed, so the number')
  end

  # Section 7, each condition that makes the path ineligible, and the
  # boundary beside it that does not.
  def test_a_transposition_length_over_20_is_invalid
    assert_match(/Transposition Length of 21, more than 20/, service(info('fc00:0:2::', 'End.DT46', [32, 16, 24, 0, 21, 48])).invalid)
    assert_nil(service(info('fc00:0:2::', 'End.DT46', [32, 16, 24, 0, 20, 48])).invalid)
  end

  def test_a_transposition_past_the_sid_is_invalid
    assert_match(/Offset 56 and Length 16 go past the SID's 64 bits/,
                 service(info('fc00:0:2::', 'End.DT46', [32, 16, 16, 0, 16, 56])).invalid)
    assert_nil(service(info('fc00:0:2::', 'End.DT46', [32, 16, 16, 0, 16, 48])).invalid, 'ends exactly at 64')
  end

  def test_lengths_over_128_are_invalid
    assert_match(/add up to 136 bits, more than 128/, service(info('fc00:0:2::', 'End.DT46', [64, 32, 32, 8, 0, 0])).invalid)
    assert_nil(service(info('fc00:0:2::', 'End.DT46', [64, 32, 32, 0, 0, 0])).invalid)
  end

  def test_a_transposed_sid_with_no_label_is_invalid
    assert_match(/no label field/, service(info, labels: []).invalid)
  end

  # Section 3.2.1: an Argument the behaviour does not take.
  def test_an_argument_on_a_behaviour_that_takes_none_is_invalid
    %w[End.DX6 End.DX4 End.DT6 End.DT4 End.DT46].each do |b|
      assert_match(/an Argument of 8 bits with #{b}, which takes none/,
                   service(info('fc00:0:2::', b, [32, 16, 16, 8, 16, 48])).invalid)
    end
    assert_match(/behaviour 30583, which is not known/, service(info('fc00:0:2::', 0x7777, [32, 16, 16, 8, 16, 48])).invalid)
    # End.DT2M takes one (RFC 8986 section 4.12, Arg.FE2), and is left alone.
    assert_nil(service(info('fc00:0:2::', 'End.DT2M', [32, 16, 16, 8, 16, 48])).invalid)
  end

  # An invalid service keeps the SID as sent: composing it from a label
  # that may be anything would answer a SID nobody sent.
  def test_an_invalid_service_keeps_the_sid_as_sent
    s = service(info('fc00:0:2::', 'End.DT46', [32, 16, 24, 0, 21, 48]), labels: [0xe0000])
    assert_equal('fc00:0:2::', s.sid)
    assert_match(/Transposition Length/, s.to_h['invalid'])
  end

  # EVPN over SRv6 (RFC 9252 section 6): the L2 Service TLV, and a
  # 24-bit field. docs/design/evpn-srv6.md, decision 5: the function at
  # the top of the 24 bits, so 0xe00100 is function 0xe001.

  def l2(i) ; BGP::Prefix_sid::Srv6_l2_service.new(i) ; end

  def test_an_l2_service_takes_its_bits_from_the_24_bit_field
    s = BGP::Rib::Srv6Service.of(pa(l2(info('fc00:0:2::', 'End.DT2U'))), [0xe00100], l2: true)
    assert_equal(['fc00:0:2:e001::', 23, true], [s.sid, s.behavior, s.transposed])
    assert_nil(s.invalid)
    assert_nil(BGP::Rib::Srv6Service.of(pa(l2(info)), [0xe00100]), 'an L3 reader does not read an L2 TLV')
    assert_nil(BGP::Rib::Srv6Service.of(pa(l3(info)), [0xe00100], l2: true), 'nor the other way round')
  end

  # Section 6: "the Transposition Length MUST be less than or equal to
  # 24", where section 3.2.1 says 20 for a label of RFC 8277.
  def test_an_l2_transposition_length_over_24_is_invalid
    st = ->(tl) { info('fc00:0:2::', 'End.DT2M', [32, 16, 32, 0, tl, 48]) }
    assert_nil(BGP::Rib::Srv6Service.of(pa(l2(st.call(24))), [0xe00100], l2: true).invalid)
    assert_match(/Transposition Length of 25, more than 24/,
                 BGP::Rib::Srv6Service.of(pa(l2(st.call(25))), [0xe00100], l2: true).invalid)
    assert_match(/no SID Information/, BGP::Rib::Srv6Service.of(pa(BGP::Prefix_sid::Srv6_l2_service.new), [0], l2: true).invalid)
  end

  # A received EVPN route reads its whole 24-bit field: Label1 for type
  # 2, the PMSI label for type 3.
  def test_an_evpn_route_reads_its_sid
    nlri = { :mac_ip_advertisement => { :rd => [1, 1], :ethernet_tag_id => 0, :mac => '02:00:00:00:01:02',
                                        :label1 => { :label => 0xe0010, :exp => 0, :bottom => 0 } } }
    mp = BGP::Mp_reach.new(:afi => 25, :safi => 70, :nexthop => ['fc00:0:2::1'], :nlris => [nlri])
    u = BGP::Update.new(BGP::Update.new(BGP::Path_attribute.new(BGP::Origin.new(0), BGP::As_path.new, mp,
                                                                BGP::Prefix_sid.new(l2(info('fc00:0:2::', 'End.DT2U'))))).encode)
    v = BGP::Rib::PeerAdapter.evpn_operations(u, PEER).first.last
    assert_equal('fc00:0:2:e001::', v.srv6.sid)
  end
end
