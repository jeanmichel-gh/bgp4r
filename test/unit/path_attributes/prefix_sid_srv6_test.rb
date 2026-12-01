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
require 'bgp4r'

# RFC 9252's SRv6 Service TLVs in the Prefix-SID attribute,
# bgp/path_attributes/prefix_sid_srv6.rb. RFC 9252 carries no hex, so
# the octets here are FRR 10.7.1's, captured on ospflab on 2026-12-01
# (docs/design/srv6-services.md, "Measured"), and hand-built cases cut
# from them.
class TestPrefixSidSrv6 < Test::Unit::TestCase
  include BGP

  Structure = Prefix_sid::Srv6_sid_structure
  Info = Prefix_sid::Srv6_sid_information
  L3 = Prefix_sid::Srv6_l3_service
  L2 = Prefix_sid::Srv6_l2_service
  Tlv = Prefix_sid::Tlv

  # FRR 10.7.1's VPNv4 UPDATE: 192.168.1.0/24 in RD 65000:1, next hop
  # fd5e::1 (RFC 8950, 24 octets), label field 000103, and the SID
  # fc00:0:1:: End.DT4 transposed 16 at 48.
  FRR_V4 = 'ffffffffffffffffffffffffffffffff00900200000079900e002c000180180000000000000000fd5e000000000000000000000000000100700001030000fde800000001c0a80140010102500200008004040000000040050400000064c010080002fde800000064c028250500220001001e00fc00000000010000000000000000000000001300010006201010001030'
  # Its VPNv6 UPDATE: 2001:db8:1::/64, a 48-octet next hop, End.DT6.
  FRR_V6 = 'ffffffffffffffffffffffffffffffff00ad0200000096900e0049000280300000000000000000fd5e00000000000000000000000000010000000000000000fe8000000000000000db82fffe0eb35700980002030000fde80000000120010db80001000040010102500200008004040000000040050400000064c010080002fde800000064c028250500220001001e00fc00000000010000000000000000000000001200010006201010001030'
  # FRR_V4's Prefix-SID attribute alone.
  PSID = 'c028250500220001001e00fc00000000010000000000000000000000001300010006201010001030'
  # Its pieces.
  STRUCT = '010006' + '201010001030'
  INFO   = '01001e' + '00' + 'fc000000000100000000000000000000' + '00' + '0013' + '00' + STRUCT
  L3HEX  = '050022' + '00' + INFO

  def wire(hex) [hex].pack('H*').is_packed end

  def attr_hex(value_hex)
    format('c028%02x', value_hex.length / 2) + value_hex
  end

  def update(hex)
    Update.new(wire(hex), Update::Info.new(true, :lenient))
  end

  def frr_info
    Prefix_sid.new(wire(PSID)).srv6_l3_service.sid_information
  end

  # ---- FRR 10.7.1's octets -------------------------------------------

  def test_frrs_vpnv4_update_reads_and_replays
    u = update(FRR_V4)
    assert_equal(FRR_V4, u.to_shex)
    pa = u.path_attribute
    assert_equal([], pa.errors.collect(&:reason))
    assert_equal([], pa.undecoded)
    psid = pa[ATTR::PREFIX_SID]
    assert_kind_of(L3, psid.srv6_l3_service)
    info = psid.srv6_l3_service.sid_information
    assert_equal('fc00:0:1::', info.sid)
    assert_equal(19, info.behavior)
    assert_equal('End.DT4', info.behavior_name)
    assert_equal([32, 16, 16, 0, 16, 48],
                 Structure::FIELDS.collect { |f| info.structure.send(f) })
  end

  # The whole SID comes back from the NLRI's Label Value, 16, which is
  # function 1 at the top of the field: what FRR installs as
  # fc00:0:1:1:: End.DT4.
  def test_frrs_sid_is_composed_from_the_label
    u = update(FRR_V4)
    label = u.path_attribute[ATTR::MP_REACH].nlris.first.to_hash[:label]
    assert_equal(16, label)
    assert_equal('fc00:0:1:1::', frr_info.sid_with(label))
  end

  def test_frrs_vpnv6_update_is_end_dt6_function_2
    u = update(FRR_V6)
    assert_equal(FRR_V6, u.to_shex)
    assert_equal([], u.path_attribute.errors)
    info = u.path_attribute[ATTR::PREFIX_SID].srv6_l3_service.sid_information
    assert_equal('End.DT6', info.behavior_name)
    assert_equal('fc00:0:1:2::', info.sid_with(32))
  end

  # ---- four ways in, one octet string --------------------------------

  def test_the_attribute_built_four_ways
    values = Prefix_sid.new(L3.new(Info.new('fc00:0:1::', 'End.DT4', Structure.new(32, 16, 16, 0, 16, 48))))
    from_wire = Prefix_sid.new(wire(PSID))
    from_hash = Prefix_sid.new(:srv6_l3_service => { :sub_tlvs => [{ :sid_information =>
      { :sid => 'fc00:0:1::', :behavior => 'End.DT4',
        :structure => { :block => 32, :node => 16, :function => 16,
                        :transposition_length => 16, :transposition_offset => 48 } } }] })
    from_self = Prefix_sid.new(from_wire)
    [values, from_wire, from_hash, from_self].each { |a| assert_equal(PSID, a.to_shex) }
    assert_equal(PSID, Prefix_sid.new(from_wire.to_hash).to_shex)
  end

  def test_the_structure_built_four_ways
    want = STRUCT
    [Structure.new(32, 16, 16, 0, 16, 48),
     Structure.new(:block => 32, :node => 16, :function => 16, :transposition_length => 16, :transposition_offset => 48),
     Structure.new(['201010001030'].pack('H*')),
     Structure.new(Structure.new(32, 16, 16, 0, 16, 48))].each do |s|
      assert_equal(want, s.encode.unpack1('H*'))
      assert_equal(want, Structure.new(s.to_hash).encode.unpack1('H*'))
    end
    assert(Structure.new(32, 16, 16, 0, 16, 48).transposed?)
    assert(!Structure.new(32, 16, 16).transposed?)
  end

  def test_the_sid_information_built_four_ways
    [Info.new('fc00:0:1::', 19, [32, 16, 16, 0, 16, 48]),
     Info.new(:sid_information => { :sid => 'fc00:0:1::', :behavior => 19,
                                    :structure => { :block => 32, :node => 16, :function => 16,
                                                    :transposition_length => 16, :transposition_offset => 48 } }),
     Info.new(wire(INFO[6..])),
     Info.new(frr_info)].each do |i|
      assert_equal(INFO, i.encode.unpack1('H*'))
      assert_equal(INFO, Info.new(i.to_hash).encode.unpack1('H*'))
    end
  end

  # A SID given as text is never mistaken for octets: only the
  # is_packed? mark says wire.
  def test_a_sid_as_text_is_not_wire
    assert_equal('fc00::1', Info.new('fc00::1', 'End.DT46').sid)
  end

  def test_the_service_tlv_built_four_ways
    i = Info.new('fc00:0:1::', 'End.DT4', Structure.new(32, 16, 16, 0, 16, 48))
    [L3.new(i), L3.new(wire(L3HEX[6..])), L3.new(L3.new(i)),
     L3.new(:srv6_l3_service => { :sub_tlvs => [i.to_hash] })].each do |t|
      assert_equal(L3HEX, t.encode.unpack1('H*'))
      assert_equal(L3HEX, L3.new(t.to_hash).encode.unpack1('H*'))
    end
  end

  # Type 6 is type 5's layout (section 2).
  def test_the_l2_service_tlv_is_the_same_layout
    l2 = L2.new(Info.new('fc00:0:1:9::', 'End.DX2'))
    hex = l2.encode.unpack1('H*')
    assert_equal('06', hex[0, 2])
    a = Prefix_sid.new(wire(attr_hex(hex)))
    assert_kind_of(L2, a.srv6_l2_service)
    assert_equal('End.DX2', a.srv6_l2_service.sid_information.behavior_name)
    assert_equal(a.to_shex, Prefix_sid.new(a.to_hash).to_shex)
  end

  def test_the_hash_is_plain_when_nothing_is_unusual
    h = frr_info.to_hash[:sid_information]
    assert_equal(%i[sid behavior structure], h.keys)
  end

  def test_an_unnamed_behaviour_hashes_as_its_number
    i = Info.new('fc00::', 0x7777)
    assert_equal(0x7777, i.to_hash[:sid_information][:behavior])
    assert_equal(i.encode, Info.new(i.to_hash).encode)
    assert_equal('Opaque', Info.new('fc00::', 0xffff).behavior_name)
  end

  # ---- keep and echo: section 2 --------------------------------------

  # "all Reserved fields in the TLV, Sub-TLV, or Sub-Sub-TLV MUST be
  # propagated unchanged". The Flags octet's unknown bits too.
  def test_reserved_and_flags_are_echoed_and_hashed_only_when_set
    info = '01001e' + 'aa' + 'fc000000000100000000000000000000' + 'bb' + '0013' + 'cc' + STRUCT
    hex = attr_hex('050022' + 'dd' + info)
    a = Prefix_sid.new(wire(hex))
    assert_equal(hex, a.to_shex)
    l3 = a.srv6_l3_service
    assert_equal(0xdd, l3.reserved)
    i = l3.sid_information
    assert_equal([0xaa, 0xbb, 0xcc], [i.reserved1, i.flags, i.reserved2])
    h = a.to_hash[:prefix_sid][:srv6_l3_service]
    assert_equal(0xdd, h[:reserved])
    assert_equal({ :reserved1 => 0xaa, :flags => 0xbb, :reserved2 => 0xcc },
                 h[:sub_tlvs][0][:sid_information].slice(:reserved1, :flags, :reserved2))
    assert_equal(hex, Prefix_sid.new(a.to_hash).to_shex)
  end

  # Section 7: "Any TLV, Sub-TLV, or Sub-Sub-TLV is not considered
  # malformed because its Type is unrecognized." Kept, in order.
  def test_unknown_types_at_both_levels_are_kept_in_order
    info = '010024' + INFO[6, 42] + '090002beef' + STRUCT
    info[2, 4] = format('%04x', info.length / 2 - 3)
    val = '00' + 'c80001ff' + info
    hex = attr_hex('05' + format('%04x', val.length / 2) + val)
    a = Prefix_sid.new(wire(hex))
    assert_equal(hex, a.to_shex)
    subs = a.srv6_l3_service.sub_tlvs
    assert_equal([Tlv, Info], subs.collect(&:class))
    assert_equal([Tlv, Structure], subs[1].sub_sub_tlvs.collect(&:class))
    assert_equal(subs[1].structure, subs[1].sub_sub_tlvs[1])
    assert_equal(hex, Prefix_sid.new(a.to_hash).to_shex)
    assert_equal([], Path_attribute.new(wire(hex)).errors)
  end

  # A Sub-TLV header cut short is kept as the Service TLV's tail.
  def test_a_cut_sub_tlv_is_kept_as_a_tail
    hex = attr_hex('050003' + '00' + '01ff')
    a = Prefix_sid.new(wire(hex))
    assert_equal(hex, a.to_shex)
    assert_equal('01ff', a.srv6_l3_service.to_hash[:srv6_l3_service][:tail])
    assert_equal(hex, Prefix_sid.new(a.to_hash).to_shex)
  end

  # A SID Information shorter than 21 has no SID to read, so it stays a
  # plain Tlv and replays; so do a SID Structure that is not 6 octets
  # and a Service TLV with no RESERVED octet.
  def test_what_a_class_cannot_read_stays_a_plain_tlv
    short = attr_hex('050018' + '00' + '010014' + INFO[6, 40])
    a = Prefix_sid.new(wire(short))
    assert_equal(short, a.to_shex)
    assert_equal([Tlv], a.srv6_l3_service.sub_tlvs.collect(&:class))

    info = '01001f' + INFO[6, 42] + '010007' + '20101000103000'
    odd = attr_hex('050023' + '00' + info)
    b = Prefix_sid.new(wire(odd))
    assert_equal(odd, b.to_shex)
    assert_equal([Tlv], b.srv6_l3_service.sid_information.sub_sub_tlvs.collect(&:class))
    assert_nil(b.srv6_l3_service.sid_information.structure)

    empty = attr_hex('050000')
    c = Prefix_sid.new(wire(empty))
    assert_equal(empty, c.to_shex)
    assert_nil(c.srv6_l3_service)
    assert_equal(empty, Prefix_sid.new(c.to_hash).to_shex)
  end

  # Section 7: "all but the first instance MUST be ignored". The first
  # answers; the second replays.
  def test_the_first_l3_service_tlv_is_the_one
    second = L3.new(Info.new('fc00:0:9:9::', 'End.DT46')).encode.unpack1('H*')
    hex = attr_hex(L3HEX + second)
    a = Prefix_sid.new(wire(hex))
    assert_equal('fc00:0:1::', a.srv6_l3_service.sid_information.sid)
    assert_equal(hex, a.to_shex)
    assert_equal(hex, Prefix_sid.new(a.to_hash).to_shex)
  end

  def test_beside_a_label_index
    hex = attr_hex('010007' + '00000000000064' + L3HEX)
    a = Prefix_sid.new(wire(hex))
    assert_equal(100, a.label_index)
    assert_equal('fc00:0:1::', a.srv6_l3_service.sid_information.sid)
    assert_equal(hex, Prefix_sid.new(a.to_hash).to_shex)
  end

  def test_the_value_buffers_are_binary
    [Structure.new(1, 2, 3), Info.new('fc00::1', 1), L3.new(Info.new('fc00::1', 1)),
     L3.new(wire(L3HEX[6..]))].each do |t|
      assert_equal(Encoding::BINARY, t.value.encoding, t.class.to_s)
    end
  end

  def test_to_s_names_the_behaviour
    assert_match(/SRv6 L3 Service: SID fc00:0:1:: End\.DT4, structure 32\/16\/16\/0, transposition 16 at 48/,
                 Prefix_sid.new(wire(PSID)).to_s)
  end

  # ---- building never validates --------------------------------------

  def test_nothing_validates
    [Structure.new(255, 255, 255, 255, 24, 200),
     Info.new('fc00::', 0x7777, [32, 16, 16, 8], flags: 0xff, reserved1: 1, reserved2: 2),
     L3.new(reserved: 0xff),
     L3.new(Info.new('fc00::', 'End.DT4'), Info.new('fc00::1', 'End.DT6'))].each do |t|
      assert_nothing_raised { Prefix_sid.new(t).encode }
    end
  end

  def test_a_sub_tlv_that_is_not_a_tlv_is_refused
    assert_raise(ArgumentError) { L3.new(5) }
    assert_raise(ArgumentError) { Info.new('fc00::', 1, 'x') }
  end

  # ---- RFC 9252 section 7, in validation.rb --------------------------

  def findings(value_hex)
    Path_attribute.new(wire(attr_hex(value_hex))).errors
  end

  def assert_taw(value_hex, reason)
    f = findings(value_hex)
    assert_equal(1, f.size, f.collect(&:reason).inspect)
    assert_equal(:treat_as_withdraw, f[0].action)
    assert_equal(5, f[0].subcode)
    assert_match(reason, f[0].reason)
    assert_match(/RFC 9252 section 7/, f[0].reason)
  end

  def test_frrs_attribute_has_no_finding
    assert_equal([], findings(L3HEX))
  end

  def test_a_tlv_length_below_1
    assert_taw('050000', /length 0/)
  end

  def test_a_service_tlv_past_the_attribute
    assert_taw('050030' + L3HEX[6..], /runs past the attribute/)
  end

  def test_a_sub_tlv_past_its_tlv
    assert_taw('050004' + '00' + '01ffff', /Sub-TLV type 1 runs past/)
  end

  def test_a_sub_tlv_header_cut
    assert_taw('050003' + '00' + '01ff', /Sub-TLV header needs 3/)
  end

  def test_a_sid_information_below_21
    assert_taw('050018' + '00' + '010014' + INFO[6, 40], /length 20, less than 21/)
  end

  def test_a_sub_sub_tlv_past_its_sub_tlv
    info = '01001b' + INFO[6, 42] + '0100ff' + '201010'
    assert_taw('05001f' + '00' + info, /Sub-Sub-TLV type 1 runs past/)
  end

  def test_a_sub_sub_tlv_header_cut
    info = '010017' + INFO[6, 42] + '0100'
    assert_taw('05001b' + '00' + info, /Sub-Sub-TLV header needs 3/)
  end

  # The same for type 6.
  def test_the_l2_service_tlv_is_checked_too
    assert_taw('060000', /length 0/)
  end

  # Section 7 checks "at least one malformed SRv6 Service TLV", the
  # ignored second one included.
  def test_a_malformed_second_service_tlv
    assert_taw(L3HEX + '050004' + '00' + '01ffff', /runs past its TLV/)
  end

  # Section 7: an unknown type, and "failing any semantic validation of
  # its Value field", are not malformed. A transposition that cannot be
  # applied is the decision's business.
  def test_what_section_7_does_not_call_malformed
    assert_equal([], findings('050005' + '00' + 'c80001ff'))
    info = '01001e' + INFO[6, 42] + '010006' + '2010100018ff'
    assert_equal([], findings('050022' + '00' + info))
    assert_equal([], findings(L3.new(Info.new('fc00::', 0x7777, [32, 16, 16, 8])).encode.unpack1('H*')))
  end

  # RFC 8669's own TLVs keep its attribute discard.
  def test_rfc_8669s_tlvs_keep_attribute_discard
    f = findings('01ffff00')
    assert_equal([:attribute_discard], f.collect(&:action))
  end

  def test_a_malformed_service_tlv_raises_under_strict
    assert_raise(Malformed_attribute) do
      Path_attribute.new(wire(attr_hex('050000')), :policy => :strict)
    end
  end

  # The octets of every malformed case still read and replay.
  def test_every_malformed_case_replays
    ['050000', '050004' + '00' + '01ffff', '050003' + '00' + '01ff',
     '050018' + '00' + '010014' + INFO[6, 40]].each do |v|
      hex = attr_hex(v)
      assert_equal(hex, Path_attribute.new(wire(hex)).to_shex, v)
    end
  end

end
