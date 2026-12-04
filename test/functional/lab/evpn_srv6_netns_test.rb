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
require 'rbconfig'
require 'bgp/daemon'

# EVPN over SRv6 end to end, docs/design/evpn-srv6.md pull request 1:
# two bgp4rd PEs give MAC-VRF 100 its End.DT2U and End.DT2M SIDs, install
# them as local routes, send each other their type 2 and type 3 routes
# with the SRv6 L2 Service TLV, and drive a vtep4rd each, which carries
# the frames over SRv6. Nothing in the data plane is made by hand but the
# topology and the route to each locator.
#
#   h1 -- pe1 ====== pe2 -- h2        172.16.100.0/24, one bridge domain
#
# The Speakers run in this process over loopback, 127.0.0.1 and
# 127.0.0.2, each `ip` in its own PE's namespace (as srv6_pe_netns_test.rb);
# vtep4rd is the real program, run in each PE's namespace from a vtep4r
# checkout, with datalink-socket's.
#
# Root, and a vtep4r and a datalink-socket checkout: VTEP4R and
# DATALINK_LIB name them, else ../vtep4r and ../datalink-socket/lib
# beside this repository. Without either it omits itself, and with
# LAB_REQUIRE_VTEP4R=1, which CI sets, it fails instead.
#
# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
class TestBgpEvpnSrv6Netns < Test::Unit::TestCase

  P = 'bgp4r-es6'
  NODES = %w[h1 pe1 pe2 h2].freeze
  PORT = 17_956
  ROOT = File.expand_path('../../..', __dir__)
  STRUCTURE = { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 }.freeze

  def self.vtep4r
    ENV['VTEP4R'] || File.expand_path('../vtep4r', ROOT)
  end

  def self.datalink
    ENV['DATALINK_LIB'] || File.expand_path('../datalink-socket/lib', ROOT)
  end

  def self.usable?
    return @usable unless @usable.nil?
    @usable = system('ip', 'netns', 'add', "#{P}-probe", :out => File::NULL, :err => File::NULL) || false
    system('ip', 'netns', 'del', "#{P}-probe", :out => File::NULL, :err => File::NULL) if @usable
    @usable
  end

  def setup
    unless self.class.usable?
      flunk('a network namespace cannot be created') if ENV['LAB_REQUIRE_NETNS'] == '1'
      omit('a network namespace cannot be created, which needs root')
    end
    have = File.exist?(File.join(self.class.vtep4r, 'vxlan/vtep/srv6_edge.rb')) && File.directory?(self.class.datalink)
    unless have
      why = "no vtep4r with an SRv6 edge at #{self.class.vtep4r}, or no datalink-socket at #{self.class.datalink}"
      flunk(why) if ENV['LAB_REQUIRE_VTEP4R'] == '1'
      omit(why)
    end
    cleanup
    @dir = Dir.mktmpdir
    @log = Hash.new { |h, k| h[k] = [] }
    @vteps = []
    NODES.each do |n|
      sh!('ip', 'netns', 'add', "#{P}-#{n}")
      ns!(n, 'ip', 'link', 'set', 'lo', 'up')
    end
    link('h1e', 'h1', 'p1h', 'pe1')
    link('p1p2', 'pe1', 'p2p1', 'pe2')
    link('p2h', 'pe2', 'h2e', 'h2')
    ns!('h1', 'ip', 'link', 'set', 'h1e', 'address', '02:00:00:00:01:01')
    ns!('h2', 'ip', 'link', 'set', 'h2e', 'address', '02:00:00:00:01:02')
    ns!('h1', 'ip', 'addr', 'add', '172.16.100.1/24', 'dev', 'h1e')
    ns!('h2', 'ip', 'addr', 'add', '172.16.100.2/24', 'dev', 'h2e')
    ns!('pe1', 'ip', '-6', 'addr', 'add', 'fc00:12::1/64', 'dev', 'p1p2', 'nodad')
    ns!('pe2', 'ip', '-6', 'addr', 'add', 'fc00:12::2/64', 'dev', 'p2p1', 'nodad')
    # Each PE routes the other's locator, as an IGP would.
    ns!('pe1', 'ip', '-6', 'route', 'add', 'fc00:0:2::/48', 'via', 'fc00:12::2')
    ns!('pe2', 'ip', '-6', 'route', 'add', 'fc00:0:1::/48', 'via', 'fc00:12::1')
    sleep 1 # IPv6 addresses settle, with nodad, and the links come up
  end

  def teardown
    [@pe1, @pe2].compact.each(&:stop)
    Array(@vteps).each do |pid|
      Process.kill('TERM', pid) rescue nil
      Process.wait(pid) rescue nil
    end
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

  def runner(node)
    lambda do |argv|
      out = ::IO.popen(['ip', 'netns', 'exec', "#{P}-#{node}", *argv], :err => [:child, :out]) { |io| io.read }
      BGP::Rib::Fib::IpRoute::Result.new(argv, $?.exitstatus, out.to_s)
    end
  end

  def read(node, *argv)
    ::IO.popen(['ip', 'netns', 'exec', "#{P}-#{node}", *argv], :err => File::NULL) { |io| io.read }
  end

  def vtep_socket(n) ; File.join(@dir, "vtep#{n}.sock") ; end

  # vtep4rd on PE n: VNI 100 over SRv6 on the host port, sending from the
  # PE's IPv6 address, which bgp4rd gives as the routes' next hop.
  def vtep(n)
    file = File.join(@dir, "vtep#{n}.yml")
    File.write(file, "local: 127.0.0.1\nsocket: #{vtep_socket(n)}\nsrv6: { source: 'fc00:12::#{n}' }\n" \
                     "vnis:\n  - vni: 100\n    ports: [p#{n}h]\n    mode: evpn\n    encap: srv6\n")
    log = File.join(@dir, "vtep#{n}.log")
    @vteps << spawn({ 'DATALINK_LIB' => self.class.datalink }, 'ip', 'netns', 'exec', "#{P}-pe#{n}", RbConfig.ruby,
                    File.join(self.class.vtep4r, 'exe', 'vtep4rd'), '-f', file, :out => log, :err => log)
    wait_for("vtep4rd on pe#{n}", 10) { File.socket?(vtep_socket(n)) }
  end

  # bgp4rd on PE n: pe1 dials pe2.
  def pe(n)
    me, other = "127.0.0.#{n}", "127.0.0.#{3 - n}"
    neighbor = { 'address' => other, 'as' => 65_000, 'capabilities' => %w[as4_byte mbgp_l2vpn_evpn], 'srv6' => true,
                 'retry' => 1 }
    neighbor.merge!('connect' => true, 'port' => PORT) if n == 1
    config = { 'as' => 65_000, 'router_id' => "10.255.0.#{n}", 'state_file' => File.join(@dir, "pe#{n}.json"),
               'neighbors' => [neighbor],
               'macvrfs' => [{ 'vni' => 100, 'encapsulation' => 'srv6' }],
               'evpn' => { 'vtep' => vtep_socket(n) },
               'srv6' => { 'locator' => { 'prefix' => "fc00:0:#{n}::/48", 'structure' => STRUCTURE },
                           'next_hop' => "fc00:12::#{n}" } }
    config.merge!('listen_address' => me, 'port' => PORT) if n == 2
    BGP::Daemon::Speaker.new(config, :ip_runner => runner("pe#{n}"), :logger => ->(l, m) { @log[n] << "#{l} #{m}" })
  end

  def wait_for(what, timeout = 20)
    deadline = Time.now + timeout
    until yield
      flunk("timed out waiting for #{what}\n#{@log.values.flatten.last(30).join("\n")}") if Time.now > deadline
      sleep 0.1
    end
  end

  def ping(from, to)
    ns(from, 'ping', '-c', '1', '-W', '2', to)
  end

  def start
    vtep(1)
    vtep(2)
    @pe2 = pe(2).start
    @pe1 = pe(1).start
  end

  # Both PEs give MAC-VRF 100 its two SIDs, as local routes; each tells
  # its vtep4rd its own SIDs and the other PE's End.DT2M; and h1 pings h2.
  def test_h1_pings_h2_over_srv6
    start
    wait_for('each vtep4rd to flood to the other PE') do
      [[@pe1, 'fc00:12::2', 'fc00:0:2:e001::'], [@pe2, 'fc00:12::1', 'fc00:0:1:e001::']].all? do |s, pe, sid|
        (r = s.macvrfs.rows.first) && r['flood_sids'] == { pe => sid }
      end
    end
    assert_equal(['fc00:0:1:e000::', 'fc00:0:1:e001::'],
                 JSON.parse(read('pe1', 'ip', '-j', '-6', 'route', 'show', 'table', 'local', 'proto', 'bgp')).collect { |r| r['dst'] })
    assert_equal({ 'unicast' => 'fc00:0:1:e000::', 'bum' => 'fc00:0:1:e001::' }, @pe1.macvrfs.rows.first['sids'])
    assert(ping('h1', '172.16.100.2') || ping('h1', '172.16.100.2'), 'h1 pings h2 over SRv6')
    wait_for('h2 behind pe2 in pe1') { @pe1.macvrfs.mac_rows(100).any? { |r| r['mac'] == '02:00:00:00:01:02' && r['sid'] } }
    assert_equal('fc00:0:2:e000::', @pe1.macvrfs.mac_rows(100).find { |r| r['mac'] == '02:00:00:00:01:02' }['sid'],
                 "h2 behind pe2's End.DT2U SID")
    assert(ping('h2', '172.16.100.1'), 'and back')
  end

  # Decision 7: pe2's SIDs stop resolving at pe1 when its locator route
  # goes, the routes leave pe1's decision, and come back with it.
  def test_the_routes_leave_when_the_sids_stop_resolving
    start
    wait_for('pe1 to flood to pe2') { (r = @pe1.macvrfs.rows.first) && !r['flood_sids'].empty? }
    ns!('pe1', 'ip', '-6', 'route', 'del', 'fc00:0:2::/48')
    wait_for('pe2\'s type 3 out of pe1\'s decision', 10) { @pe1.macvrfs.rows.first['flood_sids'].empty? }
    ns!('pe1', 'ip', '-6', 'route', 'add', 'fc00:0:2::/48', 'via', 'fc00:12::2')
    wait_for('pe2\'s type 3 back', 10) { !@pe1.macvrfs.rows.first['flood_sids'].empty? }
  end
end
