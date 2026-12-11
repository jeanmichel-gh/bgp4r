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

# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
#
# The ip answers are recorded, 2026-11-17: `ip -j route get` on pe1 of
# routescope's l3vpn-demo-isis (isisd with SR) and on f1 of isis's
# isis4r-sr (FRR 10.2.1), `ip -j link show` on a GRE device in a
# network namespace, iproute2 6.19.
class TestBgpRibVpnTransport < Test::Unit::TestCase

  ISISD_SR = '[{"dst":"10.255.0.3","encap":{"encap_type":"mpls","dst":"17003"},"gateway":"10.0.12.2","dev":"eth2","prefsrc":"10.0.12.1","flags":[],"uid":0,"cache":[]}]'
  ISISD_PHP = '[{"dst":"10.255.0.2","gateway":"10.0.12.2","dev":"eth2","prefsrc":"10.0.12.1","flags":[],"uid":0,"cache":[]}]'
  FRR_SR = '[{"dst":"10.255.0.4","encap":{"encap_type":"mpls","dst":"17004"},"gateway":"10.0.12.1","dev":"eth1","prefsrc":"10.0.12.2","flags":[],"uid":0,"cache":[]}]'
  ISISD_PHP_FIB = '[{"dst":"10.255.0.2","gateway":"10.0.12.2","dev":"eth2","metric":20,"flags":[]}]'
  CONNECTED = '[{"dst":"10.0.12.2","dev":"eth2","prefsrc":"10.0.12.1","flags":[],"uid":0,"cache":[]}]'
  TWO_LABELS = '[{"dst":"10.255.0.9","encap":{"encap_type":"mpls","dst":"17009/16101"},"gateway":"10.0.12.2","dev":"eth2","flags":[]}]'
  UNREACHABLE = "RTNETLINK answers: Network is unreachable\n"
  GRE_UP = '[{"ifindex":5,"ifname":"gre-pe2","flags":["POINTOPOINT","NOARP","UP","LOWER_UP"],"mtu":1476,"operstate":"UNKNOWN"}]'
  GRE_DOWN = '[{"ifindex":5,"ifname":"gre-pe2","flags":["POINTOPOINT","NOARP"],"mtu":1476,"operstate":"DOWN"}]'
  NO_DEVICE = "Device \"gre-pe9\" does not exist.\n"

  # A runner answering recorded output by command line.
  def runner(answers)
    @calls = []
    lambda do |argv|
      @calls << argv
      out, status = answers.fetch(argv.join(' ')) { ["no answer recorded for #{argv.join(' ')}", 1] }
      BGP::Rib::Fib::IpRoute::Result.new(argv, status, out)
    end
  end

  def transport(answers, **opts)
    BGP::Rib::VpnTransport.new(runner: runner(answers), **opts)
  end

  def test_mpls_takes_isisds_sr_label_and_its_gateway
    hop = transport({ 'ip -j route get 10.255.0.3' => [ISISD_SR, 0] }).resolve('10.255.0.3')
    assert(hop.ok?)
    assert_equal(['mpls', [17003], '10.0.12.2', 'eth2'], hop.to_a[0, 4])
  end

  def test_mpls_takes_frrs_too
    hop = transport({ 'ip -j route get 10.255.0.4' => [FRR_SR, 0] }).resolve('10.255.0.4')
    assert_equal([[17004], '10.0.12.1', 'eth1'], [hop.labels, hop.gateway, hop.dev])
  end

  # RFC 4364 section 5: the VPN label alone is right only "If the BGP
  # Next Hop and the IGP Next Hop are the same, and if penultimate hop
  # popping is used". A route to a loopback with no label, through a
  # gateway that is not the BGP next hop, looks the same in the kernel
  # whether the far PE is next door or a P router is, so it is
  # unresolved unless the l3vpn: block names that adjacency (php).
  def test_a_loopback_with_no_label_through_another_router_is_unresolved
    t = transport({ 'ip -j route get 10.255.0.2' => [ISISD_PHP, 0], fib('10.255.0.2') => [ISISD_PHP_FIB, 0] })
    hop = t.resolve('10.255.0.2')
    assert(!hop.ok?)
    assert_equal('mpls', hop.transport)
    assert_equal([nil, nil, nil], [hop.labels, hop.gateway, hop.dev])
    assert_equal("#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.2: no transport label, and its IGP next hop " \
                 '10.0.12.2 dev eth2 is not the BGP next hop nor a php adjacency (RFC 4364 section 5)', hop.error)
  end

  # PHP: the far PE is the next router, named in the l3vpn: block.
  def test_a_php_adjacency_sends_the_vpn_label_alone
    hop = transport({ 'ip -j route get 10.255.0.2' => [ISISD_PHP, 0] },
                    php: { '10.255.0.2' => [{ 'via' => '10.0.12.2', 'dev' => 'eth2' }] }).resolve('10.255.0.2')
    assert(hop.ok?)
    assert_equal(['mpls', [], '10.0.12.2', 'eth2'], hop.to_a[0, 4])
    assert_equal([%w[ip -j route get 10.255.0.2], %w[ip -j route get fibmatch 10.255.0.2]], @calls,
                 'the member route get chose, checked live, with no fibmatch answer')
  end

  # The adjacency binds the exception: after an IGP reroute through a P
  # router, the same loopback with no label is unresolved again, as is
  # one on the right gateway out of another device.
  def test_a_php_adjacency_does_not_cover_a_reroute
    rerouted = '[{"dst":"10.255.0.2","gateway":"10.0.13.2","dev":"eth3","flags":[]}]'
    php = { '10.255.0.2' => [{ 'via' => '10.0.12.2', 'dev' => 'eth2' }] }
    hop = transport({ 'ip -j route get 10.255.0.2' => [rerouted, 0], fib('10.255.0.2') => [rerouted, 0] }, php: php).resolve('10.255.0.2')
    assert_match(/\A#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.2: .* 10.0.13.2 dev eth3 is not/, hop.error)
    other_dev = '[{"dst":"10.255.0.2","gateway":"10.0.12.2","dev":"eth9","flags":[]}]'
    hop = transport({ 'ip -j route get 10.255.0.2' => [other_dev, 0], fib('10.255.0.2') => [other_dev, 0] }, php: php).resolve('10.255.0.2')
    assert(!hop.ok?)
    # A transport label through the P router is used as ever.
    labelled = '[{"dst":"10.255.0.2","encap":{"encap_type":"mpls","dst":"25001"},"gateway":"10.0.13.2","dev":"eth3","flags":[]}]'
    hop = transport({ 'ip -j route get 10.255.0.2' => [labelled, 0] }, php: php).resolve('10.255.0.2')
    assert_equal([[25001], '10.0.13.2', 'eth3'], [hop.labels, hop.gateway, hop.dev])
  end

  # The IGP next hop is the BGP next hop itself.
  def test_a_gateway_that_is_the_next_hop_sends_the_vpn_label_alone
    itself = '[{"dst":"10.255.0.2","gateway":"10.255.0.2","dev":"eth2","flags":[]}]'
    hop = transport({ 'ip -j route get 10.255.0.2' => [itself, 0] }).resolve('10.255.0.2')
    assert_equal([[], '10.255.0.2', 'eth2', nil], [hop.labels, hop.gateway, hop.dev, hop.error])
  end

  # ECMP, measured on ospflab with `ip route add ... nexthop encap mpls
  # 25001 via 10.0.11.2 dev ea nexthop via 10.0.12.2 dev eb`: route get
  # answers one member, fibmatch the route and every member.
  MIXED_GET = '[{"dst":"10.255.0.4","gateway":"10.0.12.2","dev":"eb","prefsrc":"10.0.12.1","flags":[],"uid":0,"cache":[]}]'
  MIXED_FIB = '[{"dst":"10.255.0.4","metric":20,"flags":[],"nexthops":[{"encap":{"encap_type":"mpls","dst":"25001"},' \
              '"gateway":"10.0.11.2","dev":"ea","weight":1,"flags":[]},{"gateway":"10.0.12.2","dev":"eb","weight":1,"flags":[]}]}]'
  IGP_FIB = '[{"dst":"10.255.0.4","metric":21,"flags":[],"nexthops":[{"gateway":"10.0.11.2","dev":"ea","weight":1,"flags":[]},' \
            '{"gateway":"10.0.12.2","dev":"eb","weight":1,"flags":[]}]}]'

  def fib(nh) ; "ip -j route get fibmatch #{nh}" ; end

  # Per member: the kernel's pick has no label and is no adjacency, so
  # a member with a label is taken.
  def test_an_ecmp_member_with_a_label_is_taken_over_one_without
    hop = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [MIXED_FIB, 0] }).resolve('10.255.0.4')
    assert_equal(['mpls', [25001], '10.0.11.2', 'ea', nil], hop.to_a[0, 5])
  end

  def test_no_member_with_a_label_or_an_adjacency_is_unresolved
    t = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [IGP_FIB, 0] })
    assert_equal("#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.4: no transport label, and its IGP next hops " \
                 '10.0.11.2 dev ea, 10.0.12.2 dev eb are not the BGP next hop nor a php adjacency (RFC 4364 section 5)',
                 t.resolve('10.255.0.4').error)
    php = { '10.255.0.4' => [{ 'via' => '10.0.11.2', 'dev' => 'ea' }] }
    hop = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [IGP_FIB, 0] }, php: php).resolve('10.255.0.4')
    assert_equal([[], '10.0.11.2', 'ea', nil], [hop.labels, hop.gateway, hop.dev, hop.error], 'the member php names')
  end

  # Review of #465, finding 1, reproduced on ospflab: route get answers
  # the live member, and fibmatch also lists a labelled one the kernel
  # flags dead and linkdown. A dead member forwards nothing, so it is no
  # transport, and no adjacency either.
  DEAD_FIB = '[{"dst":"10.255.0.4","metric":20,"flags":[],"nexthops":[{"encap":{"encap_type":"mpls","dst":"25001"},' \
             '"gateway":"10.0.11.2","dev":"ea","weight":1,"flags":["dead","linkdown"]},' \
             '{"gateway":"10.0.12.2","dev":"eb","weight":1,"flags":[]}]}]'

  def test_a_dead_member_is_not_taken
    t = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [DEAD_FIB, 0] })
    assert_equal("#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.4: no transport label, and its IGP next hop " \
                 '10.0.12.2 dev eb is not the BGP next hop nor a php adjacency (RFC 4364 section 5)',
                 t.resolve('10.255.0.4').error)
    php = { '10.255.0.4' => [{ 'via' => '10.0.11.2', 'dev' => 'ea' }] }
    t = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [DEAD_FIB, 0] }, php: php)
    assert_match(/\A#{BGP::Rib::VpnTransport::UNRESOLVED} /, t.resolve('10.255.0.4').error, 'a dead php adjacency')
    # linkdown alone, as the kernel flags a member whose carrier went
    # while net.ipv4.conf.*.ignore_routes_with_linkdown is 0.
    t = transport({ 'ip -j route get 10.255.0.4' => [MIXED_GET, 0], fib('10.255.0.4') => [DEAD_FIB.sub('"dead",', ''), 0] })
    assert_match(/\A#{BGP::Rib::VpnTransport::UNRESOLVED} /, t.resolve('10.255.0.4').error, 'linkdown alone')
  end

  # Review of #465 after merge, finding 1, measured on ospflab (kernel
  # 7.0, iproute2 6.19, ignore_routes_with_linkdown 0): the only route to
  # the next hop is labelled and its link is down. route get answers it
  # with empty flags; only fibmatch says linkdown.
  DOWN_GET = '[{"dst":"10.255.0.4","encap":{"encap_type":"mpls","dst":"25001"},"gateway":"10.0.11.2","dev":"ea",' \
             '"prefsrc":"10.0.11.1","flags":[],"uid":0,"cache":[]}]'
  DOWN_FIB = '[{"dst":"10.255.0.4","encap":{"encap_type":"mpls","dst":"25001"},"gateway":"10.0.11.2","dev":"ea",' \
             '"flags":["linkdown"]}]'

  def test_a_labelled_answer_on_a_down_link_is_unresolved
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [DOWN_FIB, 0] }).resolve('10.255.0.4')
    assert_equal("#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.4: its IGP next hop 10.0.11.2 dev ea is down " \
                 '(linkdown)', hop.error)
  end

  # route get's hop is down and another member is live: the live one.
  def test_a_down_answer_gives_way_to_a_live_member
    fib = '[{"dst":"10.255.0.4","flags":[],"nexthops":[{"encap":{"encap_type":"mpls","dst":"25001"},' \
          '"gateway":"10.0.11.2","dev":"ea","weight":1,"flags":["linkdown"]},{"encap":{"encap_type":"mpls",' \
          '"dst":"25002"},"gateway":"10.0.12.2","dev":"eb","weight":1,"flags":[]}]}]'
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [fib, 0] }).resolve('10.255.0.4')
    assert_equal([[25002], '10.0.12.2', 'eb', nil], [hop.labels, hop.gateway, hop.dev, hop.error])
  end

  # Review of #467: the label goes between route get and fibmatch, the
  # gateway and device staying as they were. fibmatch is the later read,
  # so its member's labels decide, not route get's.
  def test_a_label_withdrawn_before_fibmatch_is_not_used
    live = '[{"dst":"10.255.0.4","gateway":"10.0.11.2","dev":"ea","flags":[]}]'
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [live, 0] }).resolve('10.255.0.4')
    assert_equal("#{BGP::Rib::VpnTransport::UNRESOLVED} 10.255.0.4: no transport label, and its IGP next hop " \
                 '10.0.11.2 dev ea is not the BGP next hop nor a php adjacency (RFC 4364 section 5)', hop.error)
    relabelled = live.sub('"gateway"', '"encap":{"encap_type":"mpls","dst":"25009"},"gateway"')
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [relabelled, 0] }).resolve('10.255.0.4')
    assert_equal([[25009], '10.0.11.2', 'ea', nil], [hop.labels, hop.gateway, hop.dev, hop.error])
  end

  # Review of a4b2bf5: the whole route goes between the two reads, so
  # fibmatch answers Network is unreachable, exit 2 (measured on
  # ospflab). That is an answer, not a fibmatch that cannot say.
  def test_a_route_gone_before_fibmatch_is_unresolved
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [UNREACHABLE, 2] }).resolve('10.255.0.4')
    assert_equal('no route to 10.255.0.4: RTNETLINK answers: Network is unreachable', hop.error)
  end

  # Review of 2047404: the route replaced by a discard route between the
  # two reads. Each is the kernel refusing the lookup, exit 2 (measured on
  # ospflab, kernel 7.0, iproute2 6.19): unreachable, blackhole, prohibit.
  def test_a_route_replaced_by_a_discard_route_before_fibmatch_is_unresolved
    ['No route to host', 'Invalid argument', 'Permission denied'].each do |why|
      answer = "RTNETLINK answers: #{why}\n"
      hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [answer, 2] }).resolve('10.255.0.4')
      assert_equal("no route to 10.255.0.4: RTNETLINK answers: #{why}", hop.error, why)
    end
  end

  # An iproute2 that cannot ask, exit 1 with its own message, is no
  # answer from the kernel: route get's hop stands.
  def test_an_iproute2_error_from_fibmatch_leaves_route_get_standing
    error = "Error: any valid prefix is expected rather than \"fibmatch\".\n"
    hop = transport({ 'ip -j route get 10.255.0.4' => [DOWN_GET, 0], fib('10.255.0.4') => [error, 1] }).resolve('10.255.0.4')
    assert_equal([[25001], nil], [hop.labels, hop.error])
  end

  # A labelled answer is checked against fibmatch too, and stands when
  # fibmatch says it is live, or cannot say.
  def test_a_labelled_answer_is_checked_live
    t = transport({ 'ip -j route get 10.255.0.3' => [ISISD_SR, 0], fib('10.255.0.3') => [ISISD_SR, 0] })
    assert_equal([17003], t.resolve('10.255.0.3').labels)
    assert_equal([%w[ip -j route get 10.255.0.3], %w[ip -j route get fibmatch 10.255.0.3]], @calls)
    assert_equal([17003], transport({ 'ip -j route get 10.255.0.3' => [ISISD_SR, 0] }).resolve('10.255.0.3').labels,
                 'no fibmatch answer')
  end

  # A next hop on a connected subnet: no gateway, so it is its own via.
  def test_a_connected_next_hop_is_its_own_via
    hop = transport({ 'ip -j route get 10.0.12.2' => [CONNECTED, 0] }).resolve('10.0.12.2')
    assert_equal([[], '10.0.12.2', 'eth2'], [hop.labels, hop.gateway, hop.dev])
  end

  def test_a_stack_of_labels_is_kept_top_first
    hop = transport({ 'ip -j route get 10.255.0.9' => [TWO_LABELS, 0] }).resolve('10.255.0.9')
    assert_equal([17009, 16101], hop.labels)
  end

  def test_no_route_is_an_unusable_next_hop
    hop = transport({ 'ip -j route get 10.255.0.99' => [UNREACHABLE, 2] }).resolve('10.255.0.99')
    assert(!hop.ok?)
    assert_equal('no route to 10.255.0.99: RTNETLINK answers: Network is unreachable', hop.error)
  end

  def test_a_tunnel_named_for_a_next_hop_is_used_whatever_the_default
    t = transport({ 'ip -j link show dev gre-pe2' => [GRE_UP, 0] }, tunnels: { '10.255.0.3' => 'gre-pe2' })
    hop = t.resolve('10.255.0.3')
    assert_equal(['gre', [], nil, 'gre-pe2'], hop.to_a[0, 4])
    assert(hop.ok?)
    assert_equal([%w[ip -j link show dev gre-pe2]], @calls, 'no route lookup for a tunnelled next hop')
  end

  def test_a_tunnel_that_is_down_or_missing_is_unusable
    t = transport({ 'ip -j link show dev gre-pe2' => [GRE_DOWN, 0], 'ip -j link show dev gre-pe9' => [NO_DEVICE, 1] },
                  tunnels: { '10.255.0.3' => 'gre-pe2', '10.255.0.9' => 'gre-pe9' })
    assert_equal('GRE tunnel gre-pe2 is down', t.resolve('10.255.0.3').error)
    assert_equal('GRE tunnel gre-pe9: Device "gre-pe9" does not exist.', t.resolve('10.255.0.9').error)
  end

  def test_gre_by_default_needs_a_tunnel_for_every_next_hop
    hop = transport({}, default: 'gre').resolve('10.255.0.3')
    assert_equal('no GRE tunnel is configured toward 10.255.0.3', hop.error)
  end

  # With no runner a real process runs: \`false\` exits 1, so the next
  # hop is unreachable, and an \`ip\` that is not there says so.
  # --- SRv6, docs/design/srv6-services.md pull request 3 ---------------
  #
  # `ip -j -6 route get fibmatch SID`, measured in two network
  # namespaces on ospflab, iproute2 6.19, kernel 7.0, 2026-12-01.
  SID_ROUTE = '[{"dst":"fc00:0:2::/48","gateway":"fc00:12::2","dev":"ab","metric":1024,"flags":[],"pref":"medium"}]'
  SID_DEFAULT = '[{"dst":"default","gateway":"fc00:12::2","dev":"ab","metric":1024,"flags":[],"pref":"medium"}]'
  SID_CONNECTED = '[{"dst":"fc00:12::/64","dev":"ab","protocol":"kernel","metric":256,"flags":[],"pref":"medium"}]'

  def fibmatch(sid) ; "ip -j -6 route get fibmatch #{sid}" ; end

  # RFC 9252 section 5: the SID resolves through the route to its locator.
  def test_a_sid_resolves_through_the_route_to_its_locator
    h = transport({ fibmatch('fc00:0:2:e000::') => [SID_ROUTE, 0] }).resolve_sid('fc00:0:2:e000::')
    assert(h.ok?)
    assert_equal(['srv6', [], 'fc00:12::2', 'ab'], h.to_a[0, 4])
  end

  def test_a_sid_on_a_connected_link_has_no_gateway
    h = transport({ fibmatch('fc00:12::9') => [SID_CONNECTED, 0] }).resolve_sid('fc00:12::9')
    assert_equal([nil, 'ab', nil], [h.gateway, h.dev, h.error])
  end

  # Question 3 of the spec: a default route does not resolve a SID.
  def test_a_sid_reached_only_by_the_default_route_does_not_resolve
    h = transport({ fibmatch('fc00:0:2:e000::') => [SID_DEFAULT, 0] }).resolve_sid('fc00:0:2:e000::')
    assert_equal('SID fc00:0:2:e000:: is reached only by the default route', h.error)
    assert_equal([nil, nil, 'srv6'], [h.gateway, h.dev, h.transport])
  end

  def test_a_sid_with_no_route_does_not_resolve
    h = transport({ fibmatch('fc00:0:2:e000::') => [UNREACHABLE, 2] }).resolve_sid('fc00:0:2:e000::')
    assert_equal('no route to SID fc00:0:2:e000::: RTNETLINK answers: Network is unreachable', h.error)
    assert_equal('no route to SID fc00:0:2:e000::', transport({ fibmatch('fc00:0:2:e000::') => ['[]', 0] }).resolve_sid('fc00:0:2:e000::').error)
    assert_match(/has no device/, transport({ fibmatch('x') => ['[{"dst":"fc00::/16"}]', 0] }).resolve_sid('x').error)
    assert_match(/\Aip route get x: /, transport({ fibmatch('x') => ['not json', 0] }).resolve_sid('x').error)
  end

  def test_with_no_runner_the_command_runs
    assert_equal('no route to 10.255.0.3: ', BGP::Rib::VpnTransport.new(bin: 'false').resolve('10.255.0.3').error)
    assert_match(/\Ano route to 10.255.0.3: No such file or directory/,
                 BGP::Rib::VpnTransport.new(bin: '/nonexistent/ip').resolve('10.255.0.3').error)
  end

  def test_the_config_block
    t = BGP::Rib::VpnTransport.from_config({ 'transport' => 'gre', 'tunnels' => { '10.255.0.3' => { 'gre' => 'gre-pe2' } } })
    assert_equal(['gre', { '10.255.0.3' => 'gre-pe2' }], [t.default, t.tunnels])
    assert_equal('mpls', BGP::Rib::VpnTransport.from_config(nil).default)
    e = assert_raise(ArgumentError) { BGP::Rib::VpnTransport.from_config({ 'transport' => 'ldp' }) }
    assert_equal('l3vpn: transport is mpls or gre, not "ldp"', e.message)
    e = assert_raise(ArgumentError) { BGP::Rib::VpnTransport.from_config({ 'tunnels' => { '10.255.0.3' => 'gre-pe2' } }) }
    assert_equal('l3vpn: tunnels: 10.255.0.3: name the device, { gre: DEVICE }, or the adjacency, { php: { via:, dev: } }', e.message)
  end

  def test_the_config_block_takes_php_adjacencies
    t = BGP::Rib::VpnTransport.from_config({ 'tunnels' => {
                                             '10.255.0.2' => { 'php' => { 'via' => '10.0.12.2', 'dev' => 'eth2' } },
                                             '10.255.0.5' => { 'php' => [{ 'via' => '10.0.15.2', 'dev' => 'eth5' },
                                                                         { 'via' => '10.0.16.2', 'dev' => 'eth6' }] }
                                           } })
    assert_equal({}, t.tunnels, 'no GRE tunnel')
    assert_equal({ '10.255.0.2' => [{ 'via' => '10.0.12.2', 'dev' => 'eth2' }],
                   '10.255.0.5' => [{ 'via' => '10.0.15.2', 'dev' => 'eth5' }, { 'via' => '10.0.16.2', 'dev' => 'eth6' }] }, t.php)
    bad = {
      { 'gre' => 'gre-pe2', 'php' => { 'via' => '10.0.12.2', 'dev' => 'eth2' } } =>
        'l3vpn: tunnels: 10.255.0.2: gre or php, not both',
      { 'php' => { 'via' => '10.0.12.2' } } => 'l3vpn: tunnels: 10.255.0.2: php: name the adjacency, { via: ADDRESS, dev: DEVICE }',
      { 'php' => { 'via' => 'p1', 'dev' => 'eth2' } } => 'l3vpn: tunnels: 10.255.0.2: php: via "p1" is not an address',
      { 'php' => true } => 'l3vpn: tunnels: 10.255.0.2: php: name the adjacency, { via: ADDRESS, dev: DEVICE }'
    }
    bad.each do |entry, message|
      e = assert_raise(ArgumentError) { BGP::Rib::VpnTransport.from_config({ 'tunnels' => { '10.255.0.2' => entry } }) }
      assert_equal(message, e.message)
    end
  end

  # --- IPv6, pull request 5: decision 6 -----------------------------------

  def test_a_mapped_next_hop_is_its_ipv4_address
    assert_equal('10.255.0.3', BGP::Rib::VpnTransport.unmap('::ffff:10.255.0.3'))
    assert_equal('10.255.0.3', BGP::Rib::VpnTransport.unmap('10.255.0.3'))
    assert_nil(BGP::Rib::VpnTransport.unmap('2001:db8::3'))
  end

  # Measured on l3vpn-lab: p1's eth1 and p2's eth1, MAC to link-local.
  def test_eui_64_from_a_mac
    assert_equal('fe80::a8c1:abff:fef2:d683', BGP::Rib::VpnTransport.eui64('aa:c1:ab:f2:d6:83'))
    assert_equal('fe80::a8c1:abff:fec6:25b7', BGP::Rib::VpnTransport.eui64('aa:c1:ab:c6:25:b7'))
    assert_equal('fe80::ff:fe00:1', BGP::Rib::VpnTransport.eui64('02:00:00:00:00:01'), 'the bit flipped back to 0')
  end
end
