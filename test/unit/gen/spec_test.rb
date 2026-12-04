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
require 'bgp/gen/spec'

# What a spec reader refuses is the whole of its job, so most of these
# are refusals. Each asserts the message names what was wrong, because a
# refusal that does not say which key is the next question a user asks.
class TestBgpGenSpec < Test::Unit::TestCase
  S = BGP::Gen::Spec

  def minimal
    { 'start' => '10.0.0.0/24', 'count' => 1 }
  end

  def refused(spec, pattern)
    e = assert_raise(BGP::Gen::SpecError) { S.read(spec) }
    assert_match(pattern, e.message)
  end

  def test_the_family_defaults_to_unicast
    assert_equal('unicast', S.read(minimal)['family'])
  end

  def test_symbol_and_string_keys_read_the_same
    a = S.read(:start => '10.0.0.0/24', :count => 3, :family => :unicast,
               :attributes => { :med => 5, :as_path => [1, 2] })
    b = S.read('start' => '10.0.0.0/24', 'count' => 3, 'family' => 'unicast',
               'attributes' => { 'med' => 5, 'as_path' => [1, 2] })
    assert_equal(b, a)
  end

  def test_a_key_given_twice_is_refused
    refused(minimal.merge(:count => 2), /'count' twice/)
  end

  def test_an_unread_key_is_absent_rather_than_nil
    assert_equal(%w[family start count attributes].sort, S.read(minimal).keys.sort)
  end

  def test_every_key_reads
    s = S.read('family' => 'unicast', 'afi' => 1, 'count' => 10, 'per_update' => 5,
               'start' => '10.0.0.0/24', 'path_id' => 0xffffffff,
               'attributes' => { 'origin' => 2, 'next_hop' => '192.0.2.1', 'as_path' => [65010, 4200000000],
                                 'med' => 0, 'local_pref' => 0xffffffff, 'communities' => '65000:1',
                                 'extended_communities' => ['route_target:65000:7'],
                                 'large_communities' => ['65000:1:1'] })
    assert_equal(%w[family afi count per_update start path_id attributes].sort, s.keys.sort)
    assert_equal(['65000:1'], s['attributes']['communities'], 'a single string is a list of one')
    assert_equal(8, s['attributes'].size)
  end

  def test_a_spec_is_a_hash
    refused([], /a spec is a Hash/)
  end

  # The example was 'prefixes' until phase 4g made that a BGP-LS key, so
  # it is a name no phase plans to read.
  def test_an_unknown_key_is_refused_and_named
    refused(minimal.merge('prefix_list' => []), /unknown key 'prefix_list'/)
  end

  # Phase 2 reads seed and group, which phase 1 refused by name.
  def test_seed_and_group_read
    s = S.read(minimal.merge('seed' => 7, 'group' => 10))
    assert_equal([7, 10], [s['seed'], s['group']])
    refused(minimal.merge('group' => 0), /group is at least 1/)
    refused(minimal.merge('seed' => '7'), /seed is an integer/)
  end

  # Phase 4a reads a label, as a value or a pattern, kept as given.
  # Which family may have one is Gen's to say, since Spec reads no family.
  def test_a_label_reads_and_is_20_bits
    assert_equal(16, S.read(minimal.merge('label' => 16))['label'])
    assert_equal({ 'step' => { 'start' => 16, 'by' => 1 } },
                 S.read(minimal.merge('label' => { 'step' => { 'start' => 16, 'by' => 1 } }))['label'])
    refused(minimal.merge('label' => 2**20), /label: 1048576 does not fit/)
    refused(minimal.merge('label' => '16'), /label/)
    assert_equal(%w[labelled vpn vpn_multicast evpn], S::FAMILY_KEYS['label'])
  end

  # Which key belongs to which family, all of it, so a key added to KEYS
  # and not here, or the reverse, is seen.
  def test_the_family_keys
    flow = %w[flow_spec flow_spec_vpn]
    rd = %w[vpn vpn_multicast flow_spec_vpn evpn bgp_ls_vpn mcast_vpn evpn_unreachability]
    un = %w[unreachability evpn_unreachability]
    evpn = %w[evpn]
    mvpn = %w[mcast_vpn]
    ls = %w[bgp_ls bgp_ls_vpn]
    assert_equal({ 'label' => %w[labelled vpn vpn_multicast evpn], 'rd' => rd, 'vrfs' => rd, 'route_target' => rd,
                   'source' => flow + evpn + mvpn, 'protocol' => flow, 'destination_port' => flow, 'rate' => flow,
                   'redirect' => flow, 'marking' => flow,
                   'route_type' => evpn + mvpn, 'ip' => evpn, 'esi' => evpn, 'ethernet_tag' => evpn + %w[evpn_unreachability],
                   'gateway' => evpn, 'mac_mobility' => evpn, 'router_mac' => evpn,
                   'pmsi_label' => evpn, 'vni' => evpn, 'originator' => evpn + mvpn, 'igmp_flags' => evpn,
                   'max_response_time' => evpn, 'leaf' => evpn + mvpn, 'es_import' => evpn, 'esi_label' => evpn,
                   'source_as' => mvpn, 'origin_as' => %w[rt_constrain], 'prefix_length' => %w[rt_constrain],
                   'default' => %w[rt_constrain],
                   'topology' => ls, 'columns' => ls, 'protocol_id' => ls, 'identifier' => ls,
                   'autonomous_system' => ls, 'prefixes' => ls, 'prefix_start' => ls,
                   'node_name' => ls, 'igp_metric' => ls, 'admin_group' => ls,
                   'max_bandwidth' => ls, 'srlg' => ls, 'prefix_metric' => ls,
                   'reporters' => un, 'reporter' => un, 'reporter_as' => un, 'reason' => un,
                   'timestamp' => un, 'srv6' => %w[vpn evpn] }, S::FAMILY_KEYS)
    assert_equal([], S::FAMILY_KEYS.keys - S::KEYS)
  end

  # Phase 4c. Each flow spec key reads as a value or a pattern and is
  # refused past what its field holds; source is a prefix and redirect is
  # ADMIN:N, which does not step per VRF.
  def test_the_flow_spec_keys_read
    s = S.read(minimal.merge('protocol' => 6, 'destination_port' => { 'cycle' => [80, 443] },
                             'source' => '192.0.2.0/24', 'rate' => 125_000, 'marking' => 46,
                             'redirect' => '65000:4294967295', 'vrfs' => 2))
    assert_equal([6, { 'cycle' => [80, 443] }, '192.0.2.0/24', 125_000, 46, '65000:4294967295'],
                 s.values_at('protocol', 'destination_port', 'source', 'rate', 'marking', 'redirect'))
    { 'protocol' => 256, 'destination_port' => 65_536, 'marking' => 64, 'rate' => 2**32 }.each do |k, v|
      refused(minimal.merge(k => v), /#{k}: #{v} does not fit/)
    end
    refused(minimal.merge('source' => 'here'), /source "here" is not a prefix/)
    refused(minimal.merge('source' => 1), /source is a string/)
    refused(minimal.merge('redirect' => '65000'), /redirect "65000" is not ADMIN:N/)
  end

  # Phase 4d. The EVPN keys: route_type an octet, the three integers
  # values or patterns up to what their fields hold, ip and gateway
  # addresses, and the ESI and router MAC that many octets of hex.
  def test_the_evpn_keys_read
    s = S.read(minimal.merge('route_type' => 5, 'ethernet_tag' => { 'cycle' => [1, 2] }, 'mac_mobility' => 2**32 - 1,
                             'pmsi_label' => 2**20 - 1, 'ip' => '2001:db8::1', 'gateway' => '10.0.0.1',
                             'esi' => '0102030405060708090a', 'router_mac' => '00:00:5e:00:53:01'))
    assert_equal([5, { 'cycle' => [1, 2] }, 2**32 - 1, 2**20 - 1, '2001:db8::1', '10.0.0.1',
                   '0102030405060708090a', '00:00:5e:00:53:01'],
                 s.values_at('route_type', 'ethernet_tag', 'mac_mobility', 'pmsi_label', 'ip', 'gateway',
                             'esi', 'router_mac'))
    refused(minimal.merge('route_type' => 256), /route_type 256 does not fit/)
    refused(minimal.merge('route_type' => '2'), /route_type is an integer/)
    { 'ethernet_tag' => 2**32, 'mac_mobility' => 2**32, 'pmsi_label' => 2**20 }.each do |k, v|
      refused(minimal.merge(k => v), /#{k}: #{v} does not fit/)
    end
    refused(minimal.merge('gateway' => 'gw'), /gateway "gw" is not an address/)
    refused(minimal.merge('esi' => '01' * 9), /esi "#{'01' * 9}" is 10 octets of hex/)
    refused(minimal.merge('esi' => 'zz' * 10), /is 10 octets of hex/)
    refused(minimal.merge('router_mac' => '00:00:5e:00:53'), /router_mac "00:00:5e:00:53" is 6 octets/)
    # Phase 4d2's keys.
    s = S.read(minimal.merge('originator' => '192.0.2.1', 'leaf' => '2001:db8::9', 'igmp_flags' => %w[v1 ie],
                             'max_response_time' => 255, 'es_import' => true, 'esi_label' => { 'cycle' => [1, 2] }))
    assert_equal(['192.0.2.1', '2001:db8::9', %w[v1 ie], 255, true, { 'cycle' => [1, 2] }],
                 s.values_at('originator', 'leaf', 'igmp_flags', 'max_response_time', 'es_import', 'esi_label'))
    assert_equal(%w[v2], S.read(minimal.merge('igmp_flags' => [:v2]))['igmp_flags'], 'a Symbol reads as its name')
    refused(minimal.merge('leaf' => 'x'), /leaf "x" is not an address/)
    refused(minimal.merge('igmp_flags' => 'v2'), /igmp_flags is a list/)
    refused(minimal.merge('max_response_time' => -1), /max_response_time is at least 0/)
    refused(minimal.merge('esi_label' => 2**20), /esi_label: 1048576 does not fit/)
  end

  # Phase 4e. The RT-constrain keys: an origin AS of 4 octets, a prefix
  # length of one, and a default that is a JSON boolean and nothing else.
  def test_the_rt_constrain_keys_read
    s = S.read(minimal.merge('origin_as' => { 'step' => { 'start' => 1, 'by' => 1 } }, 'prefix_length' => 64,
                             'default' => false))
    assert_equal([{ 'step' => { 'start' => 1, 'by' => 1 } }, 64, false],
                 s.values_at('origin_as', 'prefix_length', 'default'))
    refused(minimal.merge('origin_as' => 2**32), /origin_as: 4294967296 does not fit/)
    refused(minimal.merge('prefix_length' => -1), /prefix_length is at least 0/)
    refused(minimal.merge('default' => 1), /default is true or false, not 1/)
  end

  # Phase 4g. The BGP-LS keys: the BGP-LS Attribute values are patterns,
  # each refused past its field (RFC 9552 sections 5.3.2.4 and 5.3.3.4,
  # RFC 5305 section 3.1), and the topology keys are plain values.
  def test_the_bgp_ls_keys_read
    s = S.read(minimal.merge('topology' => 'grid', 'columns' => 4, 'protocol_id' => 2,
                             'identifier' => 2**64 - 1, 'autonomous_system' => 2**32 - 1,
                             'prefixes' => 2, 'prefix_start' => '10.0.0.0/24', 'node_name' => 'r',
                             'igp_metric' => { 'cycle' => [1, 2**24 - 1] }, 'admin_group' => 1,
                             'max_bandwidth' => 2**32 - 1, 'srlg' => 7, 'prefix_metric' => 0))
    assert_equal(['grid', 4, 2, 2**64 - 1, 2**32 - 1, 2, '10.0.0.0/24', 'r', { 'cycle' => [1, 2**24 - 1] }],
                 s.values_at('topology', 'columns', 'protocol_id', 'identifier', 'autonomous_system',
                             'prefixes', 'prefix_start', 'node_name', 'igp_metric'))
    { 'igp_metric' => 2**24, 'admin_group' => 2**32, 'max_bandwidth' => 2**32, 'srlg' => 2**32,
      'prefix_metric' => 2**32 }.each do |k, v|
      refused(minimal.merge(k => v), /#{k}: #{v} does not fit/)
    end
    refused(minimal.merge('topology' => 'star'), /topology is ring or grid, not "star"/)
    refused(minimal.merge('columns' => 0), /columns is at least 1/)
    refused(minimal.merge('protocol_id' => 256), /protocol_id 256 does not fit/)
    refused(minimal.merge('prefixes' => -1), /prefixes is at least 0/)
    refused(minimal.merge('node_name' => 1), /node_name is a string/)
  end

    # Phase 4b. An RD and a route target read as ADMIN:N, and the
  # administrator says the type, RFC 4364 section 4.2. The check that a
  # stepped number fits runs here, once vrfs is known.
  def test_an_rd_a_route_target_and_vrfs_read
    s = S.read(minimal.merge('rd' => '65000:1', 'route_target' => '192.0.2.1:9', 'vrfs' => 3))
    assert_equal(['65000:1', '192.0.2.1:9', 3], s.values_at('rd', 'route_target', 'vrfs'))
    assert_equal([0, 1, 2], %w[65000:1 192.0.2.1:1 4200000000:1].collect { |t| S.distinguisher(t, 'rd').type })
    assert_equal([65000, 3], S.distinguisher('65000:1', 'rd').at(2))
    assert_equal('192.0.2.1:3', S.distinguisher('192.0.2.1:1', 'rd').text(2))
    refused(minimal.merge('vrfs' => 0), /vrfs is at least 1/)
    refused(minimal.merge('rd' => '192.0.2.1:65535', 'vrfs' => 2), /steps to 65536 by VRF 2/)
    refused(minimal.merge('route_target' => '65000'), /not ADMIN:N/)
    assert_nothing_raised { S.read(minimal.merge('rd' => '65000:4294967294', 'vrfs' => 2)) }
    refused(minimal.merge('rd' => '65000:4294967295', 'vrfs' => 2), /past the 4294967295/)
  end

  def test_start_and_count_are_required
    refused({ 'count' => 1 }, /start is required/)
    refused({ 'start' => '10.0.0.0/8' }, /count is required/)
  end

  def test_a_value_of_the_wrong_type_is_refused
    refused(minimal.merge('count' => '10'), /count is an integer/)
    refused(minimal.merge('start' => 10), /start is a string/)
    refused(minimal.merge('family' => 1), /family is a name/)
    refused(minimal.merge('attributes' => []), /attributes is a Hash/)
    refused(minimal.merge('attributes' => { 'med' => 1.5 }), /attributes.med: 1.5 is not an integer/)
    refused(minimal.merge('attributes' => { 'as_path' => 65010 }), /attributes.as_path: an AS_PATH is a list/)
    refused(minimal.merge('attributes' => { 'as_path' => ['65010'] }), /"65010" is not an AS number/)
    refused(minimal.merge('attributes' => { 'communities' => [1] }), /attributes.communities: a list of strings/)
    refused(minimal.merge('attributes' => { 'next_hop' => 'gw' }), /attributes.next_hop: "gw" is not an address/)
  end

  def test_a_count_or_per_update_below_one_is_refused
    refused(minimal.merge('count' => 0), /count is at least 1/)
    refused(minimal.merge('per_update' => 0), /per_update is at least 1/)
  end

  # Conventions: a constructor may refuse what a field cannot hold, since
  # packing it would send a different value.
  def test_a_number_too_large_for_its_field_is_refused
    refused(minimal.merge('path_id' => 2**32), /path_id: 4294967296 does not fit/)
    refused(minimal.merge('attributes' => { 'origin' => 256 }), /origin: 256 does not fit/)
    refused(minimal.merge('attributes' => { 'med' => 2**32 }), /med: .* does not fit/)
    refused(minimal.merge('attributes' => { 'as_path' => [2**32] }), /4294967296 is not an AS number/)
    refused(minimal.merge('seed' => 1, 'attributes' => { 'med' => { 'cycle' => [1, 2**32] } }),
            /med: 4294967296 does not fit/)
  end

  def test_an_unknown_attribute_is_refused_and_named
    refused(minimal.merge('attributes' => { 'weight' => 1 }), /unknown attribute 'weight'/)
  end

  # A pattern stays a Hash with String keys in what read answers, so a
  # spec that went through read reads again as itself.
  def test_a_pattern_is_kept_as_its_hash
    s = S.read(minimal.merge(:seed => 1, :attributes => { :med => { :step => { :start => 1, :by => 2 } } }))
    assert_equal({ 'step' => { 'start' => 1, 'by' => 2 } }, s['attributes']['med'])
    assert_equal(s, S.read(s))
  end

  # A pattern bgp4r cannot read is refused when the spec is, and not
  # when a generator first asks for a value.
  def test_a_bad_pattern_is_refused_with_the_spec
    refused(minimal.merge('attributes' => { 'med' => { 'zigzag' => [1] } }), /unknown pattern 'zigzag'/)
    refused(minimal.merge('attributes' => { 'med' => { 'random' => { 'min' => 1, 'max' => 2 } } }),
            /needs the spec's seed/)
  end

  # Nothing validates: these are no RFC's idea of a route and all read.
  def test_nothing_validates
    s = S.read('start' => '10.0.0.0/24', 'count' => 1,
               'attributes' => { 'origin' => 255, 'as_path' => [0, 23456],
                                 'next_hop' => '0.0.0.0', 'communities' => [] })
    assert_equal(255, s['attributes']['origin'])
    assert_equal([0, 23456], s['attributes']['as_path'])
  end

  def test_reading_does_not_change_the_callers_spec
    spec = { :start => '10.0.0.0/24', :count => 1, :attributes => { :as_path => [1] } }
    copy = Marshal.load(Marshal.dump(spec))
    S.read(spec)[ 'attributes']['as_path'] << 2
    assert_equal(copy, spec)
  end
end
