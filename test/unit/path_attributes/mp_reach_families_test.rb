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

# Mp_reach::FAMILIES: every example is built the way bgp4r-sim builds
# an `mp_reach` it is given, and survives encode, parse and encode.

require 'bgp4r'
require 'bgp/sim/injector'
require 'json'
require 'test/unit'

class Mp_reach_families_Test < Test::Unit::TestCase

  FAMILIES = BGP::Mp_reach::FAMILIES

  # What bgp4r-sim does with the JSON body of an announce: parse it,
  # turn the keys into Symbols, and hand it to the constructor.
  def from_json(example, klass = BGP::Mp_reach)
    klass.new(BGP::Sim::Injector.symbolize(JSON.parse(JSON.generate(example))))
  end

  def test_every_example_builds_and_survives_encode_parse_encode
    FAMILIES.each do |f|
      mpr = from_json(f[:example])
      assert_equal([f[:afi], f[:safi]], [mpr.afi, mpr.safi], f[:name])
      octets = mpr.encode
      back = BGP::Attr.factory(octets.dup.force_encoding(Encoding::BINARY))
      assert_instance_of(BGP::Mp_reach, back, "#{f[:name]} parses back as itself, not a Raw")
      assert_equal(octets.unpack1('H*'), back.encode.unpack1('H*'), f[:name])
      assert_equal(f[:example]['nlris'].size, back.nlris.size, f[:name])
    end
  end

  # `mp_unreach` takes the same form without the next hop.
  def test_every_example_withdraws_without_its_next_hop
    FAMILIES.each do |f|
      mpu = from_json(f[:example].reject { |k, _| k == 'nexthop' }, BGP::Mp_unreach)
      back = BGP::Attr.factory(mpu.encode.dup.force_encoding(Encoding::BINARY))
      assert_instance_of(BGP::Mp_unreach, back, f[:name])
      assert_equal(mpu.encode.unpack1('H*'), back.encode.unpack1('H*'), f[:name])
    end
  end

  # The example's afi and safi are the entry's, so the table cannot say
  # one family and show another.
  def test_each_entry_names_its_own_family_once
    FAMILIES.each do |f|
      assert_equal([f[:afi], f[:safi]], f[:example].values_at('afi', 'safi'), f[:name])
      assert_match(/\A[a-z0-9_]+\z/, f[:name])
      assert_match(/\A(RFC \d+|draft-[a-z0-9-]+) section \d+(\.\d+)*\z/, f[:rfc], f[:name])
      refute_empty(f[:description], f[:name])
    end
    assert_equal(FAMILIES.size, FAMILIES.collect { |f| f[:name] }.uniq.size)
    assert_equal(FAMILIES.size, FAMILIES.collect { |f| [f[:afi], f[:safi]] }.uniq.size)
  end

  # Every SAFI arm of MpReachCommon#set has an entry. A family wired in
  # later without an example fails here.
  def test_every_safi_the_constructor_builds_has_an_entry
    safis = File.read(File.expand_path('../../../bgp/path_attributes/mp_reach.rb', __dir__))
                .then { |s| s[/def set\(h\).*?\n      else\n        raise "SAFI/m] }
                .scan(/^      when (.+)$/).flatten
                .flat_map { |w| w.split(',') }
                .collect { |w| w.strip.then { |c| c =~ /\A\d+\z/ ? c.to_i : Object.const_get(c) } }
    assert_equal(safis.sort, FAMILIES.collect { |f| f[:safi] }.uniq.sort)
  end

  # JSON gives Strings where Ruby code writes Symbols, and the flow spec
  # operators read either.
  def test_a_flow_spec_operator_written_as_a_string_is_the_symbol
    f = FAMILIES.find { |e| e[:name] == 'flow_spec_ipv4' }
    sym = BGP::Mp_reach.new(:afi => 1, :safi => 133,
                            :nlris => [{ :destination_prefix => '203.0.113.0/24',
                                         :ip_protocol => [[:eq, 6]] }])
    assert_equal(sym.to_shex, from_json(f[:example]).to_shex)
  end

end
