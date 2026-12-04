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
require 'bgp/gen'

# BGP::Gen as a whole: which family it dispatches to, and the properties
# docs/route-generation.md section 10 says every generator owes, run
# over many random specs. A failure prints the spec, so it can be
# replayed as it is.
class TestBgpGen < Test::Unit::TestCase

  # A peer that negotiated add-path both ways reads a Path Identifier
  # before every prefix (RFC 7911 section 3); one that did not reads
  # none. Both strict, so a protocol error raises rather than being kept.
  class AddPath < BGP::Update::Info
    def initialize ; super(true, :strict) ; end
    def recv_inet_unicast? ; true ; end
    def path_id?(*) ; true ; end
  end
  PLAIN = BGP::Update::Info.new(true, :strict)
  AS2 = BGP::Update::Info.new(false)
  AS4 = BGP::Update::Info.new(true)

  # GEN_SEEDS=500 runs a longer sweep. The default keeps the unit suite
  # quick, since every message is parsed several times over. It is five
  # feeds per family, which the corpus deals out in turn, so a family
  # added to FAMILIES needs five more. It was three until phase 4e: with
  # nine families, 27 and 36 seeds each left a flow spec key the corpus
  # test asks for undrawn, since the families moved to other seeds.
  # Phase 4g's two families made it 55, and 4f's one 60.
  # The two Unreachability families made it 70.
  SEEDS = Integer(ENV.fetch('GEN_SEEDS', 70))

  def test_the_generators_are_the_ones_built
    assert_equal(%w[unicast multicast labelled vpn vpn_multicast flow_spec flow_spec_vpn evpn rt_constrain
                    mcast_vpn bgp_ls bgp_ls_vpn unreachability evpn_unreachability], BGP::Gen::GENERATORS.keys)
    assert_equal(BGP::Gen::Unreachability_routes, BGP::Gen::GENERATORS['unreachability'])
    assert_equal(BGP::Gen::Evpn_unreachability_routes, BGP::Gen::GENERATORS['evpn_unreachability'])
    assert_equal(BGP::Gen::Mcast_vpn_routes, BGP::Gen::GENERATORS['mcast_vpn'])
    assert_equal(BGP::Gen::Link_state_routes, BGP::Gen::GENERATORS['bgp_ls'])
    assert_equal(BGP::Gen::Link_state_vpn_routes, BGP::Gen::GENERATORS['bgp_ls_vpn'])
    assert_equal(BGP::Gen::Rt_constrain_routes, BGP::Gen::GENERATORS['rt_constrain'])
    assert_equal(BGP::Gen::Evpn_routes, BGP::Gen::GENERATORS['evpn'])
    assert_equal(BGP::Gen::Flow_rules, BGP::Gen::GENERATORS['flow_spec'])
    assert_equal(BGP::Gen::Flow_rules_vpn, BGP::Gen::GENERATORS['flow_spec_vpn'])
    assert_equal(BGP::Gen::Unicast, BGP::Gen::GENERATORS['unicast'])
    assert_equal(BGP::Gen::Multicast, BGP::Gen::GENERATORS['multicast'])
    assert_equal(BGP::Gen::Labelled, BGP::Gen::GENERATORS['labelled'])
    assert_equal(BGP::Gen::Vpn, BGP::Gen::GENERATORS['vpn'])
    assert_equal(BGP::Gen::Vpn_multicast, BGP::Gen::GENERATORS['vpn_multicast'])
  end

  # A family key given to a family that has no such field is refused by
  # name, so a label on a unicast spec is not dropped in silence.
  def test_a_family_key_on_another_family_is_refused
    %w[unicast multicast].each do |family|
      e = assert_raise(BGP::Gen::SpecError) do
        BGP::Gen.new('family' => family, 'start' => '10.0.0.0/8', 'count' => 1, 'label' => 16)
      end
      assert_match(/'label' is for labelled, vpn, vpn_multicast, evpn and not for '#{family}'/, e.message)
    end
  end

  # The names are Specimen's, so the library has one vocabulary, and a
  # family bgp4r can build but not yet generate says so.
  def test_a_family_with_no_generator_yet_is_refused_as_such
    names = BGP::Specimen.families.collect { |n, _, _| n.to_s }
    (names - BGP::Gen::GENERATORS.keys).each do |name|
      e = assert_raise(BGP::Gen::SpecError) { BGP::Gen.new('family' => name, 'start' => '10.0.0.0/8', 'count' => 1) }
      assert_match(/family '#{name}' has no generator yet/, e.message)
    end
    assert_include(names, 'unicast', 'and the one there is, is a Specimen name')
  end

  def test_an_unknown_family_is_refused_with_the_list
    e = assert_raise(BGP::Gen::SpecError) { BGP::Gen.new('family' => 'ipv4', 'start' => '10.0.0.0/8', 'count' => 1) }
    assert_match(/unknown family 'ipv4'; the families are unicast, multicast/, e.message)
  end

  def test_the_spec_is_kept_as_read
    g = BGP::Gen.new(:start => '10.0.0.0/8', :count => 1)
    assert_equal({ 'family' => 'unicast', 'start' => '10.0.0.0/8', 'count' => 1, 'attributes' => {} }, g.spec)
    assert_equal('unicast', g.family)
    assert_equal(1, g.afi)
  end

  def test_the_same_spec_gives_the_same_octets
    spec = random_spec(Random.new(3))
    a = BGP::Gen.new(spec).updates.collect { |u| u.encode(AS4) }
    b = BGP::Gen.new(spec).updates.collect { |u| u.encode(AS4) }
    assert_equal(a, b)
  end

  # A random spec of the kinds phase 1 reads. Always valid, since the
  # point is that valid input gives valid traffic; whether invalid input
  # reaches the wire is each class's own test_nothing_validates.
  #
  # `n` deals EVPN's route types out in turn, as the corpus deals the
  # families, so each is in the corpus.
  def random_spec(r, family = nil, n = nil)
    v6 = r.rand(2) == 1
    mlen = v6 ? r.rand(16..128) : r.rand(8..32)
    start = v6 ? "2001:db8::/#{mlen}" : "10.0.0.0/#{mlen}"
    # How many prefixes fit before leaving 10.0.0.0/8 or 2001::/16.
    room = v6 ? 2**(mlen - 16) : 2**(mlen - 8)
    nh = v6 ? '2001:db8::1' : '192.0.2.1'
    a = { 'origin' => r.rand(3), 'next_hop' => nh,
          'as_path' => Array.new(r.rand(0..6)) { r.rand(1..2**32 - 1) } }
    a['med'] = r.rand(2**32) if r.rand(2) == 1
    a['local_pref'] = r.rand(2**32) if r.rand(2) == 1
    a['communities'] = Array.new(r.rand(1..40)) { "#{r.rand(65536)}:#{r.rand(65536)}" } if r.rand(2) == 1
    a['large_communities'] = Array.new(r.rand(1..20)) { "#{r.rand(2**32)}:1:#{r.rand(9)}" } if r.rand(2) == 1
    a['extended_communities'] = ["route_target:#{r.rand(65536)}:#{r.rand(2**32)}"] if r.rand(2) == 1
    # Phase 2: about half the specs vary something, each kind of pattern
    # on the value it suits.
    patterns = {
      'med' => { 'cycle' => [r.rand(100), r.rand(100), r.rand(100)] },
      'local_pref' => { 'step' => { 'start' => 100, 'by' => r.rand(1..50), 'wrap' => 400 } },
      'origin' => { 'every' => { 'n' => r.rand(1..5), 'values' => [0, 1, 2] } },
      'next_hop' => { 'random' => v6 ? { 'min' => '2001:db8::1', 'max' => '2001:db8::ff' } :
                                       { 'min' => '192.0.2.1', 'max' => '192.0.2.254' } },
      'as_path' => (r.rand(2) == 1 ?
        { 'prepend' => { 'as' => 65010, 'count' => { 'random' => { 'min' => 0, 'max' => 5 } }, 'path' => [65020] } } :
        { 'length' => { 'count' => { 'cycle' => [1, 3] }, 'min' => 64512, 'max' => 65534 } }),
      'communities' => { 'count' => { 'base' => '65000:1', 'n' => { 'cycle' => [0, 2, 30] } } },
    }
    patterns.each { |k, v| a[k] = v if r.rand(3) == 0 }
    # Drawn even when given, so the draws after it are the same either way.
    pick = FAMILIES[r.rand(FAMILIES.size)]
    family ||= pick
    # RFC 8955 section 4: a flow spec rule has no next hop.
    a.delete('next_hop') if FLOW.include?(family)
    s = { 'family' => family, 'start' => start, 'count' => r.rand(1..[room, 300].min), 'attributes' => a }
    s['per_update'] = r.rand(1..300) if r.rand(2) == 1
    # No Path Identifier on a flow spec or an EVPN feed: validation.rb
    # walks those NLRIs without knowing add-path was negotiated, so it
    # misreads the four octets in front and the strict read below
    # raises. That is a gap in the receive checks and not in the
    # generator; flow_rules_test.rb and evpn_routes_test.rb each send
    # one and read it back leniently.
    case NO_PATH_ID.include?(family) ? 0 : r.rand(3)
    when 1 then s['path_id'] = r.rand(2**32)
    when 2 then s['path_id'] = { 'step' => { 'start' => r.rand(1000), 'by' => 1 } }
    end
    s['group'] = r.rand(1..20) if r.rand(2) == 1
    if LABELLED.include?(family)
      s['label'] = r.rand(2) == 1 ? r.rand(2**20) :
        { 'step' => { 'start' => r.rand(16..1000), 'by' => r.rand(1..9), 'wrap' => 2**20 - 1 } }
    end
    # Phase 4b: the same range in up to four VRFs, under an RD of each of
    # RFC 4364 section 4.2's three types, and sometimes a route target.
    # Phase 4c: the match components and actions, each sometimes.
    if FLOW.include?(family)
      s['protocol'] = [r.rand(256), { 'cycle' => [6, 17] }][r.rand(2)] if r.rand(2) == 1
      s['destination_port'] = [r.rand(65536), { 'step' => { 'start' => r.rand(1000), 'by' => r.rand(1..300),
                                                           'wrap' => 65535 } }][r.rand(2)] if r.rand(2) == 1
      s['source'] = v6 ? '2001:db8:ffff::/48' : '192.0.2.0/24' if r.rand(2) == 1
      s['rate'] = [r.rand(2**24), { 'cycle' => [0, 1000, 125_000] }][r.rand(2)] if r.rand(2) == 1
      s['marking'] = { 'every' => { 'n' => r.rand(1..5), 'values' => [0, 10, 46] } } if r.rand(2) == 1
      s['redirect'] = "65000:#{r.rand(100)}" if r.rand(3) == 0
    end
    evpn(r, s, v6, n) if family == 'evpn'
    mcast_vpn(r, s, v6, n) if family == 'mcast_vpn'
    rt_constrain(r, s) if family == 'rt_constrain'
    link_state(r, s, v6) if LS.include?(family)
    unreachability(r, s, family) if UNREACH.include?(family)
    if RD.include?(family)
      admin = [r.rand(65536), "192.0.2.#{r.rand(1..254)}", r.rand(65536..2**32 - 1)][r.rand(3)]
      s['rd'] = "#{admin}:#{r.rand(1000)}"
      s['vrfs'] = r.rand(1..4) if r.rand(2) == 1
      s['route_target'] = "#{admin}:#{r.rand(1000)}" if r.rand(2) == 1
    end
    s['seed'] = r.rand(2**31)
    s
  end

  # Phase 4d: one of the three route types, each with the keys it takes,
  # sometimes. An ESI and a gateway are never both given on route type
  # 5, since RFC 9136 section 3.2 makes that a route to withdraw and the
  # strict read below would refuse it.
  def evpn(r, s, v6, n)
    type = EVPN_TYPES[(n || r.rand(EVPN_TYPES.size)) % EVPN_TYPES.size]
    s['route_type'] = type
    s['label'] = [r.rand(2**20), { 'cycle' => [16, 2**20 - 1] }][r.rand(2)] if [1, 2, 5].include?(type)
    s['ethernet_tag'] = [r.rand(2**32), { 'step' => { 'start' => 0, 'by' => 1 } }][r.rand(2)] if r.rand(2) == 1 && ![4, 11].include?(type)
    s['originator'] = v6 ? '2001:db8::7' : '192.0.2.7' if [4, 6, 7, 8, 10, 11].include?(type)
    case type
    when 1, 4
      s['start'] = format('00:00:00:00:00:%02x:%02x:%02x:00:00', r.rand(256), r.rand(256), r.rand(256))
      s['esi_label'] = [r.rand(2**20), { 'cycle' => [16, 17] }][r.rand(2)] if type == 1 && r.rand(2) == 1
      s['es_import'] = true if type == 4 && r.rand(2) == 1
    when 6, 7, 8, 10, 11
      s['start'] = v6 ? format('ff0e::%x:0', r.rand(65536)) : "239.#{r.rand(256)}.#{r.rand(256)}.0"
      s['source'] = v6 ? '2001:db8::9' : '10.0.0.9' if r.rand(2) == 1
      s['igmp_flags'] = [%w[v2], %w[v3 ie], %w[v1 v2 v3]][r.rand(3)] if type <= 8 && r.rand(2) == 1
      s['esi'] = '00:00:00:00:00:00:00:00:00:07' if [7, 8].include?(type) && r.rand(2) == 1
      s['max_response_time'] = r.rand(256) if type == 8 && r.rand(2) == 1
      s['leaf'] = '192.0.2.99' if type == 11
    when 9
      s['start'] = format('%012x0000', r.rand(2**48))
    end
    case type
    when 2
      s['start'] = format('02:00:00:%02x:%02x:00', r.rand(256), r.rand(256))
      s['ip'] = v6 ? '2001:db8::1' : '10.0.0.1' if r.rand(2) == 1
      s['esi'] = '01:02:03:04:05:06:07:08:09:0a' if r.rand(2) == 1
      s['mac_mobility'] = { 'every' => { 'n' => r.rand(1..5), 'values' => [0, 1, 2**32 - 1] } } if r.rand(2) == 1
    when 3
      s['start'] = v6 ? '2001:db8::1' : '10.0.0.1'
      s['pmsi_label'] = r.rand(2**20) if r.rand(3) == 0
    when 5
      case r.rand(3)
      when 1 then s['esi'] = '00:00:00:00:00:00:00:00:00:07'
      when 2 then s['gateway'] = v6 ? '2001:db8::fe' : '192.0.2.254'
      end
    end
    s['router_mac'] = '00:00:5e:00:53:01' if [2, 5].include?(type) && r.rand(2) == 1
  end

  # Phase 4f: one of the seven route types, dealt in turn as EVPN's are,
  # each with the keys it cannot do without and a source sometimes. The
  # AFI of a type with a group is the group's.
  def mcast_vpn(r, s, v6, n)
    type = MVPN_TYPES[(n || r.rand(MVPN_TYPES.size)) % MVPN_TYPES.size]
    s['route_type'] = type
    case type
    when 1
      s['start'] = v6 ? '2001:db8::1' : "10.#{r.rand(256)}.0.1"
      s['afi'] = 2 if r.rand(2) == 1
    when 2
      s['start'] = r.rand(2**31).to_s
      s['afi'] = 2 if r.rand(2) == 1
    else
      s['start'] = v6 ? format('ff0e::%x:0', r.rand(65536)) : "239.#{r.rand(256)}.#{r.rand(256)}.0"
      s['source'] = v6 ? '2001:db8::9' : '10.0.0.9' if r.rand(2) == 1
      s['originator'] = '192.0.2.7' if [3, 4].include?(type)
      s['leaf'] = '192.0.2.99' if type == 4
      s['source_as'] = r.rand(2**32) if [6, 7].include?(type)
    end
  end

  # Phase 4e: a range of route targets in one of the three layouts, an
  # origin AS, and sometimes the default in front. The prefix length is
  # left at 96, since a shorter one sends one route several times over,
  # which test_withdrawals_cover_exactly_what_was_announced counts.
  def rt_constrain(r, s)
    admin = [r.rand(65536), "192.0.2.#{r.rand(1..254)}", r.rand(65536..2**32 - 1)][r.rand(3)]
    s['start'] = "#{admin}:#{r.rand(1000)}"
    s['origin_as'] = [r.rand(2**32), { 'step' => { 'start' => 64512, 'by' => 1 } }][r.rand(2)]
    s['default'] = true if r.rand(3) == 0
    s['prefix_length'] = 96 if r.rand(4) == 0
  end

  # docs/design/unreachability.md pull request 4: reporters, their AS,
  # reason and timestamp, each sometimes a pattern. EVPN holds three
  # reporters with a timestamp at most in an IPv6 route of 255 octets'
  # room, so it draws fewer.
  def unreachability(r, s, family)
    s['reporters'] = r.rand(1..(family == 'evpn_unreachability' ? 3 : 8))
    s['reporter'] = "198.51.100.#{r.rand(1..200)}" if r.rand(2) == 1
    s['reporter_as'] = [r.rand(2**32), { 'step' => { 'start' => 64_512, 'by' => 1 } }][r.rand(2)] if r.rand(2) == 1
    s['reason'] = [r.rand(65_536), { 'cycle' => [0, 3, 9] }][r.rand(2)] if r.rand(2) == 1
    s['timestamp'] = [r.rand(2**40), { 'step' => { 'start' => 1_733_789_400, 'by' => 1 } }][r.rand(2)] if r.rand(2) == 1
    s['ethernet_tag'] = r.rand(2**32) if family == 'evpn_unreachability' && r.rand(2) == 1
  end

  # Phase 4g: a small topology, ring or grid, with prefixes sometimes and
  # each BGP-LS Attribute value sometimes, a value or a pattern. Small,
  # since a node is three routes and more with prefixes.
  def link_state(r, s, v6)
    s['start'] = "10.#{r.rand(256)}.#{r.rand(256)}.1"
    s['count'] = r.rand(1..30)
    if r.rand(2) == 1
      s['topology'] = 'grid'
      s['columns'] = r.rand(1..6)
    end
    s['protocol_id'] = [1, 2, 3, 6][r.rand(4)]
    s['identifier'] = r.rand(2**64) if r.rand(2) == 1
    s['autonomous_system'] = r.rand(2**32) if r.rand(2) == 1
    if r.rand(2) == 1
      s['prefixes'] = r.rand(1..3)
      s['prefix_start'] = v6 ? '2001:db8:100::/64' : '10.10.0.0/24'
    end
    s['igp_metric'] = [r.rand(2**24), { 'step' => { 'start' => 1, 'by' => r.rand(1..9), 'wrap' => 2**24 - 1 } }][r.rand(2)] if r.rand(2) == 1
    s['admin_group'] = r.rand(2**32) if r.rand(2) == 1
    s['max_bandwidth'] = { 'cycle' => [125_000_000, 1_250_000_000] } if r.rand(2) == 1
    s['srlg'] = r.rand(2**32) if r.rand(3) == 0
    s['node_name'] = 'r' if r.rand(2) == 1
    s['prefix_metric'] = { 'every' => { 'n' => r.rand(1..3), 'values' => [0, 10, 2**32 - 1] } } if r.rand(2) == 1
  end

  FAMILIES = %w[unicast multicast labelled vpn vpn_multicast flow_spec flow_spec_vpn evpn rt_constrain
                mcast_vpn bgp_ls bgp_ls_vpn unreachability evpn_unreachability]
  LS = %w[bgp_ls bgp_ls_vpn]
  UNREACH = %w[unreachability evpn_unreachability]
  LABELLED = %w[labelled vpn vpn_multicast]
  FLOW = %w[flow_spec flow_spec_vpn]
  VPN = %w[vpn vpn_multicast flow_spec_vpn]
  # The families with a Route Distinguisher, and the ones whose routes
  # differ in length so the packing test measures each.
  RD = VPN + %w[evpn bgp_ls_vpn mcast_vpn evpn_unreachability]
  MEASURED = FLOW + %w[evpn rt_constrain mcast_vpn] + LS + UNREACH
  # The families whose NLRI validation.rb walks without knowing add-path,
  # which CLAUDE.md records under Known issues.
  NO_PATH_ID = FLOW + %w[evpn mcast_vpn] + LS + UNREACH
  EVPN_TYPES = (1..11).to_a
  MVPN_TYPES = (1..7).to_a
  SAFI = { 'unicast' => 1, 'multicast' => 2, 'labelled' => 4, 'vpn' => 128, 'vpn_multicast' => 129,
           'flow_spec' => 133, 'flow_spec_vpn' => 134, 'evpn' => 70, 'rt_constrain' => 132,
           'mcast_vpn' => 5, 'bgp_ls' => 71, 'bgp_ls_vpn' => 72,
           'unreachability' => 81, 'evpn_unreachability' => 70 }

  # How many routes a spec makes: count, once per VRF, and the RT-constrain
  # default in front.
  def self.total(spec)
    return topology(spec) * (spec['vrfs'] || 1) if LS.include?(spec['family'])
    spec['count'] * (spec['vrfs'] || 1) + (spec['default'] ? 1 : 0)
  end

  # A BGP-LS topology's routes, counted here rather than asked of
  # bgp/gen: a node each, two per link, and the prefixes. A ring of n
  # has n links from 3 on and one for 2; a grid joins each node to its
  # right and to the one below.
  def self.topology(spec)
    n = spec['count']
    links = if spec['topology'] == 'grid'
              c = spec['columns']
              (0...n).count { |i| (i + 1) % c != 0 && i + 1 < n } + (0...n).count { |i| i + c < n }
            else
              n < 2 ? 0 : (n == 2 ? 1 : n)
            end
    n + 2 * links + n * (spec['prefixes'] || 0)
  end


  def info_for(spec)
    spec['path_id'] ? AddPath.new : PLAIN
  end

  def keys_of(u)
    list = u.nlri || u.withdrawn
    list = list.nlris if list.respond_to?(:nlris)
    mp = u.path_attribute && (u.path_attribute[:mp_reach] || u.path_attribute[:mp_unreach])
    list = mp.nlris if mp && (list.nil? || list.empty?)
    # A VPN route's key has its RD too, since every VRF carries the same
    # prefixes (RFC 4364 section 4.1).
    list.collect do |n|
      # An Unreachability route's key is the drafts' key, without its
      # reporters, which a withdrawal does not carry.
      if n.is_a?(BGP::Evpn) && n.route.is_a?(BGP::Evpn::Ip_prefix_unreachability)
        h = n.route.value_hash.reject { |k, _| k == :reporters }
        next [{ :ip_prefix_unreachability => h }, n.path_id, nil]
      end
      next [{ :unreachability => n.prefix }, n.path_id, nil] if n.is_a?(BGP::Unreachability)
      # An EVPN route's whole hash, RD included, is its key here.
      next [n.to_hash, n.path_id, nil] if n.is_a?(BGP::Evpn)
      next [n.to_hash.reject { |k, _| k == :path_id }, n.path_id, nil] if n.is_a?(BGP::Mcast_vpn)
      next [n.to_hash.reject { |k, _| k == :path_id }, n.path_id, nil] if n.is_a?(BGP::Rt_constrain)
      next [n.to_hash.reject { |k, _| k == :path_id }, n.path_id, nil] if n.is_a?(BGP::Link_state)
      if n.is_a?(BGP::Flow_spec)
        # A rule's key is its components and its RD, RFC 8955 section 8.
        h = n.to_hash
        rd = h.delete(:rd)
        next [h, n.path_id, rd && rd.join(':')]
      end
      next [n.to_s.sub(/\AID=\d+, /, ''), n.path_id, nil] unless n.is_a?(BGP::Labeled)
      h = n.to_hash
      [h[:prefix], n.path_id, h[:rd] && h[:rd].join(':')]
    end
  end

  def first_nlri_size(u)
    pa = u.path_attribute
    (pa[:mp_reach] || pa[:mp_unreach]).nlris.first.encode.bytesize
  end

  # The labels of a message's NLRIs, in order: the label of an
  # announcement and the Compatibility field of a withdrawal.
  def labels_of(u)
    pa = u.path_attribute
    mp = pa && (pa[:mp_reach] || pa[:mp_unreach])
    return [] unless mp
    mp.nlris.collect { |n| n.is_a?(BGP::Labeled) ? (n.to_hash[:label] || n.to_hash[:compatibility]) : nil }
  end

  # A message's attributes without its prefixes, which is what two
  # messages must share to have been one. The next hop of an IPv6 route
  # lives inside MP_REACH_NLRI, so it is kept: a sweep of 200 seeds
  # found that leaving the attribute out whole read two messages with
  # different next hops as one set and reported every one as not full.
  def attributes_of(m)
    pa = m.path_attribute
    return nil unless pa
    pa.attributes.collect do |a|
      case a
      when BGP::Mp_reach then a.nexthops
      when BGP::Mp_unreach then nil
      else a.to_shex
      end
    end
  end

  # One generated feed: the spec, its messages encoded once on a 4-octet
  # session, and each message parsed once. Built once for the whole file,
  # since every property below reads the same feeds and parsing is where
  # the time goes.
  Sample = Struct.new(:spec, :why, :gen, :updates, :withdrawals)
  Msg = Struct.new(:object, :octets, :parsed)

  # The SEEDS feeds deal the families out in turn, so EVPN gets a fifth
  # of a feed per route type at 55 seeds. One more EVPN feed per route
  # type follows them, so all eleven are always in the corpus, and one
  # MCAST-VPN feed per route type for its seven.
  def self.corpus
    extra = EVPN_TYPES.collect { |t| [1000 + t, 'evpn', t - 1] } +
            MVPN_TYPES.collect { |t| [2000 + t, 'mcast_vpn', t - 1] }
    @corpus ||= (SEEDS.times.collect { |seed| [seed, FAMILIES[seed % FAMILIES.size], seed / FAMILIES.size] } + extra)
                .collect do |seed, family, n|
      spec = new('corpus').random_spec(Random.new(seed), family, n)
      g = BGP::Gen.new(spec)
      info = spec['path_id'] ? AddPath.new : PLAIN
      read = lambda do |m|
        o = m.encode(AS4)
        Msg.new(m, o, BGP::Update.new(o.dup.is_packed, info))
      end
      Sample.new(spec, "seed #{seed}: #{spec.inspect}", g,
                 g.updates.collect(&read), g.withdrawals.collect(&read))
    end
  end

  def each_sample(&block) ; self.class.corpus.each(&block) ; end

  # Every message is within RFC 4271 section 4's limit on either session,
  # holds no more than per_update routes, and each but the last is full:
  # per_update reached, the next message's attributes differ, or one
  # more route would not fit. Problems are gathered and asserted once per
  # feed, so a failure names every message at fault and the assertion
  # count says how many feeds were checked.
  def test_every_message_fits_and_each_is_full
    each_sample do |x|
      spec = x.spec
      mlen = spec['start'].split('/').last.to_i
      flow = MEASURED.include?(spec['family'])
      route = 1 + (mlen + 7) / 8 + (spec['path_id'] ? 4 : 0) + (spec['label'] ? 3 : 0) + (spec['rd'] ? 8 : 0)
      problems = []
      [x.updates, x.withdrawals].each do |msgs|
        msgs.each_with_index do |m, i|
          size = m.octets.bytesize
          problems << "message #{i} is #{size} octets" if size > 4096
          problems << "message #{i} is longer on a 2-octet session" if m.object.encode(AS2).bytesize > size
          routes = keys_of(m.parsed).size
          problems << "message #{i} has #{routes} routes" if spec['per_update'] && routes > spec['per_update']
          next if i == msgs.size - 1
          # A rule is as long as its components, so the one that did not
          # fit is the next message's first, measured.
          route = first_nlri_size(msgs[i + 1].parsed) if flow
          full = routes == spec['per_update'] || attributes_of(m.object) != attributes_of(msgs[i + 1].object)
          problems << "message #{i} has room left" unless full || size + route > 4096
        end
      end
      assert_equal([], problems, x.why)
    end
  end

  def test_every_message_round_trips
    each_sample do |x|
      bad = (x.updates + x.withdrawals).each_with_index.reject { |m, _| m.parsed.encode(AS4) == m.octets }
      assert_equal([], bad.collect(&:last), x.why)
    end
  end

  # validation.rb reports nothing on valid generated traffic. The info is
  # strict, so a finding raises at parse; errors and undecoded are
  # asserted as well, so a lenient read would not pass for the wrong
  # reason.
  def test_validation_reports_nothing
    each_sample do |x|
      found = x.updates.flat_map { |m| m.parsed.path_attribute.errors + m.parsed.path_attribute.undecoded }
      assert_equal([], found, x.why)
    end
  end

  def test_withdrawals_cover_exactly_what_was_announced
    each_sample do |x|
      sent = x.updates.flat_map { |m| keys_of(m.parsed) }
      gone = x.withdrawals.flat_map { |m| keys_of(m.parsed) }
      assert_equal(self.class.total(x.spec), sent.size, x.why)
      assert_equal(sent.uniq.size, sent.size, "a route announced twice; #{x.why}")
      assert_equal(sent, gone, x.why)
    end
  end

  # Each family goes where its RFC puts it: IPv4 unicast in RFC 4271's
  # own fields, everything else in MP_REACH_NLRI and MP_UNREACH_NLRI
  # under its own SAFI (RFC 4760). A labelled withdrawal carries the RFC
  # 8277 section 2.4 Compatibility field, 0x800000, and never the label.
  def test_each_family_goes_in_its_own_place
    each_sample do |x|
      family = x.spec['family']
      classic = family == 'unicast' && x.gen.afi == 1
      problems = []
      (x.updates + x.withdrawals).each_with_index do |m, i|
        pa = m.parsed.path_attribute
        mp = pa && (pa[:mp_reach] || pa[:mp_unreach])
        if classic
          problems << "message #{i} uses an MP attribute" if mp
        elsif mp.nil? || [mp.afi, mp.safi] != [x.gen.afi, SAFI[family]] || m.parsed.nlri
          problems << "message #{i} is not in MP_REACH or MP_UNREACH for its family"
        end
      end
      if LABELLED.include?(family)
        compat = x.withdrawals.flat_map { |m| labels_of(m.parsed) }.uniq
        problems << "withdrawals carry #{compat.inspect}" unless compat == ['800000']
        problems << 'an announcement has no label' if x.updates.flat_map { |m| labels_of(m.parsed) }.include?(nil)
      end
      assert_equal([], problems, x.why)
    end
  end

  # expected has count rows, in the order sent, and each says what the
  # UPDATE carrying it says.
  def test_expected_is_what_was_sent
    each_sample do |x|
      rows = x.gen.expected.to_a
      assert_equal(self.class.total(x.spec), rows.size, x.why)
      assert_equal(self.class.total(x.spec), x.gen.expected.size, x.why)
      read = x.updates.flat_map do |m|
        keys_of(m.parsed).collect { |key| row_of(*key, m.parsed.path_attribute) }
      end
      assert_equal(read, rows.collect { |r| r.reject { |k, _| k == 'extended_communities' } }, x.why)
    end
  end

  # The corpus has to exercise what it claims to. Without this a change
  # to random_spec could leave every feed unvaried and every property
  # above passing on phase 1's traffic.
  def test_the_corpus_varies_attributes_groups_and_path_ids
    specs = self.class.corpus.collect(&:spec)
    varied = specs.count { |sp| sp['attributes'].values.any? { |v| v.is_a?(Hash) } }
    assert_operator(varied, :>=, SEEDS / 4, 'feeds with a pattern')
    assert_operator(specs.count { |sp| sp['group'] }, :>=, 3, 'feeds with a group')
    assert_operator(specs.count { |sp| sp['path_id'].is_a?(Hash) }, :>=, 2, 'feeds with a path_id pattern')
    FAMILIES.each do |f|
      assert_operator(specs.count { |sp| sp['family'] == f }, :>=, 3, "feeds of #{f}")
    end
    assert_operator(specs.count { |sp| sp['vrfs'].to_i > 1 }, :>=, 1, 'feeds in more than one VRF')
    assert_operator(specs.count { |sp| sp['route_target'] }, :>=, 1, 'feeds with a route target')
    assert_operator(specs.count { |sp| sp['label'].is_a?(Hash) }, :>=, 1, 'feeds with a label pattern')
    %w[protocol destination_port source rate marking].each do |k|
      assert_operator(specs.count { |sp| sp[k] }, :>=, 1, "flow spec feeds with #{k}")
    end
    assert_operator(specs.count { |sp| sp['default'] }, :>=, 1, 'RT-constrain feeds with the default')
    assert_operator(specs.count { |sp| sp['topology'] == 'grid' }, :>=, 1, 'BGP-LS feeds of a grid')
    assert_operator(specs.count { |sp| LS.include?(sp['family']) && sp['topology'].nil? }, :>=, 1,
                    'BGP-LS feeds of a ring')
    assert_operator(specs.count { |sp| sp['prefixes'] }, :>=, 1, 'BGP-LS feeds with prefixes')
    %w[igp_metric node_name prefix_metric].each do |k|
      assert_operator(specs.count { |sp| sp[k] }, :>=, 1, "BGP-LS feeds with #{k}")
    end
    EVPN_TYPES.each do |t|
      assert_operator(specs.count { |sp| sp['family'] == 'evpn' && sp['route_type'] == t }, :>=, 1,
                      "EVPN feeds of route type #{t}")
    end
    MVPN_TYPES.each do |t|
      assert_operator(specs.count { |sp| sp['family'] == 'mcast_vpn' && sp['route_type'] == t }, :>=, 1,
                      "MCAST-VPN feeds of route type #{t}")
    end
    runs = self.class.corpus.collect { |x| x.updates.size }
    assert_operator(runs.max, :>, 20, 'some feed split into many messages')
  end

  # A row as the octets say it, read back with the attribute classes
  # rather than with anything in bgp/gen. The extended communities are
  # left out because Gen and this would both spell them through
  # CommunityKeys, which would compare it with itself.
  def row_of(prefix, path_id, rd, pa)
    return unreach_row_of(prefix, path_id, pa) if prefix.is_a?(Hash) &&
                                                  (prefix.key?(:unreachability) || prefix.key?(:ip_prefix_unreachability))
    return evpn_row_of(prefix, path_id, pa) if prefix.is_a?(Hash) && pa[:mp_reach].safi == 70
    return mvpn_row_of(prefix, path_id, pa) if prefix.is_a?(Hash) && pa[:mp_reach].safi == 5
    return rtc_row_of(prefix, path_id, pa) if prefix.is_a?(Hash) && pa[:mp_reach].safi == 132
    return ls_row_of(prefix, path_id, pa) if prefix.is_a?(Hash) && [71, 72].include?(pa[:mp_reach].safi)
    return flow_row_of(prefix, path_id, rd, pa) if prefix.is_a?(Hash)
    r = { 'prefix' => prefix }
    r['path_id'] = path_id if path_id
    if pa[:mp_reach] && [4, 128, 129].include?(pa[:mp_reach].safi)
      h = pa[:mp_reach].nlris.collect(&:to_hash).find do |n|
        [n[:prefix], n[:path_id], n[:rd] && n[:rd].join(':')] == [prefix, path_id, rd]
      end
      r['label'] = h[:label]
      r['rd'] = rd if rd
    end
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    nh = pa[:mp_reach] ? pa[:mp_reach].nexthops : pa[:next_hop].next_hop
    r['next_hop'] = nh
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    r
  end

  # An Unreachability row, SAFI 81 or EVPN 254, read off the NLRI that
  # carries the key in this message.
  def unreach_row_of(key, path_id, pa)
    mp = pa[:mp_reach]
    n = mp.nlris.find { |x| keys_of_one(x) == [key, path_id] }
    route = n.is_a?(BGP::Evpn) ? n.route : n
    rep = route.reporters
    r = { 'prefix' => route.is_a?(BGP::Unreachability) ? route.prefix : route.ip_prefix,
          'reporters' => rep.collect(&:identifier), 'reporter_as' => rep.first.as,
          'reason' => rep.first.reason }
    r['timestamp'] = rep.first.timestamp if rep.first.timestamp
    r['path_id'] = path_id if path_id
    if n.is_a?(BGP::Evpn)
      r['rd'] = route.rd.to_s(false).sub('RD=', '')
      r['ethernet_tag'] = route.ethernet_tag_id.value
      r['next_hop'] = mp.nexthops
    end
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    r
  end

  def keys_of_one(n)
    if n.is_a?(BGP::Evpn)
      [{ :ip_prefix_unreachability => n.route.value_hash.reject { |k, _| k == :reporters } }, n.path_id]
    else
      [{ :unreachability => n.prefix }, n.path_id]
    end
  end

  # An RT-constrain row, read off the NLRI's own hash.
  def rtc_row_of(h, path_id, pa)
    r = if h[:mlen] == 0
          { 'default' => true }
        else
          rt = h[:route_target].values.first
          { 'origin_as' => h[:origin_as], 'route_target' => rt.join(':'), 'prefix_length' => 96 }
        end
    r['path_id'] = path_id if path_id
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['next_hop'] = pa[:mp_reach].nexthops
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    r
  end

  # A BGP-LS row, read off the NLRI's own hash and the BGP-LS Attribute.
  # A router ID is the IGP Router-ID, with an IS-IS system ID's two
  # leading zero octets taken off.
  def ls_row_of(h, path_id, pa)
    rd = h[:rd]
    key, v = h.reject { |k, _| k == :rd }.first
    tlv = lambda { |k| v[:tlvs].find { |t| t.key?(k) } }
    id = lambda do |k|
      hex = tlv.call(k)[k].find { |t| t.key?(:igp_router_id) }[:igp_router_id]
      IPAddr.new_ntoh([hex[-8..]].pack('H*')).to_s
    end
    r = { 'nlri' => key.to_s, 'node' => id.call(:local_node_descriptors) }
    case key
    when :link
      r['remote'] = id.call(:remote_node_descriptors)
      r['link'] = tlv.call(:link_local_remote_identifiers)[:link_local_remote_identifiers][:local]
    when :ipv4_prefix, :ipv6_prefix
      ip = tlv.call(:ip_reachability)[:ip_reachability]
      width = key == :ipv4_prefix ? 4 : 16
      octets = [ip[:octets]].pack('H*').ljust(width, "\0")
      r['prefix'] = "#{IPAddr.new_ntoh(octets)}/#{ip[:bitlen]}"
    end
    r['protocol_id'] = v[:protocol_id]
    r['identifier'] = v[:identifier]
    r['rd'] = rd.join(':') if rd
    r['path_id'] = path_id if path_id
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['next_hop'] = pa[:mp_reach].nexthops
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    if (a = pa.find(BGP::Link_state_attribute))
      a.tlvs.each do |t|
        x = t.to_hash.values.first
        case t.type
        when 1026 then r['node_name'] = x
        when 1088 then r['admin_group'] = x
        when 1089 then r['max_bandwidth'] = x.to_i
        when 1095 then r['igp_metric'] = x[:metric]
        when 1096 then r['srlg'] = x.first
        when 1155 then r['prefix_metric'] = x
        end
      end
    end
    r
  end

  # An MCAST-VPN row, read off the route's own hash. A type 4 route's
  # group, source and originator are its Route Key's, and its leaf is
  # its own Originating Router.
  def mvpn_row_of(h, path_id, pa)
    key, v = h.first
    type = BGP::Mcast_vpn::ROUTES.find { |_, k| k::HASH_KEY == key }.first
    leaf = v
    v = v[:route_key].values.first if type == 4
    r = { 'route_type' => type, 'rd' => v[:rd].join(':') }
    case type
    when 1 then r['originator'] = v[:originator]
    when 2 then r['source_as'] = v[:source_as]
    else
      r['source_as'] = v[:source_as] if [6, 7].include?(type)
      r['source'] = v[:source] if v[:source].is_a?(String)
      r['group'] = v[:group]
      r['originator'] = v[:originator] if [3, 4].include?(type)
      r['leaf'] = leaf[:originator] if type == 4
    end
    r['path_id'] = path_id if path_id
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['next_hop'] = pa[:mp_reach].nexthops
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    r
  end

  # An EVPN row, read off the route's own hash and the attributes.
  def evpn_row_of(h, path_id, pa)
    key, v = h.first
    type = BGP::Evpn::ROUTES.find { |_, k| k::HASH_KEY == key }.first
    leaf = v
    v = v[:route_key].values.first if type == 11
    r = { 'route_type' => type, 'rd' => v[:rd].join(':') }
    case type
    when 1
      r['esi'] = v[:esi]
      r['label'] = v[:label]
    when 4
      r['esi'] = v[:esi]
      r['originator'] = v[:ip]
    when 6, 7, 8, 10, 11
      r['esi'] = v[:esi] if [7, 8].include?(type)
      r['source'] = v[:source] if v[:source].is_a?(String)
      r['group'] = v[:group]
      r['originator'] = v[:originator]
      r['igmp_flags'] = v[:flags].collect(&:to_s).sort if v[:flags]
      r['max_response_time'] = v[:max_response_time] if type == 8
      r['leaf'] = leaf[:originator] if type == 11
    when 9
      r['region_id'] = v[:region_id]
    when 2
      r['mac'] = v[:mac]
      r['ip'] = v[:ip] if v[:ip].is_a?(String)
      r['esi'] = v[:esi]
      r['label'] = v[:label1][:label]
    when 3
      r['originator'] = v[:ip]
    when 5
      r['prefix'] = v[:ip_prefix]
      r['gateway'] = v[:gateway]
      r['esi'] = v[:esi]
      r['label'] = v[:label]
    end
    r['ethernet_tag'] = v[:ethernet_tag_id] unless [4, 11].include?(type)
    r['path_id'] = path_id if path_id
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['next_hop'] = pa[:mp_reach].nexthops
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    if (t = pa[:pmsi_tunnel])
      t = t.to_hash[:pmsi_tunnel]
      # An ingress replication endpoint hashes as an address, IPv4 or
      # IPv6 (Pmsi_tunnel, RFC 6515 section 4.2).
      id = t[:identifier]
      r['pmsi'] = { 'tunnel_type' => t[:tunnel_type].to_s, 'label' => t[:label], 'identifier' => id }
    end
    r
  end

  # A flow spec row, read off the rule's components: one eq match each,
  # which is all bgp/gen writes.
  def flow_row_of(h, path_id, rd, pa)
    r = {}
    d = h[:destination_prefix] || h[:destination_ipv6_prefix]
    r['destination'] = d.is_a?(Hash) ? d[:prefix] : d
    src = h[:source_prefix] || h[:source_ipv6_prefix]
    r['source'] = src.is_a?(Hash) ? src[:prefix] : src if src
    proto = h[:ip_protocol] || h[:upper_layer_protocol]
    r['protocol'] = proto.first.last if proto
    r['destination_port'] = h[:destination_port].first.last if h[:destination_port]
    r['path_id'] = path_id if path_id
    r['rd'] = rd if rd
    r['origin'] = pa[:origin].to_i
    r['as_path'] = pa[:as_path].segments.flat_map(&:as)
    r['med'] = pa[:multi_exit_disc].to_i if pa[:multi_exit_disc]
    r['local_pref'] = pa[:local_pref].to_i if pa[:local_pref]
    r['communities'] = pa[:communities].communities.split if pa[:communities]
    r['large_communities'] = pa[:large_communities].large_communities.split if pa[:large_communities]
    r
  end
end
