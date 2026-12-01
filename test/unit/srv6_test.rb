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
require 'bgp/srv6'

# BGP::Srv6, the behaviour registry and RFC 9252's transposition.
class TestBgpSrv6 < Test::Unit::TestCase

  Srv6 = BGP::Srv6

  # Rows read in RFC 8986 section 10.2.2 and RFC 9800 section 12.1.
  def test_the_registry_names_the_rfc_rows
    { 1 => 'End', 5 => 'End.X', 9 => 'End.T', 16 => 'End.DX6', 17 => 'End.DX4',
      18 => 'End.DT6', 19 => 'End.DT4', 20 => 'End.DT46', 24 => 'End.DT2M',
      43 => 'End with NEXT-CSID', 120 => 'End.DT46 with REPLACE-CSID',
      65535 => 'Opaque' }.each do |n, name|
      assert_equal(name, Srv6.behavior_name(n), "behaviour #{n}")
    end
    assert_equal(0xffff, Srv6::OPAQUE)
  end

  def test_unassigned_and_reserved_rows_have_no_name
    [0, 13, 25, 26, 40, 32768, 34816].each do |n|
      assert_nil(Srv6.behavior_name(n), "behaviour #{n}")
    end
  end

  def test_a_behaviour_from_its_name_or_its_number
    assert_equal(20, Srv6.behavior('End.DT46'))
    assert_equal(20, Srv6.behavior(:'End.DT46'))
    assert_equal(0x7777, Srv6.behavior(0x7777))
    assert_equal('End.DT4', Srv6.behavior_key(19))
    assert_equal(0x7777, Srv6.behavior_key(0x7777))
  end

  # A name nobody registered has no number to write: the one refusal.
  def test_an_unregistered_name_is_refused
    e = assert_raise(ArgumentError) { Srv6.behavior('End.DT99') }
    assert_match(/End\.DT99/, e.message)
  end

  # Measured on FRR 10.7.1 (docs/design/srv6-services.md): SID
  # fc00:0:1:1::, function 16 bits at offset 48, sent as fc00:0:1:: with
  # Label Value 16, and Label Value 16 read back as function 1.
  def test_frr_10_7_1s_transposition
    assert_equal(['fc00:0:1::', 16], Srv6.transpose('fc00:0:1:1::', 48, 16))
    assert_equal('fc00:0:1:1::', Srv6.compose('fc00:0:1::', 48, 16, 16))
    assert_equal(['fc00:0:1::', 32], Srv6.transpose('fc00:0:1:2::', 48, 16))
  end

  # RFC 9252 section 3.2.1's second example: "for an SRv6 SID for which
  # the FL is 24 bits and only the lower order 20 bits are transposed
  # ... the transposition offset is set to 68 and the transposition
  # length is set to 20." Locator 2001:db8::/64, function 0xabcdef.
  def test_rfc_9252s_68_and_20_example
    zeroed, value = Srv6.transpose('2001:db8::abcd:ef00:0:0', 68, 20)
    assert_equal(IPAddr.new('2001:db8::a000:0:0:0'), IPAddr.new(zeroed))
    assert_equal(0xbcdef, value)
    assert_equal(IPAddr.new('2001:db8::abcd:ef00:0:0'), IPAddr.new(Srv6.compose(zeroed, 68, 20, value)))
  end

  # Its first: block and node 64, function 16, all of it transposed.
  def test_rfc_9252s_64_and_16_example
    assert_equal(['2001:db8::', 0x12340], Srv6.transpose('2001:db8::1234:0:0:0', 64, 16))
  end

  # EVPN's 24-bit fields (section 3.2.1: "the size is 24 bits in
  # [RFC7432]"): the bits fill the field.
  def test_a_24_bit_field
    assert_equal(['2001:db8::', 0xabcdef], Srv6.transpose('2001:db8::abcd:ef00:0:0', 64, 24, width: 24))
  end

  def test_compose_undoes_transpose
    r = Random.new(9252)
    200.times do
      sid = IPAddr.new(r.rand(1 << 128), Socket::AF_INET6).to_s
      len = r.rand(1..20)
      off = r.rand(0..(128 - len))
      zeroed, value = Srv6.transpose(sid, off, len)
      assert_equal(IPAddr.new(sid), IPAddr.new(Srv6.compose(zeroed, off, len, value)),
                   "#{sid} at #{off} for #{len}")
      assert_operator(value, :<, 1 << 20)
    end
  end

  # Building never validates: a length wider than the field and an
  # offset past the SID answer rather than raise.
  def test_nothing_validates
    assert_nothing_raised { Srv6.transpose('fc00::1', 48, 24) }
    assert_nothing_raised { Srv6.transpose('fc00::1', 120, 16) }
    assert_nothing_raised { Srv6.compose('fc00::', 120, 16, 0xfffff) }
  end

end
