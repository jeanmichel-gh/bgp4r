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

# EVPN over SRv6 through a gobgpd, docs/design/evpn-srv6.md pull
# request 2: two bgp4r speakers with the router between them, the shape
# of attr_set_gobgp_test.rb, eBGP on both sides.
#
# **GoBGP is a transit check here and not a reader of our SIDs.** Its
# client prints a path carrying an L2 Service TLV with next hop
# `fictitious` and no attributes, and cannot originate one (the spec's
# "Measured"), so nothing here asks GoBGP what it read. What the far
# speaker receives is the measurement: the Prefix-SID and the label
# fields byte for byte, the Route Target and the PMSI Tunnel, and the
# SID bgp4r's own receiving side composes from them.
#
# The four EVPN cases of `BGP::Fault::SRV6` go the same way, and what
# arrives is recorded per version in DID, since GoBGP does section 7's
# checks its own way or not at all (srv6_fault_gobgp_test.rb measured
# the L3 cases).
#
# SRV6_PROBE=1 prints what arrived instead of asserting.

require 'test/unit'
require 'bgp4r'
require 'bgp/gen'
require 'bgp/rib'
require 'test/functional/lab/lab_helper'

class EvpnSrv6GobgpTest < Test::Unit::TestCase

  NEAR_AS = 65001
  MID_AS  = 65002
  FAR_AS  = 65003

  G = LabHelper::Gobgpd

  SRV6 = { 'locator' => 'fc00:0:1::/48' }.freeze
  PE = 'fc00:0:1::1'

  class Catcher
    def updates ; @updates ||= [] ; end
    def update(msg) ; updates << msg if msg.is_a?(BGP::Update) ; end
  end

  # What the far speaker got per fault case: :absent, or [:kept, what
  # the Prefix-SID was] with :same for the octets sent (or none, where
  # none was sent), :none for none, or :changed. Measured with
  # SRV6_PROBE=1 on 2026-12-04. **Neither drops a route**, and neither
  # checks a transposition. They differ on one case, the SID Information
  # cut short, which RFC 9252 section 7 makes treat-as-withdraw: 4.10.0
  # takes the Prefix-SID off and passes the route on, attribute discard,
  # as srv6_fault_gobgp_test.rb measured for the L3 TLV; 3.23.0 passes
  # it on as it came, where for the L3 TLV it read the short SID
  # Information as whole.
  KEPT = {
    :srv6_evpn_transposition_too_long => [:kept, :same],
    :srv6_evpn_sid_info_short         => [:kept, :none],
    :srv6_evpn_l3_tlv                 => [:kept, :same],
    :srv6_evpn_type3_no_tlv           => [:kept, :same],
  }.freeze
  DID = {
    '4.10.0' => KEPT,
    '3.23.0' => KEPT.merge(:srv6_evpn_sid_info_short => [:kept, :same]),
  }.freeze

  def setup
    unless G.available?
      flunk('gobgpd is not installed') if ENV['LAB_REQUIRE_GOBGPD'] == '1'
      omit('gobgpd is not installed')
    end
    @version = G.version.to_s[/\d+\.\d+\.\d+/]
    @listeners = []
    @routers = []
  end

  def teardown
    puts "\n== gobgpd\n#{@routers.first.log}" if @routers.first && !passed?
    @routers.each(&:down)
    @listeners.each do |server, neighbor, thread|
      thread.kill if thread
      neighbor.close
      server.close unless server.closed?
    end
  rescue IOError, SystemCallError
  end

  def speaker(address, as, router_id, catcher = nil)
    server = TCPServer.new(address, 0)
    n = BGP::Neighbor.new(4, as, 180, router_id, '127.0.0.2', address)
    n.add_cap BGP::OPT_PARM::CAP::Mbgp.new(25, 70)
    n.add_observer(catcher) if catcher
    thread = Thread.new do
      begin
        while (s = server.accept)
          n.start_session(s)
        end
      rescue IOError, SystemCallError
      end
    end
    @listeners << [server, n, thread]
    [n, server.addr[1]]
  end

  def transit
    catcher = Catcher.new
    near, near_port = speaker('127.0.0.1', NEAR_AS, '0.0.0.1')
    far, far_port = speaker('127.0.0.3', FAR_AS, '0.0.0.3', catcher)
    router = G.new(:local => '127.0.0.2', :as => MID_AS, :router_id => '10.0.0.2', :peer => '127.0.0.1',
                   :peer_as => NEAR_AS, :port => near_port, :ipv6 => false, :families => [G::EVPN],
                   :peer2 => { :address => '127.0.0.3', :as => FAR_AS, :port => far_port })
    @routers << router
    router.up
    assert(wait_for { near.is_established? && far.is_established? }, "both sessions came up\n#{router.log}")
    [near, catcher]
  end

  def wait_for(timeout = 30)
    deadline = Time.now + timeout
    loop do
      return true if yield
      return false if Time.now > deadline
      sleep 0.2
    end
  end

  # Every EVPN route the far speaker has received, keyed by its NLRI
  # octets less the RD, which GoBGP keeps, so the key is the route's.
  def received(catcher)
    out = {}
    catcher.updates.each do |u|
      pa = u.path_attribute or next
      mp = pa[:mp_reach] or next
      mp.nlris.each { |n| out[key(n)] = pa }
    end
    out
  end

  def key(n) ; n.route.to_shex ; end

  # The 24-bit field: Label1 of a type 2, the PMSI Tunnel's of a type 3.
  def field(n, pa)
    n.route.respond_to?(:label1) ? n.route.label1.encode.unpack1('H6').to_i(16) : pa[:pmsi_tunnel]&.label_bits
  end

  def gen(type, start)
    BGP::Gen.new('family' => 'evpn', 'route_type' => type, 'start' => start, 'count' => 2, 'rd' => '65000:1',
                 'vrfs' => 2, 'route_target' => '65000:100', 'srv6' => SRV6,
                 'attributes' => { 'as_path' => [NEAR_AS], 'next_hop' => PE })
  end

  # **The case this file exists for**: RFC 9252 section 6's L2 Service
  # TLV crosses a router that has no SRv6, on types 2 and 3, with the
  # 24-bit fields it depends on.
  def test_srv6_routes_cross_the_router
    near, catcher = transit
    sent = {}
    [gen(2, '00:00:5e:00:53:01'), gen(3, 'fc00:0:1::1')].each do |g|
      g.updates.each do |u|
        sent_pa = BGP::Update.new(u.encode(BGP::Update::Info.new(true)).is_packed, BGP::Update::Info.new(true))
                             .path_attribute
        sent_pa[:mp_reach].nlris.each { |n| sent[key(n)] = [n, sent_pa] }
        near.send_message(u)
      end
    end
    assert_equal(8, sent.size, 'two routes per EVI, two EVIs, two route types')
    assert(wait_for { (sent.keys - received(catcher).keys).empty? },
           "the far speaker to receive all 8 (got #{received(catcher).size})\n#{@routers.first.log}")
    got = received(catcher)
    sent.each do |k, (n, pa)|
      g = got[k]
      assert_equal(pa[:prefix_sid].to_shex, g[:prefix_sid]&.to_shex, "#{n}: the Prefix-SID byte for byte")
      assert_equal(field(n, pa), field(n, g), "#{n}: the 24-bit field")
      assert_equal(pa[:extended_communities].to_shex, g[:extended_communities]&.to_shex, "#{n}: the Route Target")
      assert_equal(pa[:pmsi_tunnel]&.to_shex, g[:pmsi_tunnel]&.to_shex, "#{n}: the PMSI Tunnel")
      want = BGP::Rib::Srv6Service.of(pa, [field(n, pa)], l2: true)
      have = BGP::Rib::Srv6Service.of(g, [field(n, g)], l2: true)
      assert_equal(want.to_a, have.to_a, "#{n}: the SID the far side composes")
      assert_nil(have.invalid, n.to_s)
      assert_equal([[], []], [g.errors.collect(&:reason), g.undecoded.collect(&:reason)], "#{n}: no finding, no gap")
    end
    # Over eBGP GoBGP is the next hop, and it keeps the SID, which section
    # 2 says it SHOULD replace with its own; it has none to give.
    assert_equal(['127.0.0.2'], got.values.collect { |pa| pa[:mp_reach].nexthops }.uniq)
  end

  # BGP::Fault::SRV6's EVPN cases through the router, each on a route of
  # its own: a MAC per type 2 case, the one type 3.
  def test_the_evpn_fault_cases
    near, catcher = transit
    cases = BGP::Fault.srv6_catalog.select { |c| c[:route][:family] == :evpn }
    assert_equal(4, cases.size)
    keys = {}
    cases.each_with_index do |c, i|
      u = BGP::Fault.srv6_update(c[:name], :my_as => NEAR_AS, :next_hop => PE,
                                 :mac => format('00:00:5e:00:53:%02x', 0x10 + i))
      pa = BGP::Update.new(u.encode(BGP::Update::Info.new(true)).is_packed, BGP::Update::Info.new(true, :lenient))
                      .path_attribute
      keys[c[:name]] = [key(pa[:mp_reach].nlris.first), pa]
      near.send_message(u)
    end
    # A route GoBGP drops never comes, so the wait is for the ones that do
    # and then a little more.
    wait_for(10) { (keys.values.collect(&:first) - received(catcher).keys).empty? }
    sleep 2
    got = received(catcher)
    did = keys.to_h do |name, (k, pa)|
      g = got[k]
      v = if g.nil? then :absent
          elsif !g.has?(BGP::Prefix_sid) then [:kept, pa.has?(BGP::Prefix_sid) ? :none : :same]
          elsif pa.has?(BGP::Prefix_sid) && g[:prefix_sid].to_shex == pa[:prefix_sid].to_shex then [:kept, :same]
          else [:kept, :changed]
          end
      [name, v]
    end
    if ENV['SRV6_PROBE'] == '1'
      puts "gobgpd #{@version}"
      did.each { |n, v| puts format('%-36s %s', n, v.inspect) }
      return
    end
    want = DID[@version] or omit("measured against #{DID.keys.join(' and ')}, found #{@version}: re-measure before asserting")
    assert_equal(want, did)
  end
end
