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
require 'stringio'
require 'tmpdir'
require 'fileutils'
require 'socket'
require 'bgp/daemon'

# A bgp4rd and a library BGP::Neighbor on loopback, the neighbor sending
# VPN-IPv4 routes (AFI 1 / SAFI 128): docs/design/l3vpn-pe.md, pull
# request 1. The daemon dials, as a PE dials its peer, so the session
# takes the daemon's own path, run_session, where the VPN table is
# attached.
class BGP_Vpn_Daemon_Functional_Test < Test::Unit::TestCase

  PORT = 17_941

  def setup
    @dir = Dir.mktmpdir
    @listener = TCPServer.new('127.0.0.1', PORT)
  end

  def teardown
    @peer.close if @peer
    @server.stop if @server
  ensure
    @listener.close if @listener
    FileUtils.remove_entry(@dir) if @dir
  end

  # bgp4rd, dialing our listener, with these capabilities.
  def daemon(caps, extra = {})
    err = StringIO.new
    @server = BGP::Daemon::Server.new(StringIO.new, err)
    config = BGP::Daemon::Server.with_defaults(
      { 'as' => 65_000, 'router_id' => '10.255.0.1', 'state_file' => File.join(@dir, 'state.json'),
        'neighbors' => [{ 'address' => '127.0.0.1', 'as' => 65_000, 'connect' => true, 'port' => PORT,
                          'retry' => 1, 'description' => 'pe2', 'capabilities' => caps }] }.merge(extra))
    assert_not_nil(@server.build(config, :socket => File.join(@dir, 'bgp4rd.sock')),
                   "bgp4rd did not start: #{err.string}")
  end

  # Our side: a library Neighbor on the socket bgp4rd opened.
  def peer(vpn: true)
    sock = @listener.accept
    @peer = BGP::Neighbor.new(:my_as => 65_000, :id => '10.255.0.3',
                              :remote_addr => '127.0.0.1', :local_addr => '127.0.0.1')
    @peer.capability :as4_byte
    @peer.capability :mbgp_ipv4_mpls_vpn_unicast if vpn
    Thread.new { @peer.start(:session => sock, :timeout => 10) }
    wait_for('the session to come up') { @peer.is_established? }
  end

  def call(method, params = {})
    c = BGP::Daemon::Client.new(@server.api.path)
    c.call(method, params)
  ensure
    c.close if c
  end

  def wait_for(what, timeout = 10)
    deadline = Time.now + timeout
    until yield
      flunk("timed out waiting for #{what}") if Time.now > deadline
      sleep 0.05
    end
  end

  def announce(*nlris, rt: [65_000, 100])
    @peer.send_message(BGP::Update.new(BGP::Path_attribute.new(
      BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100),
      BGP::Mp_reach.new(:safi => 128, :nexthop => ['10.255.0.3'], :nlris => nlris),
      BGP::Extended_communities.new(BGP::Route_target.new(*rt)))))
  end

  def withdraw(*nlris)
    @peer.send_message(BGP::Update.new(BGP::Path_attribute.new(
      BGP::Mp_unreach.new(:safi => 128, :nlris => nlris.collect { |n| n.merge(:compatibility => '800000') }))))
  end

  def rows
    call('show.vpn', 'limit' => 100)['rows']
  end

  def test_the_vpn_routes_a_peer_sends_are_in_show_vpn
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'])
    peer
    announce({ :prefix => '192.168.2.0/30', :rd => [65_000, 1], :label => 24_001 },
             { :prefix => '192.168.2.0/30', :rd => [65_000, 2], :label => 24_002 })
    wait_for('two VPN routes') { call('show.vpn')['total'] == 2 }
    a, b = rows
    assert_equal(['65000:1', '192.168.2.0/30', '127.0.0.1', '10.255.0.3', [24_001], ['65000:100'], true],
                 a.values_at('rd', 'prefix', 'peer', 'next_hop', 'labels', 'route_targets', 'best'))
    assert_equal(['65000:2', [24_002]], b.values_at('rd', 'labels'),
                 'the same prefix under another RD is another route (RFC 4364 section 4.1)')
    assert_equal(0, call('show.rib')['total'], 'and none of it is unicast')

    withdraw({ :prefix => '192.168.2.0/30', :rd => [65_000, 1] })
    wait_for('the withdrawal') { call('show.vpn')['total'] == 1 }
    assert_equal(['65000:2'], rows.collect { |r| r['rd'] })

    @peer.close
    @peer = nil
    wait_for('the closed session to take its routes (RFC 4271 section 6)') { call('show.vpn')['total'] == 0 }
  end

  # RFC 4364 section 4.3.4: both speakers must advertise the capability.
  def test_a_peer_that_did_not_send_the_capability_is_not_read
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'])
    peer(vpn: false)
    announce({ :prefix => '192.168.2.0/30', :rd => [65_000, 1], :label => 24_001 })
    sleep 1
    assert_equal(0, call('show.vpn')['total'])
  end

  # Pull request 2, through a real session: the VRF takes the route its
  # Import Target matches and not the other. With no such VRF device on
  # this machine (the lab makes it), nothing is installed, and both
  # show.vrfs and show.vrf say why.
  VRF = 'bgp4r-test-none'

  def test_a_vrf_imports_by_route_target_and_says_why_it_installs_nothing
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'],
           'vrfs' => [{ 'name' => VRF, 'table' => 4242, 'import' => ['65000:100'] }])
    peer
    announce({ :prefix => '192.168.2.0/30', :rd => [65_000, 1], :label => 24_001 })
    announce({ :prefix => '10.9.0.0/16', :rd => [65_000, 9], :label => 24_009 }, rt: [65_000, 999])
    wait_for('both VPN routes') { call('show.vpn')['total'] == 2 }
    wait_for('the VRF to import its route') { call('show.vrf', 'vrf' => VRF)['total'] == 1 }
    r = call('show.vrf', 'vrf' => VRF)['rows'].first
    assert_equal([VRF, '192.168.2.0/30', '65000:1', '10.255.0.3', [24_001], false],
                 r.values_at('vrf', 'prefix', 'rd', 'next_hop', 'vpn_labels', 'installed'))
    assert_match(/\Ano VRF device #{VRF}: /, r['error'])
    v = call('show.vrfs')['rows'].first
    assert_equal([VRF, 4242, ['65000:100'], 'unusable', 1, 0],
                 v.values_at('name', 'table', 'import', 'device', 'routes', 'installed'))
    assert_equal(2, call('show.vpn')['total'], 'the VPN table keeps both')
    shell = BGP::Daemon::Shell.new(BGP::Daemon::Client.new(@server.api.path))
    assert_match(/^#{VRF} +4242 +- +65000:100 +1 +0  no VRF device/, shell.execute('show vrf').text)
    assert_match(/^ +192\.168\.2\.0\/30 +10\.255\.0\.3 /, shell.execute("show vrf #{VRF}").text)
  end

  # Pull request 3: an exporting VRF gets its label. With no VRF device
  # here it sends nothing, and show.vpn_labels says why: a label nothing
  # pops would drop the far PE's traffic. The lab test sends for real.
  def test_an_exporting_vrf_without_its_device_sends_nothing
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'],
           'vrfs' => [{ 'name' => VRF, 'table' => 4242, 'rd' => '65000:1', 'import' => ['65000:100'],
                        'export' => ['65000:100'], 'prefixes' => ['172.16.1.0/24'] }],
           'l3vpn' => { 'labels' => { 'start' => 24_000, 'size' => 100 } })
    got = []
    peer
    @peer.add_observer(Class.new { define_method(:update) { |m| got << m if m.is_a?(BGP::Update) } }.new)
    wait_for('the label row') { call('show.vpn_labels')['total'] == 1 }
    r = call('show.vpn_labels')['rows'].first
    assert_equal([24_000, VRF, false], r.values_at('label', 'vrf', 'installed'))
    assert_match(/\Ano VRF device #{VRF}: /, r['error'])
    sleep 1
    assert_equal([], got.select { |u| u.path_attribute&.has?(BGP::Mp_reach) })
    assert_equal(0, call('show.vpn')['total'])
  end

  def test_an_exporting_vrf_needs_a_label_block
    err = StringIO.new
    @server = BGP::Daemon::Server.new(StringIO.new, err)
    config = BGP::Daemon::Server.with_defaults(
      { 'as' => 65_000, 'router_id' => '10.255.0.1', 'state_file' => File.join(@dir, 'state.json'),
        'neighbors' => [], 'vrfs' => [{ 'name' => VRF, 'table' => 4242, 'rd' => '65000:1', 'export' => ['65000:100'] }] })
    assert_nil(@server.build(config, :socket => File.join(@dir, 'bgp4rd.sock')))
    assert_match(/l3vpn: labels: \{ start:, size: \} is required: VRF #{VRF} exports/, err.string)
    @server = nil
  end

  def test_no_vrfs_no_rows
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'])
    assert_equal(0, call('show.vrfs')['total'])
    assert_equal(0, call('show.vrf')['total'])
    assert_equal(0, call('show.vpn_labels')['total'])
  end

  def test_show_bgp_vpnv4_in_the_cli
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'])
    peer
    announce({ :prefix => '192.168.2.0/30', :rd => [65_000, 1], :label => 24_001 })
    wait_for('the route') { call('show.vpn')['total'] == 1 }
    shell = BGP::Daemon::Shell.new(BGP::Daemon::Client.new(@server.api.path))
    out = shell.execute('show bgp vpnv4 unicast all').text
    assert_match(/^Route Distinguisher: 65000:1$/, out)
    assert_match(/^\*>\s+192\.168\.2\.0\/30\s+10\.255\.0\.3\s+100\s+24001\s+65000:100\s+i$/, out)
    assert_equal(out, shell.execute('show bgp vpnv4').text)
  end

  # --- SRv6, docs/design/srv6-services.md pull request 3 ---------------

  # FRR 10.7.1's VPNv4 UPDATE, captured for pull request 1: 192.168.1.0/24
  # under RD 65000:1, Route Target 65000:100, End.DT4 from locator
  # fc00:0:1::/48 with function 1 transposed into the label.
  FRR_V4 = 'ffffffffffffffffffffffffffffffff00900200000079900e002c000180180000000000000000fd5e000000000000000000000000000100700001030000fde800000001c0a80140010102500200008004040000000040050400000064c010080002fde800000064c028250500220001001e00fc00000000010000000000000000000000001300010006201010001030'

  def srv6_announce(prefix, rd, transposition_length: 16)
    psid = BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l3_service.new(
      BGP::Prefix_sid::Srv6_sid_information.new('fc00:0:2::', 'End.DT46',
        BGP::Prefix_sid::Srv6_sid_structure.new(32, 16, 24, 0, transposition_length, 48))))
    @peer.send_message(BGP::Update.new(BGP::Path_attribute.new(
      BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100),
      BGP::Mp_reach.new(:safi => 128, :nexthop => ['fc00:0:2::1'], :nlris => [{ :prefix => prefix, :rd => rd, :label => 0xe0000 }]),
      BGP::Extended_communities.new(BGP::Route_target.new(65_000, 100)), psid)))
  end

  # FRR's octets as they arrived, over a real session: the SID comes back
  # whole in show.vpn, and the VRF that imports the route says it goes
  # over SRv6 to that SID. With no VRF device on this machine nothing is
  # installed, as for an MPLS route.
  def test_frrs_srv6_route_crosses_a_session
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'],
           'vrfs' => [{ 'name' => VRF, 'table' => 4242, 'import' => ['65000:100'] }])
    peer
    @peer.send_message([FRR_V4].pack('H*'))
    wait_for('the SRv6 route') { call('show.vpn')['total'] == 1 }
    r = rows.first
    assert_equal(['65000:1', '192.168.1.0/24', 'fd5e::1', [16], true, 'only_route'],
                 r.values_at('rd', 'prefix', 'next_hop', 'labels', 'best', 'reason'))
    assert_equal({ 'sid' => 'fc00:0:1:1::', 'behavior' => 'End.DT4', 'transposed' => true,
                   'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0,
                                    'transposition_length' => 16, 'transposition_offset' => 48 } }, r['srv6'])
    wait_for('the VRF to import it') { call('show.vrf', 'vrf' => VRF)['total'] == 1 }
    v = call('show.vrf', 'vrf' => VRF)['rows'].first
    assert_equal(['srv6', 'fc00:0:1:1::', 'encap', false], v.values_at('transport', 'sid', 'mode', 'installed'))
  end

  # RFC 9252 section 7, both halves over a session: a SID that cannot be
  # used is kept and ineligible, and a malformed Service TLV withdraws
  # the route it came with (RFC 7606 section 2).
  def test_an_unusable_sid_is_ineligible_and_a_malformed_tlv_withdraws
    daemon(['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast'])
    peer
    srv6_announce('192.168.2.0/24', [65_000, 2], transposition_length: 21)
    announce({ :prefix => '192.168.3.0/24', :rd => [65_000, 3], :label => 24_003 })
    wait_for('both routes') { call('show.vpn')['total'] == 2 }
    bad = rows.find { |x| x['rd'] == '65000:2' }
    assert_equal([false, 'srv6_sid_invalid'], bad.values_at('best', 'reason'))
    assert_match(/Transposition Length of 21, more than 20/, bad['srv6']['invalid'])
    # The route under RD 65000:3 again, now with an SRv6 L3 Service TLV
    # whose SID Information is 20 octets, section 7's "less than 21".
    short = BGP::Prefix_sid.new(BGP::Prefix_sid::Tlv.new(5, ['0001001400'].pack('H*') + "\0".b * 19))
    @peer.send_message(BGP::Update.new(BGP::Path_attribute.new(
      BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100),
      BGP::Mp_reach.new(:safi => 128, :nexthop => ['10.255.0.3'], :nlris => [{ :prefix => '192.168.3.0/24', :rd => [65_000, 3], :label => 24_003 }]),
      BGP::Extended_communities.new(BGP::Route_target.new(65_000, 100)), short)))
    wait_for('the route to be withdrawn') { call('show.vpn')['total'] == 1 }
    assert_equal(['65000:2'], rows.collect { |x| x['rd'] })
    assert(@peer.is_established?, 'treat-as-withdraw keeps the session')
  end
end
