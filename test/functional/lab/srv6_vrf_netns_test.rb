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
require 'json'
require 'bgp/rib'
require 'bgp/rib/l3vpn'

# Receiving SRv6 VPN routes, docs/design/srv6-services.md pull request 3,
# against a real kernel: four network namespaces, and packets that follow
# the routes Rib::L3vpn put in pe1's VRF.
#
#   ce1 -- pe1 ====== pe2 -- ce2        VRF A, table 100, on each PE
#
# pe1 is bgp4rd's side: a VpnTable fed with pe2's routes as a session
# would hand them over, and an L3vpn whose every `ip` runs in pe1's
# namespace. pe2's side is made by hand, its End.DT46 SID and its route
# back to pe1, since exporting is pull request 4. Each PE routes the
# other's locator statically, as an IGP would.
#
# No Docker and no router. It needs root, or any way to get
# CAP_NET_ADMIN, and omits itself without it unless LAB_REQUIRE_NETNS=1
# asks for a failure instead, as fib_test.rb does. A kernel without SRv6
# or VRFs omits too, and says which. About two seconds.
#
# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
class TestBgpSrv6VrfNetns < Test::Unit::TestCase

  P = 'bgp4r-s6'
  NODES = %w[ce1 pe1 pe2 ce2].freeze

  # pe2's locator and its End.DT46 SID for VRF A, function 0xe000, sent
  # transposed: the SID with the function zeroed and the function in the
  # label, as FRR sends its own (section 4).
  LOCATOR2 = 'fc00:0:2::/48'
  SID2 = 'fc00:0:2:e000::'
  SID1 = 'fc00:0:1:e000::'

  class << self
    def usable?
      return @usable unless @usable.nil?
      @usable = system('ip', 'netns', 'add', "#{P}-probe", :out => File::NULL, :err => File::NULL) || false
      system('ip', 'netns', 'del', "#{P}-probe", :out => File::NULL, :err => File::NULL) if @usable
      @usable
    end
  end

  def setup
    unless self.class.usable?
      flunk('a network namespace cannot be created') if ENV['LAB_REQUIRE_NETNS'] == '1'
      omit('a network namespace cannot be created, which needs root')
    end
    cleanup
    NODES.each do |n|
      sh!('ip', 'netns', 'add', "#{P}-#{n}")
      ns!(n, 'ip', 'link', 'set', 'lo', 'up')
      ns!(n, 'sysctl', '-qw', 'net.ipv4.ip_forward=1', 'net.ipv6.conf.all.forwarding=1')
      # The GitHub runner's rp_filter, on every node, so a run here is a
      # run there: ospflab's is 0, and that difference is what hid the
      # PEs' setting below until CI ran it.
      ns!(n, 'sysctl', '-qw', 'net.ipv4.conf.all.rp_filter=2', 'net.ipv4.conf.default.rp_filter=2')
    end
    link('c1', 'ce1', 'p1c', 'pe1')
    link('p1p2', 'pe1', 'p2p1', 'pe2')
    link('p2c', 'pe2', 'c2', 'ce2')
    ns!('pe1', 'ip', '-6', 'addr', 'add', 'fc00:12::1/64', 'dev', 'p1p2', 'nodad')
    ns!('pe2', 'ip', '-6', 'addr', 'add', 'fc00:12::2/64', 'dev', 'p2p1', 'nodad')
    ns!('pe1', 'ip', '-6', 'route', 'add', LOCATOR2, 'via', 'fc00:12::2')
    ns!('pe2', 'ip', '-6', 'route', 'add', 'fc00:0:1::/48', 'via', 'fc00:12::1')
    %w[pe1 pe2].each do |pe|
      # Reverse path filtering off on a PE, before its devices exist so
      # they take it: with rp_filter 2, the GitHub runner's default, the
      # IPv4 packet End.DT46 decapsulates into the VRF is dropped and the
      # SID counts it under errors (measured: run 46776239728, and here
      # with the runner's setting). The lab sets it, as it sets
      # strict_mode; docs/daemon.md says so.
      ns!(pe, 'sysctl', '-qw', 'net.ipv4.conf.all.rp_filter=0', 'net.ipv4.conf.default.rp_filter=0')
      # The VRF device first: net.vrf.strict_mode exists only once the vrf
      # module is loaded, and making the device is what loads it. The CI
      # runner had it unloaded and the sysctl failed; a machine running a
      # VRF already passes either way.
      vrf_ok = ns(pe, 'ip', 'link', 'add', 'A', 'type', 'vrf', 'table', '100')
      omit('this kernel has no VRF devices') unless vrf_ok
      ns!(pe, 'sysctl', '-qw', 'net.vrf.strict_mode=1')
      ns!(pe, 'ip', 'link', 'set', 'A', 'up')
    end
    ns!('pe1', 'ip', 'link', 'set', 'p1c', 'master', 'A')
    ns!('pe2', 'ip', 'link', 'set', 'p2c', 'master', 'A')
    address('ce1', 'c1', '192.168.1.2/24', '2001:db8:1::2/64')
    address('pe1', 'p1c', '192.168.1.1/24', '2001:db8:1::1/64')
    address('pe2', 'p2c', '192.168.2.1/24', '2001:db8:2::1/64')
    address('ce2', 'c2', '192.168.2.2/24', '2001:db8:2::2/64')
    ns!('ce1', 'ip', 'route', 'add', 'default', 'via', '192.168.1.1')
    ns!('ce1', 'ip', '-6', 'route', 'add', 'default', 'via', '2001:db8:1::1')
    ns!('ce2', 'ip', 'route', 'add', 'default', 'via', '192.168.2.1')
    ns!('ce2', 'ip', '-6', 'route', 'add', 'default', 'via', '2001:db8:2::1')
    # pe2 by hand: its SID, decapsulating into VRF A (measured on the
    # VRF device, not lo, in the spec), and its routes back to pe1's SID.
    unless ns('pe2', 'ip', '-6', 'route', 'add', SID2, 'encap', 'seg6local', 'action', 'End.DT46',
              'vrftable', '100', 'count', 'dev', 'A')
      omit('this kernel has no SRv6 End.DT46')
    end
    ns!('pe2', 'ip', 'route', 'add', 'vrf', 'A', '192.168.1.0/24', 'encap', 'seg6', 'mode', 'encap',
        'segs', SID1, 'dev', 'p2p1')
    ns!('pe2', 'ip', '-6', 'route', 'add', 'vrf', 'A', '2001:db8:1::/64', 'encap', 'seg6', 'mode', 'encap',
        'segs', SID1, 'dev', 'p2p1')
    ns!('pe1', 'ip', '-6', 'route', 'add', SID1, 'encap', 'seg6local', 'action', 'End.DT46',
        'vrftable', '100', 'dev', 'A')
    sleep 1 # IPv6 addresses settle, with nodad, and the links come up
    @table = BGP::Rib::VpnTable.new(local_as: 65000, router_id: '10.255.0.1')
    @l3vpn = BGP::Rib::L3vpn.new(
      vpn_table: @table, local_as: 65000, router_id: '10.255.0.1',
      vrfs: BGP::Rib::Vrf.list([{ 'name' => 'A', 'table' => 100, 'import' => ['65000:100'] }]),
      transport: BGP::Rib::VpnTransport.new(runner: runner('pe1')),
      fib: BGP::Rib::VrfFib.new(runner: ->(argv) { @sent << argv.join(' ') ; runner('pe1').call(argv) }))
    @sent = []
  end

  def teardown
    cleanup
  end

  def cleanup
    NODES.each { |n| sh('ip', 'netns', 'del', "#{P}-#{n}") }
  end

  def sh(*argv) ; system(*argv, :out => File::NULL, :err => File::NULL) ; end
  def sh!(*argv) ; assert(sh(*argv), argv.join(' ')) ; end
  def ns(node, *argv) ; sh('ip', 'netns', 'exec', "#{P}-#{node}", *argv) ; end
  def ns!(node, *argv) ; assert(ns(node, *argv), "#{node}: #{argv.join(' ')}") ; end

  def link(a, an, b, bn)
    sh!('ip', 'link', 'add', a, 'netns', "#{P}-#{an}", 'type', 'veth', 'peer', 'name', b, 'netns', "#{P}-#{bn}")
    ns!(an, 'ip', 'link', 'set', a, 'up')
    ns!(bn, 'ip', 'link', 'set', b, 'up')
  end

  def address(node, dev, v4, v6)
    ns!(node, 'ip', 'addr', 'add', v4, 'dev', dev)
    ns!(node, 'ip', '-6', 'addr', 'add', v6, 'dev', dev, 'nodad')
  end

  # Every `ip` L3vpn and VpnTransport run, run in node's namespace.
  def runner(node)
    lambda do |argv|
      full = ['ip', 'netns', 'exec', "#{P}-#{node}", *argv]
      out = ::IO.popen(full, :err => [:child, :out]) { |io| io.read }
      BGP::Rib::Fib::IpRoute::Result.new(argv, $?.exitstatus, out.to_s)
    end
  end

  def read(node, *argv)
    ::IO.popen(['ip', 'netns', 'exec', "#{P}-#{node}", *argv], :err => File::NULL) { |io| io.read }
  end

  # pe2's routes as a session would hand them to the VPN table: VPN-IPv4
  # and VPN-IPv6 for the same SID, transposed, next hop pe2's address.
  def receive(sid: 'fc00:0:2::', label: 0xe0000, structure: [32, 16, 16, 0, 16, 48])
    psid = BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l3_service.new(
      BGP::Prefix_sid::Srv6_sid_information.new(sid, 'End.DT46', BGP::Prefix_sid::Srv6_sid_structure.new(*structure))))
    peer = BGP::Rib::Peer.new(:address => 'fc00:12::2', :remote_as => 65000, :router_id => '10.255.0.2', :local_as => 65000)
    { 1 => '192.168.2.0/24', 2 => '2001:db8:2::/64' }.each do |afi, prefix|
      pa = BGP::Path_attribute.new(
        BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100),
        BGP::Mp_reach.new(:afi => afi, :safi => 128, :nexthop => ['fc00:12::2'],
                          :nlris => [{ :prefix => prefix, :rd => [65000, 2], :label => label }]),
        BGP::Extended_communities.new(BGP::Route_target.new(65000, 100)), psid)
      u = BGP::Update.new(BGP::Update.new(pa).encode)
      @table.apply('fc00:12::2', BGP::Rib::PeerAdapter.vpn_operations(u, peer))
    end
  end

  # A ping that has to cross, with the kernel's state in the failure: a
  # CI runner's kernel is not ospflab's, and a bare `false` says nothing
  # about which half lost the packet.
  def assert_ping(what, *args)
    return assert(true) if ping(*args)
    flunk("#{what}: no reply\n#{diagnose}")
  end

  def diagnose
    sys = %w[net.vrf.strict_mode net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter
             net.ipv6.conf.all.seg6_enabled net.ipv6.conf.all.forwarding net.ipv4.ip_forward
             net.ipv4.conf.all.forwarding]
    out = ["kernel #{`uname -r`.strip}"]
    %w[pe1 pe2].each do |pe|
      out << "== #{pe}"
      out << sys.collect { |k| "#{k}=#{read(pe, 'sysctl', '-n', k).strip}" }.join(' ')
      out << read(pe, 'ip', '-s', '-6', 'route', 'show', 'proto', 'all').lines.grep(/seg6/).join
      out << read(pe, 'ip', '-s', '-6', 'route').lines.grep(/seg6local/).join
      out << "vrf A: " + read(pe, 'ip', 'route', 'show', 'vrf', 'A').lines.join(' | ')
      out << "vrf A v6: " + read(pe, 'ip', '-6', 'route', 'show', 'vrf', 'A').lines.join(' | ')
      out << "links: " + read(pe, 'ip', '-br', 'link').lines.join(' | ')
      out << "rp_filter per dev: " + read(pe, 'sh', '-c', 'grep . /proc/sys/net/ipv4/conf/*/rp_filter').lines.join(' ')
      out << "snmp6 Ip6InNoRoutes/Discards: " + read(pe, 'sh', '-c', 'grep -E "Ip6InNoRoutes|Ip6InDiscards|Ip6InAddrErrors|Ip6InHdrErrors|Ip6OutNoRoutes" /proc/net/snmp6').lines.join(' ')
      out << "ipv4 stats: " + read(pe, 'sh', '-c', 'grep -A1 "^Ip:" /proc/net/snmp').lines.join(' ')
    end
    out.join("\n")
  end

  def ping(*args)
    ns('ce1', 'ping', *args, '-c', '2', '-W', '1', '-i', '0.2')
  end

  def sid_packets(node, sid)
    # The counter is inside the encap: {"encap":{"encap_type":"seg6local",
    # ...,"stats64":{"packets":0,...}}} (iproute2 6.19, measured).
    r = JSON.parse(read(node, 'ip', '-s', '-j', '-6', 'route', 'show', sid)).first || {}
    ((r['encap'] || {})['stats64'] || {})['packets'].to_i
  end

  # The receive half end to end: the routes go in pe1's VRF toward pe2's
  # SID, through the route to pe2's locator, and ce1 reaches ce2 in both
  # families, counted by pe2's SID.
  def test_pings_cross_the_routes_l3vpn_installed
    receive
    @l3vpn.start
    rows = @l3vpn.rows('A')
    assert_equal([true, true], rows.collect { |r| r['installed'] }, rows.inspect)
    assert_equal([%w[srv6 fc00:0:2:e000:: fc00:12::2 p1p2]] * 2,
                 rows.collect { |r| r.values_at('transport', 'sid', 'gateway', 'dev') })
    v4 = JSON.parse(read('pe1', 'ip', '-j', 'route', 'show', 'vrf', 'A', 'proto', 'bgp')).first
    assert_equal({ 'encap_type' => 'seg6', 'mode' => 'encap', 'segs' => [SID2] }, v4['encap'])
    assert_ping('IPv4 from ce1 to ce2', '192.168.2.2')
    assert_ping('IPv6 from ce1 to ce2', '-6', '2001:db8:2::2')
    assert_operator(sid_packets('pe2', SID2), :>=, 4, "pe2's SID decapsulated what was sent to it")
    # Each sync reads the VRF back and forgets a route the kernel does
    # not hold as sent (VrfFib.same?), so a read back that disagreed
    # would send both routes again here.
    @sent.clear
    @l3vpn.sync!
    assert_equal([], @sent.grep(/ replace /), 'what the kernel holds reads back as what was sent')
  end

  # Section 5, the resolvability check, against the kernel: with pe2's
  # locator unroutable the routes come out, and with only a default
  # route they stay out (question 3 of the spec).
  def test_a_sid_the_kernel_cannot_reach_is_not_installed
    receive
    @l3vpn.start
    assert_equal(2, @l3vpn.rows('A').count { |r| r['installed'] })
    ns!('pe1', 'ip', '-6', 'route', 'del', LOCATOR2)
    @l3vpn.sync!
    assert_equal([false, false], @l3vpn.rows('A').collect { |r| r['installed'] })
    assert_equal('', read('pe1', 'ip', 'route', 'show', 'vrf', 'A', 'proto', 'bgp').strip)
    assert_match(/\Ano route to SID fc00:0:2:e000::/, @l3vpn.rows('A').first['error'])
    ns!('pe1', 'ip', '-6', 'route', 'add', 'default', 'via', 'fc00:12::2')
    @l3vpn.sync!
    assert_equal('SID fc00:0:2:e000:: is reached only by the default route', @l3vpn.rows('A').first['error'])
    assert(!ping('192.168.2.2'), 'no route in the VRF, no ping')
    ns!('pe1', 'ip', '-6', 'route', 'add', LOCATOR2, 'via', 'fc00:12::2')
    @l3vpn.sync!
    assert_ping('back once the locator is routed', '192.168.2.2')
  end

  # The SID moves (a function changes, as the srv6_sid_moves behaviour of
  # the spec will do): the route is replaced toward the new one.
  def test_a_new_sid_replaces_the_route
    receive
    @l3vpn.start
    ns!('pe2', 'ip', '-6', 'route', 'add', 'fc00:0:2:e001::', 'encap', 'seg6local', 'action', 'End.DT46',
        'vrftable', '100', 'count', 'dev', 'A')
    receive(label: 0xe0010)
    @l3vpn.sync!
    v4 = JSON.parse(read('pe1', 'ip', '-j', 'route', 'show', 'vrf', 'A', 'proto', 'bgp')).first
    assert_equal(['fc00:0:2:e001::'], v4['encap']['segs'])
    assert_ping('toward the new SID', '192.168.2.2')
    assert_operator(sid_packets('pe2', 'fc00:0:2:e001::'), :>=, 2)
  end
end
