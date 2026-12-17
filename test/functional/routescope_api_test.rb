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
require 'set'
require 'socket'
require 'stringio'
require 'tmpdir'
require 'fileutils'
require 'bgp/daemon'
require 'bgp/rtr/cache'
require 'bgp/bmp/station'
require 'test/helpers/fake_isisd'
require 'test/functional/lab/routescope_vocabulary'

# bgp4rd's API holds what routescope reads from it:
# RoutescopeVocabulary::BGP4RD, copied from routescope's `rake
# vocabulary` (routescope docs/design/api-contract.md, part 3). So a
# change here that removes or renames a key routescope reads fails this
# test, before it merges, rather than a routescope panel after.
#
# Two bgp4rd on loopback, so every answer has rows: `r1` is the router
# under test, a BGP-LS Producer over a fake isisd, with a Loc-RIB, an
# Adj-RIB-Out and a forwarding table; `r2` sends it routes and collects
# its BGP-LS. The forwarding table has a fake backend that refuses one
# prefix, so `failed` has a row, and an originated prefix gives
# `skipped` one: an empty array would pass every key under it without
# reading one.
class BGP_Routescope_Api_Functional_Test < Test::Unit::TestCase

  PORT = 17_931
  R1 = '127.0.0.1'
  R2 = '127.0.0.2'
  CAPS = ['as4_byte', 'mbgp_ipv4_unicast', { 'mbgp' => 'bgp_ls' }, 'mbgp_ipv4_mpls_vpn_unicast'].freeze
  REFUSED = '10.2.1.0/24'
  PASSWORD = 'routescope'
  VRF = 'bgp4r-test-none'
  RT = '65000:100'
  R4 = '127.0.0.4'
  PE_PORT = 17_932
  PE_CAPS = ['as4_byte', 'mbgp_ipv4_unicast', 'mbgp_ipv4_mpls_vpn_unicast', 'mbgp_l2vpn_evpn',
             { 'extended_nexthop' => [1, 1, 2] }, { 'extended_nexthop' => [1, 128, 2] }].freeze
  LOCATOR = { 'prefix' => 'fc00:0:1::/48',
              'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 } }.freeze
  STRUCTURE = [32, 16, 16, 0, 16, 48].freeze

  # The forwarding table's backend: every command works but REFUSED's.
  class Backend
    def run(op)
      ok = op.prefix.to_s != REFUSED
      BGP::Rib::Fib::IpRoute::Result.new(['ip', op.prefix.to_s], ok ? 0 : 2, ok ? '' : 'RTNETLINK answers: no')
    end

    def flush(ipv6: false)
      BGP::Rib::Fib::IpRoute::Result.new(['ip', 'flush', ipv6.to_s], 0, '')
    end

    def to_s ; 'fake backend' ; end
  end

  # The kernel as the daemon's `ip` sees it: every command works, each
  # VRF device is there on its table, a route lookup finds the other
  # PE's locator, so an SRv6 route from it resolves, and any other JSON
  # query answers nothing.
  class FakeKernel
    TABLES = { VRF => 4242, "#{VRF}-2" => 4243, 'gmain' => 254 }.freeze

    def call(argv)
      out = case argv
            in [_, '-j', '-d', 'link', 'show', 'dev', dev] if TABLES.key?(dev)
              JSON.generate([{ 'ifname' => dev, 'linkinfo' => { 'info_kind' => 'vrf', 'info_data' => { 'table' => TABLES[dev] } } }])
            else
              if argv.include?('fibmatch') then '[{"dst":"fc00:0:2::/48","gateway":"fc00:12::2","dev":"lo"}]'
              elsif argv.include?('-j') then '[]'
              else ''
              end
            end
      BGP::Rib::Fib::IpRoute::Result.new(argv, 0, out)
    end
  end

  # vtep4rd's socket as bgp4rd reads it (vtep4r vxlan/daemon/api.rb):
  # three VNIs, one per encapsulation, and one MAC learned on a port.
  # Every order is answered and not applied.
  class FakeVtep
    VNIS = [{ 'vni' => 100, 'mode' => 'evpn', 'remote_vteps' => [] },
            { 'vni' => 200, 'mode' => 'evpn', 'remote_vteps' => [], 'encap' => 'mpls', 'labels' => nil, 'flood_labels' => {} },
            { 'vni' => 300, 'mode' => 'evpn', 'remote_vteps' => [], 'encap' => 'srv6', 'sids' => nil,
              'flood_sids' => {} }].freeze
    MACS = [{ 'mac' => '02:00:00:00:01:01', 'type' => 'local', 'port' => 'eth2', 'origin' => 'learned', 'seq' => 0 }].freeze

    def initialize(path)
      @server = UNIXServer.new(path)
      @thread = Thread.new { loop { Thread.new(@server.accept) { |c| serve(c) } } }
    end

    def stop
      @thread.kill
      @server.close
    end

    def serve(sock)
      while (line = sock.gets)
        req = JSON.parse(line)
        result = case req['method']
                 when 'events.subscribe' then { 'seq' => 0, 'replayed' => 0, 'kinds' => ['mac'] }
                 when 'show.vnis' then VNIS
                 when 'show.macs' then MACS
                 else {}
                 end
        sock.write("#{JSON.generate('id' => req['id'], 'result' => result)}\n")
      end
    rescue IOError, SystemCallError
      nil
    end
  end

  # A node as isisd's show.topology gives it, with SR: an SRGB, an
  # Adj-SID on each adjacency and a Prefix-SID on its prefix.
  def ls_node(id, name, neighbors, prefix, index)
    { 'id' => id, 'hostname' => name, 'areas' => ['49.0001'], 'overload' => false,
      'attached' => false, 'reachable' => true,
      'sr' => { 'srgb' => [{ 'start' => 16_000, 'size' => 8000 }], 'algorithms' => [0] },
      'neighbors' => neighbors.collect { |n| { 'id' => n, 'metric' => 10, 'style' => 'wide',
                                               'adj_sids' => [{ 'label' => 15_000 + index }] } },
      'prefixes' => [{ 'prefix' => prefix, 'metric' => 0, 'up_down' => false, 'style' => 'wide',
                       'prefix_sid' => { 'index' => index } }] }
  end

  def setup
    @dir = Dir.mktmpdir
    a = '0000.0001.0101.00'
    b = '0000.0001.0102.00'
    @isisd = BGP::TestHelpers::FakeIsisd.new(
      1 => { 'level' => 1, 'run' => 1,
             'nodes' => [ls_node(a, 'a', [b], '10.200.0.1/32', 1), ls_node(b, 'b', [a], '10.200.0.2/32', 2)] })
    @cache = BGP::Rtr::Cache.new('session_id' => 9, 'notify_every' => 0, 'retry' => 1,
                                 'vrps' => [{ 'prefix' => '10.2.0.0/16', 'max_length' => 24, 'asn' => 65_002 }])
    @cache.listen(R1, 0)
    @ticker = Thread.new { loop { @cache.tick ; sleep 0.05 } }
    @station = BGP::Bmp::Station.new(:lines => StringIO.new)
    station_port = @station.listen(R1, 0)
    @vtep = FakeVtep.new(File.join(@dir, 'vtep4rd.sock'))
    @pe_listener = TCPServer.new(R4, PE_PORT)
    @r1 = daemon('r1', 65_001, R1,
                 'listen_address' => R1, 'local_address' => R1, 'port' => PORT, 'export' => {},
                 'originate' => [{ 'prefixes' => ['10.1.0.0/24'] }],
                 'neighbors' => [{ 'address' => R2, 'as' => 65_002, 'description' => 'r2', 'capabilities' => CAPS,
                                   'password' => PASSWORD, 'ttl_security' => 1, 'graceful_restart' => {} },
                                 { 'address' => R4, 'as' => 65_001, 'connect' => true, 'port' => PE_PORT, 'retry' => 1,
                                   'description' => 'pe', 'capabilities' => PE_CAPS, 'srv6' => true }],
                 'vrfs' => [{ 'name' => VRF, 'table' => 4242, 'rd' => '65001:1', 'import' => [RT], 'export' => [RT],
                              'prefixes' => ['192.168.1.0/24'] },
                            { 'name' => "#{VRF}-2", 'table' => 4243, 'rd' => '65001:2', 'export' => ['65000:102'],
                              'prefixes' => ['192.168.2.0/24', '2001:db8:2::/64'], 'srv6' => 'per_af' }],
                 'l3vpn' => { 'labels' => { 'start' => 24_000, 'size' => 100 } },
                 'macvrfs' => [{ 'vni' => 100, 'import' => [RT] },
                               { 'vni' => 200, 'import' => ['65000:200'], 'encapsulation' => 'mpls' },
                               { 'vni' => 300, 'import' => ['65000:300'], 'encapsulation' => 'srv6' }],
                 'evpn' => { 'vtep' => File.join(@dir, 'vtep4rd.sock'), 'labels' => { 'start' => 25_000, 'size' => 100 } },
                 'srv6' => { 'locator' => LOCATOR, 'next_hop' => 'fc00:0:1::1', 'global' => { 'ipv4' => true },
                             'main_vrf' => 'gmain' },
                 'rpki' => { 'caches' => [{ 'address' => R1, 'port' => @cache.port, 'retry' => 1 }] },
                 'bmp' => { 'stations' => [{ 'address' => R1, 'port' => station_port, 'retry' => 0.2 }] },
                 'link_state' => { 'isisd' => @isisd.path, 'levels' => [1], 'peers' => [R2] },
                 :ip_runner => FakeKernel.new)
    pe_session
    @r2 = daemon('r2', 65_002, R2,
                 'local_address' => R2, 'export' => {},
                 'originate' => [{ 'prefixes' => ['10.2.0.0/24', REFUSED], 'med' => 5 }],
                 'neighbors' => [{ 'address' => R1, 'as' => 65_001, 'connect' => true, 'port' => PORT,
                                   'retry' => 1, 'capabilities' => CAPS, 'password' => PASSWORD, 'ttl_security' => 1,
                                   'end_of_rib' => true }])
    @r1.speaker.rib.install(:backend => Backend.new)
    wait_for('r1 to learn both of r2\'s routes, install one and fail the other') do
      fib = call('show.fib')
      fib['total'].to_i >= 1 && !fib['fib']['failed'].empty? && !fib['fib']['skipped'].empty?
    end
    wait_for('r2 to hold r1\'s BGP-LS') { !call('show.link_state', {}, @r2)['rows'].empty? }
    call('peer.refresh', 'peer' => R2)
    pe_routes
    wait_for('r1 to hold the PE\'s VPN and EVPN routes') do
      call('show.vpn')['total'].to_i >= 1 && call('show.evpn')['rows'].count { |r| r['peer'] } >= 3
    end
  end

  # The other PE: a library Neighbor on the socket r1 dialled, an iBGP
  # peer behind a reflector, so its routes carry an Originator ID and a
  # Cluster List.
  def pe_session
    sock = @pe_listener.accept
    @pe = BGP::Neighbor.new(:my_as => 65_001, :id => '10.0.0.4', :remote_addr => R1, :local_addr => R4)
    @pe.capability :as4_byte
    @pe.capability :mbgp_ipv4_mpls_vpn_unicast
    @pe.capability :mbgp_l2vpn_evpn
    @pe.capability :mbgp_ipv4_unicast
    @pe.capability :extended_nexthop, 1, 1, 2
    @pe.capability :extended_nexthop, 1, 128, 2
    Thread.new { @pe.start(:session => sock, :timeout => 10) }
    wait_for('the PE session to come up') { @pe.is_established? }
  end

  def reflected(nexthop, nlri, ecs, afi: 1, safi: 128, extra: [])
    @pe.send_message(BGP::Update.new(BGP::Path_attribute.new(
      BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100),
      BGP::Mp_reach.new(:afi => afi, :safi => safi, :nexthop => [nexthop], :nlris => [nlri]),
      BGP::Extended_communities.new(*ecs), BGP::Originator_id.new('10.0.0.40'), BGP::Cluster_list.new('10.0.0.99'),
      *extra)))
  end

  # A VPN route the VRF imports, with a Site of Origin; and for each
  # MAC-VRF a MAC with an IP, sticky and moved once, and the VNI's
  # inclusive multicast route, the SRv6 one with its SIDs.
  def pe_routes
    reflected(R4, { :prefix => '192.168.4.0/24', :rd => [65_004, 1], :label => 24_004 },
              [BGP::Route_target.new(65_000, 100), BGP::Route_origin.new('10.0.0.4', 1)])
    [[100, R4, :vxlan], [200, R4, :mpls]].each do |vni, pe, encap|
      ecs = [BGP::Route_target.new(65_000, vni)]
      ecs << BGP::Encapsulation.new(encap) if encap == :vxlan
      label = if encap == :vxlan then { :label => vni >> 4, :exp => (vni >> 1) & 7, :bottom => vni & 1 }
              else { :label => 25_000 + vni, :exp => 0, :bottom => 1 }
              end
      reflected(pe, { :mac_ip_advertisement => { :rd => [65_004, vni], :ethernet_tag_id => 0, :mac => '02:00:00:00:04:01',
                                                 :ip => '192.0.2.41', :label1 => label } },
                ecs + [BGP::Mac_mobility.new(sequence: 1, sticky: true)], afi: 25, safi: 70)
      reflected(pe, { :inclusive_multicast => { :rd => [65_004, vni], :ethernet_tag_id => 0, :ip => pe } }, ecs,
                afi: 25, safi: 70,
                extra: [BGP::Pmsi_tunnel.new(:tunnel_type => :ingress_replication, :identifier => pe, :label_bits => vni)])
    end
    l3 = BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l3_service.new(BGP::Prefix_sid::Srv6_sid_information.new(
      'fc00:0:2:e003::', 'End.DT4', BGP::Prefix_sid::Srv6_sid_structure.new(32, 16, 16, 0, 0, 0))))
    reflected('fc00:0:2::1', '10.4.0.0/24', [], safi: 1, extra: [l3])
    sid = BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l2_service.new(BGP::Prefix_sid::Srv6_sid_information.new(
      'fc00:0:2::', 'End.DT2U', BGP::Prefix_sid::Srv6_sid_structure.new(*STRUCTURE))))
    reflected('fc00:0:2::1', { :mac_ip_advertisement => { :rd => [65_004, 300], :ethernet_tag_id => 0, :mac => '02:00:00:00:04:03',
                                                          :label1 => { :label => 0xe0030, :exp => 0, :bottom => 0 } } },
              [BGP::Route_target.new(65_000, 300)], afi: 25, safi: 70, extra: [sid])
  end

  def teardown
    @pe&.stop
    [@r2, @r1].each { |d| d.stop if d }
    @pe_listener&.close
    @vtep&.stop
    @isisd.stop if @isisd
    @ticker&.kill
    @cache&.stop
    @station&.stop
    FileUtils.remove_entry(@dir) if @dir
  end

  def daemon(name, as, router_id, extra)
    ip_runner = extra.delete(:ip_runner)
    err = StringIO.new
    server = BGP::Daemon::Server.new(StringIO.new, err)
    config = BGP::Daemon::Server.with_defaults(
      { 'as' => as, 'router_id' => router_id, 'state_file' => File.join(@dir, "#{name}.json") }.merge(extra))
    assert_not_nil(server.build(config, :socket => File.join(@dir, "#{name}.sock"), :ip_runner => ip_runner),
                   "#{name} did not start: #{err.string}")
    server
  end

  # Through the socket, as routescope reads it, so the answer is JSON
  # with string keys and not the Ruby the views build.
  def call(method, params = {}, server = @r1)
    c = BGP::Daemon::Client.new(server.api.path)
    c.call(method, params)
  ensure
    c.close if c
  end

  def wait_for(what, timeout = 15)
    deadline = Time.now + timeout
    until yield
      flunk("timed out waiting for #{what}") if Time.now > deadline
      sleep 0.05
    end
  end

  # Each read routescope makes, with the calls this test makes of it:
  # one per peer or MAC-VRF where the rows differ by which, so every row
  # this setup can give is read. A read routescope makes and this table
  # leaves out fails the test, as a new method needs rows here to be
  # checked at all.
  CALLS = {
    'show.adj_in' => [{ 'peer' => R2 }, { 'peer' => R4 }], 'show.adj_out' => [{ 'peer' => R2 }, { 'peer' => R4 }],
    'show.bmp' => [{}], 'show.evpn' => [{}], 'show.fib' => [{}], 'show.link_state' => [{}],
    'show.macvrf' => [{ 'vni' => 100 }, { 'vni' => 200 }, { 'vni' => 300 }], 'show.macvrfs' => [{}],
    'show.peers' => [{}], 'show.rib' => [{}], 'show.routes' => [{}], 'show.rpki' => [{}], 'show.rpki_vrps' => [{}],
    'show.srv6_sids' => [{}], 'show.status' => [{}], 'show.vpn' => [{}], 'show.vpn_labels' => [{}],
    'show.vrf' => [{ 'vrf' => VRF }], 'show.vrfs' => [{}]
  }.freeze

  # The keys routescope reads that no answer here has, and why. Each is
  # held elsewhere, or is a shape this bgp4rd no longer answers. The test
  # holds this list exact: a key that starts to answer here must leave it.
  NOT_ANSWERED_HERE = {
    # routescope reads show.link_state in two shapes, a page and a bare
    # array, from before bgp4rd paged it. This bgp4rd answers the page.
    'show.link_state' => %w[[].areas [].flags [].identifier [].local [].metric [].name [].peer [].prefix
                            [].protocol_id [].remote [].since [].type],
    # A CE's row. Its session is bound to the VRF device, which takes
    # root to make: views_test.rb's test_a_ce_row_names_its_vrf_and_counts_ipv4.
    'show.peers' => %w[[].vrf],
    'show.status' => %w[peers[].vrf],
    # A route kept after its session went, under GR or LLGR: llgr_test.rb.
    'show.rib' => %w[rows[].paths[].stale],
    'show.routes' => %w[rows[].stale rows[].llgr_stale]
  }.freeze

  # Every key path in an answer, in the vocabulary's syntax: "a.b" a key
  # under a key, "[]" each element of an array. A key is there when any
  # element of its array has it, since rows differ by kind (a received
  # route has a peer, our own has none) and routescope reads what is
  # there. An empty array gives no path under it, so a read whose rows
  # this setup leaves empty is a miss rather than a pass.
  def paths(obj, prefix = '', out = Set.new)
    case obj
    when Hash
      obj.each do |k, v|
        out << "#{prefix}#{k}"
        paths(v, "#{prefix}#{k}.", out)
      end
    when Array then obj.each { |e| paths(e, "#{prefix.delete_suffix('.')}[].", out) }
    end
    out
  end

  # Every read routescope makes answers, and every key it reads is there,
  # but for NOT_ANSWERED_HERE.
  def test_every_read_routescope_makes_answers_with_the_keys_it_reads
    reads = RoutescopeVocabulary::BGP4RD.select { |m, _| m.start_with?('show.') }
    missing = reads.to_h do |method, keys|
      calls = CALLS.fetch(method) { flunk("#{method}: routescope reads it and this test does not call it") }
      have = calls.reduce(Set.new) { |set, params| set | paths(call(method, params)) }
      [method, keys.reject { |k| have.include?(k) }]
    end
    assert_equal(NOT_ANSWERED_HERE.transform_values(&:sort), missing.reject { |_, keys| keys.empty? }.transform_values(&:sort),
                 'keys routescope reads that bgp4rd does not answer here')
  end

  # The map puts a session on the interface that has its local address,
  # so the key being there is not enough: it must be this end's address,
  # on the side that dialled and on the side that accepted.
  def test_a_peer_row_names_the_address_of_this_end
    assert_equal({ R2 => R1, R4 => R1 }, call('show.peers').to_h { |p| [p.fetch('address'), p.fetch('local_address')] })
    assert_equal({ R1 => R2 }, call('show.peers', {}, @r2).to_h { |p| [p.fetch('address'), p.fetch('local_address')] })
  end

  # The actions routescope sends, each with what a scenario or the panel
  # sends, answer rather than refuse. Their answers are not read.
  #
  # routescope sends evpn.clear_duplicate for a MAC that RFC 7432 section
  # 15.1 marked duplicate, which takes moves this setup does not make. So
  # its answer here is the refusal that names that, which still says the
  # method takes routescope's vni and mac: a wrong key or an unknown VNI
  # is refused another way.
  def test_every_action_routescope_sends_answers
    actions = RoutescopeVocabulary::BGP4RD.keys.reject { |m| m.start_with?('show.', 'events.') }
    sent = { 'route.originate' => { 'prefix' => '10.9.0.0/24' }, 'route.withdraw' => { 'prefix' => '10.9.0.0/24' },
             'peer.refresh' => { 'peer' => R2 }, 'peer.clear' => { 'peer' => R2 }, 'peer.stop' => { 'peer' => R2 },
             'peer.start' => { 'peer' => R2 }, 'link_state.unreachable' => { 'unreachable' => 'keep' } }
    duplicate = { 'vni' => 100, 'mac' => '02:00:00:00:04:01' }
    assert_equal((sent.keys + ['evpn.clear_duplicate']).sort, actions.sort, 'an action routescope sends that this test does not')
    sent.each do |method, params|
      assert_nothing_raised("#{method} #{params}") { call(method, params) }
    end
    e = assert_raise(BGP::Daemon::Client::Error) { call('evpn.clear_duplicate', duplicate) }
    assert_equal('vni 100: 02:00:00:00:04:01 is not marked duplicate', e.message)
  end

  def test_api_info_lists_every_method_routescope_uses
    listed = call('api.info')['methods']
    assert_equal([], RoutescopeVocabulary::BGP4RD.keys - listed)
  end
end
