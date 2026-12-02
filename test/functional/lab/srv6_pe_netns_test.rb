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
require 'tmpdir'
require 'fileutils'
require 'bgp/daemon'

# Two bgp4rd PEs over SRv6, docs/design/srv6-services.md pull request 4:
# each gives its VRF a SID from its own locator, installs it, and sends
# its routes the SRv6 way, and each installs the other's toward that SID.
# Nothing in the data plane is made by hand but the topology.
#
#   ce1 -- pe1 ====== pe2 -- ce2        VRF A, table 100, on each PE
#
# The two Speakers run in this process and talk BGP over loopback, on
# 127.0.0.1 and 127.0.0.2; every `ip` each one runs goes into its own
# PE's network namespace, through the Speaker's ip_runner. So the
# control plane is a real session and the data plane a real kernel, and
# the pings say the two agree. Each PE routes the other's locator
# statically, as an IGP would.
#
# Root, as fib_test.rb and srv6_vrf_netns_test.rb; a kernel with no VRF
# devices, no SRv6 or no MPLS omits it and says which. About 8 seconds.
#
# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
class TestBgpSrv6PeNetns < Test::Unit::TestCase

  P = 'bgp4r-s6pe'
  NODES = %w[ce1 pe1 pe2 ce2].freeze
  PORT = 17_952
  STRUCTURE = { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 }.freeze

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
    @dir = Dir.mktmpdir
    @log = Hash.new { |h, k| h[k] = [] }
    NODES.each do |n|
      sh!('ip', 'netns', 'add', "#{P}-#{n}")
      ns!(n, 'ip', 'link', 'set', 'lo', 'up')
      ns!(n, 'sysctl', '-qw', 'net.ipv4.ip_forward=1', 'net.ipv6.conf.all.forwarding=1')
      # The GitHub runner's rp_filter, so a run here is a run there.
      ns!(n, 'sysctl', '-qw', 'net.ipv4.conf.all.rp_filter=2', 'net.ipv4.conf.default.rp_filter=2')
    end
    link('c1', 'ce1', 'p1c', 'pe1')
    link('p1p2', 'pe1', 'p2p1', 'pe2')
    link('p2c', 'pe2', 'c2', 'ce2')
    ns!('pe1', 'ip', '-6', 'addr', 'add', 'fc00:12::1/64', 'dev', 'p1p2', 'nodad')
    ns!('pe2', 'ip', '-6', 'addr', 'add', 'fc00:12::2/64', 'dev', 'p2p1', 'nodad')
    ns!('pe1', 'ip', '-6', 'route', 'add', 'fc00:0:2::/48', 'via', 'fc00:12::2')
    ns!('pe2', 'ip', '-6', 'route', 'add', 'fc00:0:1::/48', 'via', 'fc00:12::1')
    %w[pe1 pe2].each do |pe|
      # Reverse path filtering off on a PE, before its devices exist:
      # with rp_filter 2, the runner's default, End.DT4 and End.DT46 drop
      # the IPv4 packet they decapsulate (srv6_vrf_netns_test.rb).
      ns!(pe, 'sysctl', '-qw', 'net.ipv4.conf.all.rp_filter=0', 'net.ipv4.conf.default.rp_filter=0')
      # Each VRF also has a label (l3vpn: labels), whose route the
      # exporter needs before it sends anything.
      sh('modprobe', 'mpls_router')
      omit('this kernel has no MPLS') unless ns(pe, 'sysctl', '-qw', 'net.mpls.platform_labels=100000')
      omit('this kernel has no VRF devices') unless ns(pe, 'ip', 'link', 'add', 'A', 'type', 'vrf', 'table', '100')
      # After the device: net.vrf.strict_mode exists only once the vrf
      # module is loaded, and making a VRF device loads it (the CI runner
      # had it unloaded; see srv6_vrf_netns_test.rb).
      ns!(pe, 'sysctl', '-qw', 'net.vrf.strict_mode=1')
      ns!(pe, 'ip', 'link', 'set', 'A', 'up')
    end
    ns!('pe1', 'ip', 'link', 'set', 'p1c', 'master', 'A')
    ns!('pe2', 'ip', 'link', 'set', 'p2c', 'master', 'A')
    address('ce1', 'c1', '192.168.1.2/24', '2001:db8:1::2/64')
    address('pe1', 'p1c', '192.168.1.1/24', '2001:db8:1::1/64')
    address('pe2', 'p2c', '192.168.2.1/24', '2001:db8:2::1/64')
    address('ce2', 'c2', '192.168.2.2/24', '2001:db8:2::2/64')
    %w[ce1 ce2].each_with_index do |ce, i|
      ns!(ce, 'ip', 'route', 'add', 'default', 'via', "192.168.#{i + 1}.1")
      ns!(ce, 'ip', '-6', 'route', 'add', 'default', 'via', "2001:db8:#{i + 1}::1")
    end
    probe = ['ip', '-6', 'route', 'add', 'fc00:0:1::ffff', 'encap', 'seg6local', 'action', 'End.DT46', 'vrftable', '100', 'dev', 'A']
    omit('this kernel has no SRv6 End.DT46') unless ns('pe1', *probe)
    ns!('pe1', 'ip', '-6', 'route', 'del', 'fc00:0:1::ffff')
    sleep 1 # IPv6 addresses settle, with nodad, and the links come up
  end

  def teardown
    [@pe1, @pe2].compact.each(&:stop)
    cleanup
    FileUtils.remove_entry(@dir) if @dir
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

  def runner(node)
    lambda do |argv|
      out = ::IO.popen(['ip', 'netns', 'exec', "#{P}-#{node}", *argv], :err => [:child, :out]) { |io| io.read }
      BGP::Rib::Fib::IpRoute::Result.new(argv, $?.exitstatus, out.to_s)
    end
  end

  def read(node, *argv)
    ::IO.popen(['ip', 'netns', 'exec', "#{P}-#{node}", *argv], :err => File::NULL) { |io| io.read }
  end

  CAPS = ['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast', 'mbgp_ipv6_mpls_vpn_unicast',
          { 'extended_nexthop' => [1, 128, 2] }].freeze

  # One PE: n is 1 or 2. pe1 dials pe2.
  def pe(n, srv6: {})
    me, other = "127.0.0.#{n}", "127.0.0.#{3 - n}"
    neighbor = { 'address' => other, 'as' => 65_000, 'capabilities' => CAPS, 'srv6' => true, 'retry' => 1 }
    neighbor.merge!('connect' => true, 'port' => PORT) if n == 1
    config = { 'as' => 65_000, 'router_id' => "10.255.0.#{n}", 'state_file' => File.join(@dir, "pe#{n}.json"),
               'neighbors' => [neighbor],
               'vrfs' => [{ 'name' => 'A', 'table' => 100, 'rd' => "65000:#{n}",
                            'import' => ['65000:100'], 'export' => ['65000:100'] }],
               'l3vpn' => { 'labels' => { 'start' => 24_000, 'size' => 10 } },
               'srv6' => { 'locator' => { 'prefix' => "fc00:0:#{n}::/48", 'structure' => STRUCTURE },
                           'next_hop' => "fc00:12::#{n}" }.merge(srv6) }
    config.merge!('listen_address' => me, 'port' => PORT) if n == 2
    BGP::Daemon::Speaker.new(config, :ip_runner => runner("pe#{n}"), :logger => ->(l, m) { @log[n] << "#{l} #{m}" })
  end

  def start(**opts)
    @pe2 = pe(2, **opts).start
    @pe1 = pe(1, **opts).start
  end

  def wait_for(what, timeout = 15)
    deadline = Time.now + timeout
    until yield
      flunk("timed out waiting for #{what}\npe1: #{@log[1].last(8).join("\n")}\npe2: #{@log[2].last(8).join("\n")}") if Time.now > deadline
      sleep 0.1
    end
  end

  def installed(speaker)
    speaker.vrf_route_rows('A').select { |r| r['installed'] }.collect { |r| r['prefix'] }.sort
  end

  def ping(*args)
    ns('ce1', 'ping', *args, '-c', '2', '-W', '1', '-i', '0.2')
  end

  # The whole of pull request 4: each PE's SID in its kernel, its routes
  # sent with it, and the far PE's routes toward it, then pings.
  def test_two_pes_reach_each_other_over_srv6
    start
    wait_for('both VRFs to install the other PE\'s routes') do
      installed(@pe1).include?('192.168.2.0/24') && installed(@pe2).include?('192.168.1.0/24') &&
        installed(@pe1).include?('2001:db8:2::/64') && installed(@pe2).include?('2001:db8:1::/64')
    end
    assert_equal([['fc00:0:1:e000::', 'End.DT46', 'A', 'installed']],
                 @pe1.srv6.rows.collect { |r| r.values_at('sid', 'behavior', 'vrf', 'state') })
    sid2 = JSON.parse(read('pe2', 'ip', '-j', '-6', 'route', 'show', 'fc00:0:2:e000::')).first
    assert_equal({ 'encap_type' => 'seg6local', 'action' => 'End.DT46', 'vrftable' => '100' },
                 sid2['encap'].slice('encap_type', 'action', 'vrftable'), "pe2's SID, which bgp4rd installed")
    r = @pe1.vrf_route_rows('A').find { |x| x['prefix'] == '192.168.2.0/24' }
    assert_equal(['srv6', 'fc00:0:2:e000::', 'fc00:12::2', 'p1p2'], r.values_at('transport', 'sid', 'gateway', 'dev'))
    v = @pe1.vpn_rows.find { |x| x['prefix'] == '192.168.2.0/24' && x['peer'] }
    assert_equal(['fc00:12::2', [0xe0000], true], [v['next_hop'], v['labels'], v['srv6']['transposed']],
                 'transposed, the function in the label (RFC 9252 section 4)')
    assert(ping('192.168.2.2'), 'IPv4 from ce1 to ce2')
    assert(ping('-6', '2001:db8:2::2'), 'IPv6 from ce1 to ce2')
  end

  # Sections 5.1 and 5.2: the whole SID and label 3, read and installed
  # the same by the other PE.
  def test_without_transposition
    start(srv6: { 'transposition' => false })
    wait_for('pe1 to install pe2\'s route') { installed(@pe1).include?('192.168.2.0/24') && installed(@pe2).include?('192.168.1.0/24') }
    v = @pe1.vpn_rows.find { |x| x['prefix'] == '192.168.2.0/24' && x['peer'] }
    assert_equal([[3], false, 'fc00:0:2:e000::'], [v['labels'], v['srv6']['transposed'], v['srv6']['sid']])
    assert(ping('192.168.2.2'))
  end

  # A SID removed by hand is put back, and the route that names it is
  # withdrawn meanwhile from nobody: the next sync restores it first.
  def test_a_sid_removed_by_hand_comes_back
    start
    wait_for('the routes') { installed(@pe1).include?('192.168.2.0/24') && installed(@pe2).include?('192.168.1.0/24') }
    ns!('pe2', 'ip', '-6', 'route', 'del', 'fc00:0:2:e000::')
    @pe2.l3vpn.sync!
    assert_equal('installed', @pe2.srv6.rows.first['state'])
    assert(ping('192.168.2.2'))
  end
end
