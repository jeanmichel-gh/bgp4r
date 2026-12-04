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
require 'json'
require 'bgp/daemon'
require 'bgp/gen/evpn_routes'
require 'bgp/gen/sender'

# A bgp4rd and a library BGP::Neighbor on loopback, the neighbor sending
# EVPN routes (AFI 25 / SAFI 70) as bgp4r-sim does, from the generator:
# docs/design/evpn.md, pull request 1. The daemon dials, so the session
# takes run_session, where the EVPN table is attached.
class BGP_Evpn_Daemon_Functional_Test < Test::Unit::TestCase

  PORT = 17_943

  def setup
    @dir = Dir.mktmpdir
    @listener = TCPServer.new('127.0.0.1', PORT)
  end

  def teardown
    @peer.close if @peer
    @server.stop if @server
    @vtep.stop if @vtep
  ensure
    @listener.close if @listener
    FileUtils.remove_entry(@dir) if @dir
  end

  # vtep4rd's socket as bgp4rd sees it (vtep4r vxlan/daemon/api.rb): JSON
  # lines, show.vnis and show.macs answered from its tables, and every
  # other request recorded and applied. One VNI, 100, in evpn mode.
  class FakeVtep
    attr_reader :orders, :flood, :macs, :labels, :flood_labels, :sids, :flood_sids

    # encap: nil answers as a vtep4rd from before EVPN over MPLS; 'mpls'
    # as vtep4r's docs/mpls.md, with its labels and flood_labels.
    def initialize(path, encap: nil)
      @path = path
      @encap = encap
      @labels = nil
      @flood_labels = {}
      @sids = nil
      @flood_sids = {}
      @orders = Queue.new
      @flood = []
      @macs = {}
      @lock = Mutex.new
      @streams = []
      @server = UNIXServer.new(path)
      @clients = []
      @thread = Thread.new { loop { c = @server.accept; @clients << c; Thread.new(c) { |s| serve(s) } } }
    end

    # As vtep4rd going away: its listener and every connection closed.
    def stop
      @thread.kill
      @server.close
      @clients.each { |c| c.close rescue nil }
      File.delete(@path) if File.exist?(@path)
    end

    # A MAC heard on a port, and its `mac` event to every stream, as
    # vtep4rd's MacTable#learn and its event (vtep4r #15).
    def learn(mac, port)
      @lock.synchronize do
        was = @macs[mac]
        @macs[mac] = { 'mac' => mac, 'type' => 'local', 'port' => port, 'origin' => 'learned', 'seq' => 0 }
        data = { 'type' => was ? 'moved' : 'learned', 'vni' => 100, 'mac' => mac, 'port' => port }
        data['from_vtep'] = was['vtep'] if was && was['vtep']
        ev = JSON.generate('event' => { 'kind' => 'mac', 'data' => data })
        @streams.each { |s| s.write("#{ev}\n") rescue nil }
      end
    end

    def serve(sock)
      while (line = sock.gets)
        req = JSON.parse(line)
        if req['method'] == 'events.subscribe'
          sock.write("#{JSON.generate('id' => req['id'], 'result' => { 'seq' => 0, 'replayed' => 0, 'kinds' => ['mac'] })}\n")
          @lock.synchronize { @streams << sock }
          next
        end
        sock.write("#{JSON.generate('id' => req['id'], 'result' => answer(req['method'], req['params']))}\n")
      end
    rescue IOError, SystemCallError
      nil
    end

    def answer(method, p)
      @lock.synchronize do
        case method
        when 'show.vnis'
          row = { 'vni' => 100, 'mode' => 'evpn', 'remote_vteps' => @flood.dup }
          row.merge!('encap' => @encap, 'labels' => @labels, 'flood_labels' => @flood_labels.dup) if @encap == 'mpls'
          row.merge!('encap' => @encap, 'sids' => @sids, 'flood_sids' => @flood_sids.dup) if @encap == 'srv6'
          [row]
        when 'show.macs' then @macs.values.collect(&:dup)
        else
          @orders << [method, p]
          case method
          when 'vni.flood.add'
            @flood |= [p['vtep']]
            @flood_labels[p['vtep']] = p['label'] if p['label']
            @flood_sids[p['vtep']] = p['sid'] if p['sid']
          when 'vni.flood.del'
            @flood -= [p['vtep']]
            @flood_labels.delete(p['vtep'])
            @flood_sids.delete(p['vtep'])
          when 'vni.labels' then @labels = { 'unicast' => p['unicast'], 'bum' => p['bum'] }
          when 'vni.sids' then @sids = { 'unicast' => p['unicast'], 'bum' => p['bum'] }
          when 'mac.add'
            @macs[p['mac']] = { 'mac' => p['mac'], 'type' => 'remote', 'vtep' => p['vtep'], 'origin' => 'api', 'seq' => p['seq'] }
            @macs[p['mac']]['label'] = p['label'] if p['label']
            @macs[p['mac']]['sid'] = p['sid'] if p['sid']
          when 'mac.del' then @macs.delete(p['mac'])
          end
          {}
        end
      end
    end
  end

  # opts[:neighbor]: more keys for the one neighbor; opts[:ip_runner]:
  # the daemon's `ip`, a fake kernel. A Hash and not keywords, since the
  # callers pass extra as a bare hash of string keys.
  def daemon(caps, extra = {}, opts = {})
    neighbor = opts.fetch(:neighbor, {})
    ip_runner = opts[:ip_runner]
    err = StringIO.new
    @server = BGP::Daemon::Server.new(StringIO.new, err)
    config = BGP::Daemon::Server.with_defaults(
      { 'as' => 65_000, 'router_id' => '10.255.0.12', 'state_file' => File.join(@dir, 'state.json'),
        'neighbors' => [{ 'address' => '127.0.0.1', 'as' => 65_000, 'connect' => true, 'port' => PORT,
                          'retry' => 1, 'description' => 's1', 'capabilities' => caps }.merge(neighbor)] }.merge(extra))
    assert_not_nil(@server.build(config, :socket => File.join(@dir, 'bgp4rd.sock'), :ip_runner => ip_runner),
                   "bgp4rd did not start: #{err.string}")
  end

  # watch: record what bgp4rd sends from the first UPDATE, since it
  # sends its own EVPN routes as soon as the session is up.
  def peer(evpn: true, watch: false)
    sock = @listener.accept
    @peer = BGP::Neighbor.new(:my_as => 65_000, :id => '10.0.9.2',
                              :remote_addr => '127.0.0.1', :local_addr => '127.0.0.1')
    @peer.capability :as4_byte
    @peer.capability :mbgp_l2vpn_evpn if evpn
    watch_sent if watch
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

  # What lab 3's inject scenario sends: a type 3 route for 10.0.9.2 and
  # MACs behind it, with the VNI whole and the encapsulation VXLAN.
  def spec(type, start, count = 1)
    { 'family' => 'evpn', 'route_type' => type, 'start' => start, 'count' => count, 'rd' => '10.0.9.2:100',
      'route_target' => '65000:100', 'vni' => 100,
      'attributes' => { 'extended_communities' => ['encapsulation:vxlan'] } }
  end

  # The generator's UPDATEs, with the next hop and LOCAL_PREF its
  # Sender gives an internal peer (bgp/gen/sender.rb), as bgp4r-sim's.
  def send_spec(s, withdraw: false)
    sender = BGP::Gen::Sender.read('as' => 65_000, 'next_hop' => '10.0.9.2')
    BGP::Gen::Evpn_routes.new(s, sender).updates.each do |u|
      if withdraw
        nlris = u.path_attribute[BGP::Mp_reach].nlris.collect(&:to_hash)
        u = BGP::Update.new(BGP::Path_attribute.new(BGP::Mp_unreach.new(:afi => 25, :safi => 70, :nlris => nlris)))
      end
      @peer.send_message(u)
    end
  end

  def rows(params = {})
    call('show.evpn', { 'limit' => 1000 }.merge(params))['rows']
  end

  def test_the_evpn_routes_a_peer_sends_are_in_show_evpn
    daemon(%w[as4_byte mbgp_l2vpn_evpn])
    peer
    send_spec(spec(3, '10.0.9.2'))
    send_spec(spec(2, '02:00:00:99:00:00', 10))
    wait_for('eleven EVPN routes') { call('show.evpn')['total'] == 11 }
    imet = rows('route_type' => 3).first
    assert_equal(['10.0.9.2:100', '10.0.9.2', 100, 'VXLAN', { 'type' => 'ingress_replication', 'id' => '10.0.9.2' }, true],
                 imet.values_at('rd', 'originator', 'vni', 'encap', 'pmsi', 'best'))
    macs = rows('route_type' => 2)
    assert_equal(10, macs.size)
    assert_equal(['02:00:00:99:00:00', nil, 100, '10.0.9.2', '127.0.0.1', ['65000:100']],
                 macs.first.values_at('mac', 'ip', 'vni', 'next_hop', 'peer', 'route_targets'))
    assert_equal(['02:00:00:99:00:05'], rows('mac' => '02:00:00:99:00:05').collect { |r| r['mac'] })
    assert_equal(0, call('show.rib')['total'], 'and none of it is unicast')
    evpn = call('show.peers').first['families'].find { |f| f['family'] == 'evpn' }
    assert_equal({ 'family' => 'evpn', 'received' => 11, 'sent' => 0, 'other_types' => 0 }, evpn)

    send_spec(spec(2, '02:00:00:99:00:00', 10), withdraw: true)
    wait_for('the withdrawal') { call('show.evpn')['total'] == 1 }

    @peer.close
    @peer = nil
    wait_for('the closed session to take its routes (RFC 4271 section 6)') { call('show.evpn')['total'] == 0 }
  end

  # RFC 4760 section 8: both speakers must advertise the capability.
  def test_a_peer_that_did_not_send_the_capability_is_not_read
    daemon(%w[as4_byte mbgp_l2vpn_evpn])
    peer(evpn: false)
    send_spec(spec(3, '10.0.9.2'))
    sleep 1
    assert_equal(0, call('show.evpn')['total'])
    assert_nil(call('show.peers').first['families'])
  end

  def vtep_socket
    File.join(@dir, 'vtep4rd.sock')
  end

  def macvrf_daemon
    daemon(%w[as4_byte mbgp_l2vpn_evpn],
           'macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'vtep' => vtep_socket })
  end

  # docs/design/evpn.md, pull request 2: the routes lab 3's injector sends,
  # imported into MAC-VRF 100 and written into vtep4rd. The type 3 route
  # floods to 10.0.9.2, each type 2 route puts a MAC behind it, and a
  # withdrawal takes them away.
  def test_a_macvrf_writes_what_it_imports_into_vtep4rd
    @vtep = FakeVtep.new(vtep_socket)
    macvrf_daemon
    peer
    send_spec(spec(3, '10.0.9.2'))
    send_spec(spec(2, '02:00:00:99:00:00', 3))
    wait_for('the flood VTEP and three MACs') { @vtep.flood == ['10.0.9.2'] && @vtep.macs.size == 3 }
    assert_equal({ 'mac' => '02:00:00:99:00:01', 'type' => 'remote', 'vtep' => '10.0.9.2', 'origin' => 'api', 'seq' => 0 },
                 @vtep.macs['02:00:00:99:00:01'])
    row = call('show.macvrfs')['rows'].first
    assert_equal([100, '10.255.0.12:100', ['65000:100'], 'ok', ['10.0.9.2'], 3],
                 row.values_at('vni', 'rd', 'import', 'vtep_state', 'flood', 'macs_remote'))
    macs = call('show.macvrf', 'vni' => 100)['rows']
    assert_equal([['02:00:00:99:00:00', 'remote', '10.0.9.2']], macs.first(1).collect { |r| r.values_at('mac', 'place', 'vtep') })
    assert_equal([[100], true, nil], rows('route_type' => 3).find { |r| r['peer'] }.values_at('imported', 'valid', 'invalid'))
    assert_equal({ 'vtep' => vtep_socket, 'macvrfs' => 1, 'errors' => [] }, call('show.status')['evpn'])

    send_spec(spec(2, '02:00:00:99:00:00', 3), withdraw: true)
    wait_for('the MACs to go') { @vtep.macs.empty? }
    @peer.close
    @peer = nil
    wait_for('the flood VTEP to go with the session') { @vtep.flood.empty? }
  end

  # A vtep4rd that is not there yet: show.status says so, and the next
  # change after it comes finds it.
  def test_a_vtep4rd_that_starts_later
    macvrf_daemon
    peer
    send_spec(spec(3, '10.0.9.2'))
    wait_for('the error') { call('show.status')['evpn']['errors'].any? }
    assert_match(/\Avni 100: vtep4rd: .*No such file or directory/, call('show.status')['evpn']['errors'].first)
    assert_equal('down', call('show.macvrfs')['rows'].first['vtep_state'])
    @vtep = FakeVtep.new(vtep_socket)
    send_spec(spec(2, '02:00:00:99:00:00'))
    wait_for('both routes in vtep4rd') { @vtep.flood == ['10.0.9.2'] && @vtep.macs.size == 1 }
    assert_equal([], call('show.status')['evpn']['errors'])
  end

  # A vtep4rd that restarts loses what bgp4rd wrote. The next sync finds
  # the old connection dead, opens a new one and writes it all again.
  def test_a_vtep4rd_that_restarts
    @vtep = FakeVtep.new(vtep_socket)
    macvrf_daemon
    peer
    send_spec(spec(3, '10.0.9.2'))
    wait_for('the flood VTEP') { @vtep.flood == ['10.0.9.2'] }
    @vtep.stop
    @vtep = FakeVtep.new(vtep_socket)
    send_spec(spec(2, '02:00:00:99:00:00'))
    wait_for('the flood VTEP and the MAC, in the new vtep4rd', 5) { @vtep.flood == ['10.0.9.2'] && @vtep.macs.size == 1 }
  end

  def test_show_macvrf_wants_a_configured_vni
    @vtep = FakeVtep.new(vtep_socket)
    macvrf_daemon
    e = assert_raise(BGP::Daemon::Client::Error) { call('show.macvrf', 'vni' => 200) }
    assert_match('no MAC-VRF for VNI 200; this bgp4rd has 100', e.message)
  end

  # Hidden until configured: no evpn in show.status, no MAC-VRF columns.
  def test_without_macvrfs
    daemon(%w[as4_byte mbgp_l2vpn_evpn])
    assert_nil(call('show.status')['evpn'])
    assert_equal(0, call('show.macvrfs')['total'])
  end

  # The EVPN routes the library neighbor is sent: [type, mac, seq] for
  # each announced, [:withdrawn, type, mac] for each withdrawn, and the
  # UPDATEs themselves.
  def watch_sent
    @got = Queue.new
    got = @got
    @peer.add_observer(Class.new { define_method(:update) { |m| got << m if m.is_a?(BGP::Update) } }.new)
  end

  def sent_routes(updates)
    updates.flat_map do |u|
      pa = u.path_attribute
      if pa.has?(BGP::Mp_reach) && pa[BGP::Mp_reach].afi == 25
        mm = pa.has?(BGP::Extended_communities) && pa[BGP::Extended_communities].find_all(BGP::Mac_mobility).first
        pa[BGP::Mp_reach].nlris.collect { |n| r = n.route; [r.is_a?(BGP::Evpn::Mac_ip_advertisement) ? 2 : 3, (r.mac.to_s if r.respond_to?(:mac)), mm ? mm.sequence : nil] }
      elsif pa.has?(BGP::Mp_unreach) && pa[BGP::Mp_unreach].afi == 25
        pa[BGP::Mp_unreach].nlris.collect { |n| r = n.route; [:withdrawn, r.is_a?(BGP::Evpn::Mac_ip_advertisement) ? 2 : 3, (r.mac.to_s if r.respond_to?(:mac))] }
      else
        []
      end
    end
  end

  def wait_sent(what, want)
    seen = []
    @all_updates ||= []
    wait_for(what) do
      @all_updates << @got.pop until @got.empty?
      seen = sent_routes(@all_updates)
      want.all? { |w| seen.include?(w) }
    end
  rescue Test::Unit::AssertionFailedError
    flunk("#{what}: sent #{seen.inspect}")
  end

  # docs/design/evpn.md, pull request 3. A local MAC vtep4rd holds is
  # sent as type 2 beside the MAC-VRF's type 3. A route with a higher
  # sequence takes it away: ours is withdrawn and vtep4rd told. The host
  # heard on the port again, vtep4rd's event brings ours back, one
  # higher (RFC 7432 section 15).
  def test_a_local_mac_is_sent_and_moves
    h1 = '02:00:00:00:01:01'
    @vtep = FakeVtep.new(vtep_socket)
    @vtep.learn(h1, 'eth1')
    macvrf_daemon
    peer(watch: true)
    wait_sent('type 3 and type 2', [[3, nil, nil], [2, h1, nil]])
    u = @all_updates.find { |x| sent_routes([x]).include?([3, nil, nil]) }
    pmsi = u.path_attribute[BGP::Pmsi_tunnel].to_hash[:pmsi_tunnel]
    assert_equal(['ingress_replication', '10.255.0.12', 100], pmsi.values_at(:tunnel_type, :identifier, :label_bits).collect { |v| v.is_a?(Symbol) ? v.to_s : v })
    assert_equal(['65000:100'], u.path_attribute[BGP::Extended_communities].find_all(BGP::Route_target).collect { |rt| Array(rt.to_hash[:route_target]).join(':') })
    assert_equal(8, u.path_attribute[BGP::Extended_communities].find_all(BGP::Encapsulation).first.tunnel_type)
    local = rows.select { |r| r['reason'] == 'local' }
    assert_equal([[3, nil], [2, h1]], local.collect { |r| r.values_at('route_type', 'mac') }.sort_by { |t, _| -t })
    evpn = call('show.peers').first['families'].find { |f| f['family'] == 'evpn' }
    assert_equal(2, evpn['sent'])

    s = spec(2, h1)
    s['mac_mobility'] = 1
    send_spec(s)
    wait_sent('ours withdrawn', [[:withdrawn, 2, h1]])
    wait_for('vtep4rd to put h1 behind 10.0.9.2') { (m = @vtep.macs[h1]) && m['vtep'] == '10.0.9.2' && m['seq'] == 1 }

    @vtep.learn(h1, 'eth1')
    wait_sent('ours back, sequence 2', [[2, h1, 2]])
    moved = call('show.macvrf', 'vni' => 100)['rows'].find { |r| r['mac'] == h1 }
    assert_equal(['local', 2, 2], moved.values_at('place', 'seq', 'moves'))
  end

  def test_clear_duplicate_over_the_api
    @vtep = FakeVtep.new(vtep_socket)
    macvrf_daemon
    e = assert_raise(BGP::Daemon::Client::Error) { call('evpn.clear_duplicate', 'vni' => 100, 'mac' => '02:00:00:00:01:01') }
    assert_match('vni 100: 02:00:00:00:01:01 is not marked duplicate', e.message)
    e = assert_raise(BGP::Daemon::Client::Error) { call('evpn.clear_duplicate', 'mac' => '02:00:00:00:01:01') }
    assert_match('vni is required', e.message)
  end

  # docs/design/evpn.md, pull request 4. bgp4rd as s1, the reflector,
  # with two clients: l1 dials in on 127.0.0.1 and l2 on 127.0.0.2. What
  # l1 sends reaches l2 with RFC 4456's ORIGINATOR_ID and CLUSTER_LIST,
  # and l1's own next hop and PMSI Tunnel, so l2 floods to l1 itself.
  def test_a_reflector_sends_one_leafs_routes_to_the_other
    l2_listener = TCPServer.new('127.0.0.2', PORT + 1)
    leaf = ->(port) { { 'address' => port == PORT ? '127.0.0.1' : '127.0.0.2', 'as' => 65_000, 'connect' => true,
                        'port' => port, 'retry' => 1, 'route_reflector_client' => true,
                        'capabilities' => %w[as4_byte mbgp_l2vpn_evpn] } }
    daemon(%w[as4_byte mbgp_l2vpn_evpn], 'neighbors' => [leaf.(PORT), leaf.(PORT + 1)])
    peer
    l1 = @peer
    sock = l2_listener.accept
    l2 = @l2 = BGP::Neighbor.new(:my_as => 65_000, :id => '10.0.9.3', :remote_addr => '127.0.0.2', :local_addr => '127.0.0.2')
    l2.capability :as4_byte
    l2.capability :mbgp_l2vpn_evpn
    got = Queue.new
    l2.add_observer(Class.new { define_method(:update) { |m| got << m if m.is_a?(BGP::Update) } }.new)
    Thread.new { l2.start(:session => sock, :timeout => 10) }
    wait_for('l2 to come up') { l2.is_established? }

    send_spec(spec(3, '10.0.9.2'))
    send_spec(spec(2, '02:00:00:99:00:00', 2))
    @got = got
    wait_sent('l1\'s routes at l2', [[3, nil, nil], [2, '02:00:00:99:00:00', nil], [2, '02:00:00:99:00:01', nil]])
    imet = @all_updates.find { |u| u.path_attribute[BGP::Mp_reach].nlris.first.route.is_a?(BGP::Evpn::Inclusive_multicast) }
    s1 = BGP::Rib::Peer.new(:address => '127.0.0.2', :remote_as => 65_000, :router_id => '10.255.0.12', :local_as => 65_000)
    _, v = BGP::Rib::PeerAdapter.evpn_operations(imet, s1).first
    r = v.route
    assert_equal(['10.0.9.2', '10.0.9.2', ['10.255.0.12'], 100, ['65000:100'], 'VXLAN',
                  { 'type' => 'ingress_replication', 'id' => '10.0.9.2' }],
                 [r.next_hop, r.originator_id, r.cluster_list, v.vni, v.route_targets, v.encap, v.pmsi_row])
    families = call('show.peers').to_h { |p| [p['address'], p['families'].find { |f| f['family'] == 'evpn' }] }
    assert_equal([3, 0], families['127.0.0.1'].values_at('received', 'sent'))
    assert_equal([0, 3], families['127.0.0.2'].values_at('received', 'sent'))

    send_spec(spec(2, '02:00:00:99:00:00', 2), withdraw: true)
    wait_sent('the withdrawals at l2', [[:withdrawn, 2, '02:00:00:99:00:00'], [:withdrawn, 2, '02:00:00:99:00:01']])
  ensure
    @l2&.close
    l2_listener&.close
  end

  # EVPN over MPLS (docs/design/evpn-mpls.md, pull request 1): MAC-VRF 100
  # over MPLS with labels from 25000, a vtep4rd with VNI 100 as mpls, and
  # a peer sending as an MPLS PE would, 10.0.9.2 with labels 26000 and
  # 26001 and no Encapsulation community.
  def test_an_mpls_macvrf_drives_vtep4rd_with_labels_and_sends_its_own
    @vtep = FakeVtep.new(vtep_socket, encap: 'mpls')
    daemon(%w[as4_byte mbgp_l2vpn_evpn],
           'macvrfs' => [{ 'vni' => 100, 'encapsulation' => 'mpls' }],
           'evpn' => { 'vtep' => vtep_socket, 'labels' => { 'start' => 25_000, 'size' => 100 } })
    peer(watch: true)
    base = { 'family' => 'evpn', 'count' => 1, 'rd' => '10.0.9.2:100', 'route_target' => '65000:100', 'attributes' => {} }
    send_spec(base.merge('route_type' => 3, 'start' => '10.0.9.2', 'pmsi_label' => 26_001))
    send_spec(base.merge('route_type' => 2, 'start' => '02:00:00:99:00:00', 'label' => 26_000))
    wait_for('the labels, the flood VTEP and the MAC') { @vtep.flood_labels == { '10.0.9.2' => 26_001 } && @vtep.macs.size == 1 }
    assert_equal({ 'unicast' => 25_000, 'bum' => 25_001 }, @vtep.labels)
    assert_equal({ 'mac' => '02:00:00:99:00:00', 'type' => 'remote', 'vtep' => '10.0.9.2', 'origin' => 'api', 'seq' => 0,
                   'label' => 26_000 }, @vtep.macs['02:00:00:99:00:00'])
    row = call('show.macvrfs')['rows'].first
    assert_equal(['ok', 'mpls', { 'unicast' => 25_000, 'bum' => 25_001 }, { '10.0.9.2' => 26_001 }],
                 row.values_at('vtep_state', 'encapsulation', 'labels', 'flood_labels'))
    received = rows('route_type' => 2).find { |r| r['peer'] }
    assert_equal([26_000, nil, true], received.values_at('label', 'encap', 'valid'))

    # A local MAC: bgp4rd sends it with our unicast label, its type 3 with
    # our BUM label, and no Encapsulation community on either.
    @vtep.learn('02:00:00:00:01:01', 'eth2')
    wait_for('our type 2 route') do
      @routes = []
      @routes << @got.pop until @got.empty?
      @sent ||= []
      @sent.concat(@routes)
      @sent.any? { |u| u.path_attribute.has?(BGP::Mp_reach) && u.path_attribute[BGP::Mp_reach].nlris.any? { |n| n.route.is_a?(BGP::Evpn::Mac_ip_advertisement) } }
    end
    peer_rib = BGP::Rib::Peer.new(:address => '127.0.0.1', :remote_as => 65_000, :router_id => '10.255.0.12', :local_as => 65_000)
    ours = @sent.flat_map { |u| BGP::Rib::PeerAdapter.evpn_operations(BGP::Update.new(u.encode), peer_rib) }
                .select { |op, _| op == :announce }.collect(&:last)
    assert_equal([[2, 25_000, nil], [3, 25_001, nil]], ours.collect { |r| [r.route_type, r.label, r.encap] }.uniq.sort)
  end

  # EVPN over SRv6 (docs/design/evpn-srv6.md, pull request 1): MAC-VRF 100
  # over SRv6 with a static locator fc00:0:1::/48, a vtep4rd with VNI 100
  # as srv6, and a peer sending as an SRv6 PE would, fc00:0:2::1 with
  # End.DT2U fc00:0:2:e003:: and End.DT2M fc00:0:2:e004::, the functions
  # transposed into the 24-bit fields, and no Encapsulation community.
  # The kernel is a fake: it holds local routes and routes fc00:0:2::/48,
  # so that SID resolves and fc00:0:9::/48's does not.
  class FakeKernel
    attr_reader :locals

    def initialize ; @locals = [] ; end

    def call(argv)
      out = case argv
            in ['ip', '-j', '-6', 'route', 'show', 'table', 'local', 'proto', 'bgp']
              JSON.generate(@locals.collect { |s| { 'type' => 'local', 'dst' => s, 'dev' => 'lo' } })
            in ['ip', '-6', 'route', 'replace', 'local', sid, 'dev', 'lo', 'proto', 'bgp']
              @locals |= [sid]
              ''
            in ['ip', '-6', 'route', 'del', 'local', sid, 'dev', 'lo', 'proto', 'bgp']
              @locals.delete(sid)
              ''
            in ['ip', '-6', '-j', 'route', 'get', 'fibmatch', sid] if sid.start_with?('fc00:0:2:')
              '[{"dst":"fc00:0:2::/48","gateway":"fc00:12::2","dev":"ab"}]'
            in ['ip', '-6', '-j', 'route', 'get', 'fibmatch', _]
              return BGP::Rib::Fib::IpRoute::Result.new(argv, 2, "RTNETLINK answers: Network is unreachable\n")
            end
      BGP::Rib::Fib::IpRoute::Result.new(argv, 0, out)
    end
  end

  STRUCTURE = [32, 16, 16, 0, 16, 48].freeze

  def l2_sid(sid, behavior)
    i = BGP::Prefix_sid::Srv6_sid_information.new(sid, behavior, BGP::Prefix_sid::Srv6_sid_structure.new(*STRUCTURE))
    BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l2_service.new(i))
  end

  # One SRv6 EVPN route from the peer, as an SRv6 PE sends it.
  def send_srv6(nlri, pe, locator, behavior, field, pmsi: false)
    mp = BGP::Mp_reach.new(:afi => 25, :safi => 70, :nexthop => [pe], :nlris => [nlri])
    attrs = [BGP::Origin.new(0), BGP::As_path.new, BGP::Local_pref.new(100), mp,
             BGP::Extended_communities.new(BGP::Route_target.new(65_000, 100)), l2_sid(locator, behavior)]
    attrs << BGP::Pmsi_tunnel.new(:tunnel_type => :ingress_replication, :identifier => pe, :label_bits => field) if pmsi
    @peer.send_message(BGP::Update.new(BGP::Path_attribute.new(*attrs)))
  end

  def srv6_imet(pe, locator, rd)
    send_srv6({ :inclusive_multicast => { :rd => rd, :ethernet_tag_id => 0, :ip => pe } }, pe, locator, 'End.DT2M', 0xe00400,
              pmsi: true)
  end

  def srv6_mac(pe, locator, rd, mac)
    send_srv6({ :mac_ip_advertisement => { :rd => rd, :ethernet_tag_id => 0, :mac => mac,
                                           :label1 => { :label => 0xe0030, :exp => 0, :bottom => 0 } } },
              pe, locator, 'End.DT2U', 0xe00300)
  end

  def test_an_srv6_macvrf_drives_vtep4rd_with_sids_and_sends_its_own
    @vtep = FakeVtep.new(vtep_socket, encap: 'srv6')
    kernel = FakeKernel.new
    daemon(%w[as4_byte mbgp_l2vpn_evpn],
           { 'macvrfs' => [{ 'vni' => 100, 'encapsulation' => 'srv6' }], 'evpn' => { 'vtep' => vtep_socket },
             'srv6' => { 'locator' => { 'prefix' => 'fc00:0:1::/48',
                                        'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 } },
                         'next_hop' => 'fc00:0:1::1' } },
           { :neighbor => { 'srv6' => true }, :ip_runner => kernel })
    peer(watch: true)
    srv6_imet('fc00:0:2::1', 'fc00:0:2::', [65_000, 2])
    srv6_mac('fc00:0:2::1', 'fc00:0:2::', [65_000, 2], '02:00:00:99:00:00')
    wait_for('the SIDs, the flood VTEP and the MAC') { @vtep.flood_sids.size == 1 && @vtep.macs.size == 1 }
    assert_equal(%w[fc00:0:1:e000:: fc00:0:1:e001::], kernel.locals, 'our two SIDs, local routes')
    assert_equal({ 'unicast' => 'fc00:0:1:e000::', 'bum' => 'fc00:0:1:e001::' }, @vtep.sids)
    assert_equal({ 'fc00:0:2::1' => 'fc00:0:2:e004::' }, @vtep.flood_sids)
    assert_equal({ 'mac' => '02:00:00:99:00:00', 'type' => 'remote', 'vtep' => 'fc00:0:2::1', 'origin' => 'api', 'seq' => 0,
                   'sid' => 'fc00:0:2:e003::' }, @vtep.macs['02:00:00:99:00:00'])
    row = call('show.macvrfs')['rows'].first
    assert_equal(['ok', 'srv6', { 'unicast' => 'fc00:0:1:e000::', 'bum' => 'fc00:0:1:e001::' }, { 'fc00:0:2::1' => 'fc00:0:2:e004::' }],
                 row.values_at('vtep_state', 'encapsulation', 'sids', 'flood_sids'))
    assert_equal([[100, 'End.DT2U', 'installed'], [100, 'End.DT2M', 'installed']],
                 call('show.srv6_sids')['rows'].collect { |r| r.values_at('macvrf', 'behavior', 'state') })
    received = rows('route_type' => 2).find { |r| r['peer'] }
    assert_equal(['fc00:0:2:e003::', true], [received['srv6']['sid'], received['valid']])

    # A SID that does not resolve keeps its route out of the decision
    # (decision 7), and so out of vtep4rd.
    srv6_mac('fc00:0:9::1', 'fc00:0:9::', [65_000, 9], '02:00:00:99:00:09')
    wait_for('the unresolved route') { rows('route_type' => 2).any? { |r| r['mac'] == '02:00:00:99:00:09' } }
    lost = rows('route_type' => 2).find { |r| r['mac'] == '02:00:00:99:00:09' }
    assert_equal([false, 'srv6_sid_unreachable'], lost.values_at('best', 'reason'))
    assert_nil(@vtep.macs['02:00:00:99:00:09'])

    # A local MAC: bgp4rd sends it from fc00:0:1::1 with End.DT2U, its
    # type 3 with End.DT2M, the functions in the 24-bit fields.
    @vtep.learn('02:00:00:00:01:01', 'eth2')
    peer_rib = BGP::Rib::Peer.new(:address => '127.0.0.1', :remote_as => 65_000, :router_id => '10.255.0.12', :local_as => 65_000)
    ours = []
    wait_for('our type 2 route') do
      ours.concat(@got.size.times.collect { @got.pop }
                      .flat_map { |u| BGP::Rib::PeerAdapter.evpn_operations(BGP::Update.new(u.encode), peer_rib) }
                      .select { |op, _| op == :announce }.collect(&:last))
      ours.any? { |r| r.route_type == 2 }
    end
    assert_equal([[2, 'fc00:0:1::1', 0xe00000, 'fc00:0:1:e000::', nil], [3, 'fc00:0:1::1', 0xe00100, 'fc00:0:1:e001::', nil]],
                 ours.collect { |r| [r.route_type, r.route.next_hop.to_s, r.vni, r.srv6.sid, r.encap] }.uniq.sort)
  end
end
