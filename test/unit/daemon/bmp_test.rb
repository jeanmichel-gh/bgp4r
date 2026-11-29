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
require 'bgp/daemon/speaker'
require 'bgp/daemon/api'

# bgp4rd's bmp: key, without a socket: what it refuses, the backoff, the
# per-peer flags and each Peer Down reason. docs/design/bgp-operations.md 8c.
class TestDaemonBmp < Test::Unit::TestCase
  M = BGP::Daemon::BmpMonitor

  def ok ; { 'stations' => [{ 'address' => '127.0.0.1', 'port' => 5000 }] } ; end

  def refused(config, pattern)
    e = assert_raise(ArgumentError) { M.check(config) }
    assert_match(pattern, e.message)
  end

  def test_what_it_refuses
    assert_equal(ok, M.check(ok))
    refused([], /a mapping/)
    refused(ok.merge('bogus' => 1), /unknown key\(s\) bogus/)
    refused({}, /at least one station/)
    refused({ 'stations' => [] }, /at least one station/)
    refused({ 'stations' => ['x'] }, /a station is a mapping/)
    refused({ 'stations' => [{ 'address' => '127.0.0.1', 'host' => 'x' }] }, /not host/)
    refused({ 'stations' => [{ 'port' => 5000 }] }, /needs an address/)
    refused({ 'stations' => [{ 'address' => 'nowhere' }] }, /\Abmp: /)
    refused({ 'stations' => [{ 'address' => '127.0.0.1', 'port' => 0 }] }, /port 0 is not 1 to 65535/)
    refused({ 'stations' => [{ 'address' => '127.0.0.1', 'retry' => 'soon' }] }, /\Abmp: /)
    refused({ 'stations' => [{ 'address' => '127.0.0.1' }, { 'address' => '127.0.0.1', 'port' => 5000 }] }, /listed twice/)
    refused(ok.merge('monitor' => %w[pre_policy adj_rib_out]),
            /monitor adj_rib_out: this bgp4rd monitors pre_policy, post_policy, loc_rib only/)
    refused(ok.merge('monitor' => []), /at least one view/)
    assert_equal(%w[post_policy], M.check(ok.merge('monitor' => %w[post_policy]))['monitor'])
    refused(ok.merge('stats_interval' => 0), /stats_interval 0.0 is not positive/)
  end

  # Section 2: the post-policy view is what policy left, which needs
  # the table; rib: true, or a key that builds it, as rpki: does.
  def test_post_policy_needs_the_table
    e = assert_raise(ArgumentError) do
      BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [],
                               'bmp' => ok.merge('monitor' => %w[post_policy]))
    end
    assert_match(/bmp: monitor post_policy needs the RIB: add rib: true/, e.message)
    s = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [], 'rib' => true,
                                 'bmp' => ok.merge('monitor' => %w[pre_policy post_policy]))
    assert_equal([true, true], [s.bmp.pre?, s.bmp.post?])
    assert_equal([true, false], [monitor.pre?, monitor.post?], 'pre_policy by default')
    e = assert_raise(ArgumentError) do
      BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [],
                               'bmp' => ok.merge('monitor' => %w[loc_rib]))
    end
    assert_match(/bmp: monitor loc_rib needs the RIB: add rib: true/, e.message)
    assert_equal(false, monitor.loc?)
  end

  def test_a_bad_key_stops_bgp4rd_at_start
    e = assert_raise(ArgumentError) do
      BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'bmp' => { 'stations' => [] }, 'neighbors' => [])
    end
    assert_match(/bmp: stations/, e.message)
  end

  # Section 3.2: 30 s doubling to 720 s, or from the station's retry.
  def test_the_backoff
    s = M::Station.new('address' => '127.0.0.1')
    assert_equal([30, 60, 120, 240, 480, 720, 720], (1..7).collect { |n| s.backoff(n) })
    assert_equal([0.5, 1.0], [1, 2].collect { |n| M::Station.new('address' => '::1', 'retry' => 0.5).backoff(n) })
    assert_equal('127.0.0.1:5000', s.name)
    assert_equal('[2001:db8::1]:5001', M::Station.new('address' => '2001:db8::1', 'port' => 5001).name)
    assert_equal({ :station => '127.0.0.1:5000', :state => 'connecting', :sessions => 0, :messages => 0,
                   :connected_at => nil, :last_error => nil }, s.to_h)
  end

  Info = Struct.new(:four) do
    def as4byte? ; four ; end
  end

  def monitor
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [], 'bmp' => ok)
    speaker.bmp
  end

  # Section 4.2: V for an IPv6 peer, A for a two-octet AS_PATH.
  def test_the_flags
    m = monitor
    assert_equal(0, m.send(:flags_for, '192.0.2.1', Info.new(true)))
    assert_equal(BGP::Bmp::FLAG_V, m.send(:flags_for, '2001:db8::1', Info.new(true)))
    assert_equal(BGP::Bmp::FLAG_A, m.send(:flags_for, '192.0.2.1', Info.new(false)))
  end

  Neighbor = Struct.new(:down_cause)

  # Section 4.9's reasons, from what the session saw.
  def test_each_peer_down_reason
    m = monitor
    peer = ->(cause, n = nil, sent = false) do
      M::Peer.new('192.0.2.1', Neighbor.new(cause)).tap { |p| p.notification, p.notification_sent = n, sent }
    end
    cease = BGP::Notification.new(6, 4)
    assert_equal([1, cease], m.send(:down_reason, peer.(:notification, cease, true)))
    assert_equal([3, cease], m.send(:down_reason, peer.(:notification, cease)))
    assert_equal([4, nil], m.send(:down_reason, peer.(:tcp)))
    assert_equal([2, 10], m.send(:down_reason, peer.(:hold_time)), 'HoldTimer_Expires, RFC 4271 section 8.1.3')
    assert_equal([2, 2], m.send(:down_reason, peer.(nil)), 'ManualStop, RFC 4271 section 8.1.2')
  end

  def test_the_initiation
    m = BGP::Daemon::BmpMonitor.new(nil, ok.merge('sys_name' => 'r1', 'sys_descr' => 'lab'))
    assert_equal(['lab', 'r1'], m.send(:initiation).then { |i| [i.sys_descr, i.sys_name] })
    m = BGP::Daemon::BmpMonitor.new(nil, ok)
    assert_equal(["bgp4r #{BGP::VERSION}", Socket.gethostname], m.send(:initiation).then { |i| [i.sys_descr, i.sys_name] })
    assert_equal(60.0, m.stats_interval)
    assert_equal(0, m.send(:termination).reason, 'Session administratively closed')
  end

  T0 = Time.utc(2026, 11, 27, 10, 0, 0, 250)

  def with_clock(arg = {})
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [])
    [speaker, BGP::Daemon::BmpMonitor.new(speaker, ok, { :clock => -> { T0 } }.merge(arg))]
  end

  # A peer as peer_up leaves it.
  def up_peer(m, address = '192.0.2.1')
    o = BGP::Open.new(4, 65_001, 180, '192.0.2.1', BGP::OPT_PARM::CAP::As4.new(65_001),
                      BGP::OPT_PARM::CAP::Mbgp.new(1, 1), BGP::OPT_PARM::CAP::Mbgp.new(2, 1))
    p = M::Peer.new(address, Neighbor.new(:tcp))
    p.header = BGP::Bmp::Per_peer.new(address, 65_001, '10.0.0.1')
    p.session_info = BGP::Neighbor::Capabilities.new(o, o)
    p.local_address, p.local_port, p.remote_port = '192.0.2.3', 179, 40_000
    m.instance_variable_get(:@peers)[address] = p
    p
  end

  # Each message carries the time it was made, not the Peer Up's.
  def test_each_message_is_stamped
    _, m = with_clock
    p = up_peer(m)
    p.header.seconds = 1
    h = m.send(:stamped, p)
    assert_equal([T0.to_i, 250], [h.seconds, h.microseconds])
    assert_equal(1, p.header.seconds, 'the peer keeps its own')
  end

  Ev = Struct.new(:kind, :peer, :data)

  # The first NOTIFICATION wins, sent or received; one for a peer that
  # is not up is no matter.
  def test_notification_events
    _, m = with_clock
    p = up_peer(m)
    m.notification_event(Ev.new(:session, '192.0.2.1', {}))
    assert_nil(p.notification)
    m.notification_event(Ev.new(:notification, '192.0.2.9', { :direction => 'send', :code => 6, :subcode => 4 }))
    m.notification_event(Ev.new(:notification, '192.0.2.1', { :direction => 'receive', :code => 6, :subcode => 2, :octets => '01' }))
    m.notification_event(Ev.new(:notification, '192.0.2.1', { :direction => 'send', :code => 6, :subcode => 4 }))
    assert_equal([BGP::Notification.new(6, 2, "\x01".b).encode, false], [p.notification.encode, p.notification_sent])
  end

  # An UPDATE on a session that is not the peer's now is not kept.
  def test_an_old_session_is_not_reported
    _, m = with_clock
    old = M::Peer.new('192.0.2.1', Neighbor.new(:tcp))
    up_peer(m)
    m.received(old, BGP::Update.new(BGP::Path_attribute.new(BGP::Origin.new, BGP::As_path.new(65_001), BGP::Next_hop.new('192.0.2.9')),
                                    BGP::Nlri.new('10.0.0.0/8')))
    assert_equal({}, old.routes)
    m.peer_down(old)
    assert_equal(['192.0.2.1'], m.instance_variable_get(:@peers).keys, 'nor taken down')
  end

  # The dump is the routes as they are now: an IPv6 route with its next
  # hop, a withdrawal, and treat-as-withdraw of a route already kept.
  def test_the_dump
    _, m = with_clock
    p = up_peer(m)
    pa = ->(*x) { BGP::Path_attribute.new(BGP::Origin.new, BGP::As_path.new(65_001), *x) }
    v4 = BGP::Update.new(pa.(BGP::Next_hop.new('192.0.2.9')), BGP::Nlri.new('10.0.0.0/8', '10.1.0.0/16', '10.2.0.0/16'))
    v6 = BGP::Update.new(pa.(BGP::Mp_reach.new(:afi => 2, :safi => 1, :nexthop => ['2001:db8::1'], :nlris => ['2001:db8:1::/48'])))
    [v4, v6, BGP::Update.new(BGP::Withdrawn.new('10.1.0.0/16'))].each { |u| m.received(p, u) }
    taw = BGP::Update.new(pa.(BGP::Next_hop.new('192.0.2.9')), BGP::Nlri.new('10.2.0.0/16')).encode
    taw = BGP::Update.new(taw.sub("\x40\x01\x01\x00".b, "\x40\x01\x01\x09".b).is_packed, p.session_info)
    m.received(p, taw)
    assert_equal([1, 1], [p.treat_as_withdraw_updates, p.treat_as_withdraw_prefixes])
    got = m.send(:dump, p).collect { |o| BGP::Bmp::Message.factory(o, p.session_info).update.to_hash }
    assert_equal([{ :path_attributes => { :origin => :igp, :as_path => { :sequence => [65_001] }, :next_hop => '192.0.2.9' }, :nlris => ['10.0.0.0/8'] },
                  { :path_attributes => { :origin => :igp, :as_path => { :sequence => [65_001] },
                                          :mp_reach => { :safi => 1, :afi => 2, :nlris => '2001:db8:1::/48', :nexthop => ['2001:db8::1'] } } },
                  {}, { :path_attributes => { :mp_unreach => { :safi => 1, :afi => 2, :nlris => [] } } }], got)
  end

  # A monitor of both views on a speaker with a table, one peer up, and
  # a station whose queue the test reads.
  def post_monitor(monitor = %w[pre_policy post_policy])
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [], 'rib' => true)
    m = BGP::Daemon::BmpMonitor.new(speaker, ok.merge('monitor' => monitor), :clock => -> { T0 })
    m.watch_imports
    p = up_peer(m)
    st = m.stations.first
    st.queue = Queue.new
    [speaker.rib, m, p, st.queue]
  end

  RIB_PEER = BGP::Rib::Peer.new(address: '192.0.2.1', remote_as: 65_001, router_id: '10.0.0.1', local_as: 65_000)

  def rib_route(prefix, *extra)
    nh = prefix.include?(':') ? BGP::Mp_reach.new(:afi => 2, :safi => 1, :nexthop => ['2001:db8::1'], :nlris => [prefix]) :
                                BGP::Next_hop.new('192.0.2.1')
    BGP::Rib::Route.new(prefix, BGP::Path_attribute.new(BGP::Origin.new, BGP::As_path.new(65_001), nh, *extra), RIB_PEER)
  end

  # What waits in the station's queue, read.
  def sent(queue, info)
    out = []
    out << BGP::Bmp::Message.factory(queue.pop, info) until queue.empty?
    out
  end

  # Section 5: the post-policy view is the route as Table#import left
  # it, LOCAL_PREF dropped from an external peer (RFC 4271 section
  # 5.1.5), with L set; a withdrawal has L set too.
  def test_the_post_policy_view
    rib, _, p, q = post_monitor
    rib.announce(rib_route('10.1.0.0/16', BGP::Local_pref.new(300)))
    rm = sent(q, p.session_info)
    assert_equal([true], rm.collect { |x| x.peer.post_policy? })
    assert_equal({ :origin => :igp, :as_path => { :sequence => [65_001] }, :next_hop => '192.0.2.1' },
                 rm.first.update.to_hash[:path_attributes], 'no LOCAL_PREF')
    assert_equal(['10.1.0.0/16'], rm.first.update.to_hash[:nlris])
    rib.announce(rib_route('10.1.0.0/16', BGP::Local_pref.new(200)))
    assert_equal([], sent(q, p.session_info), 'the same route after import: nothing sent')
    rib.withdraw(RIB_PEER, '10.1.0.0/16')
    w = sent(q, p.session_info)
    assert_equal([[true, ['10.1.0.0/16']]], w.collect { |x| [x.peer.post_policy?, x.update.to_hash[:withdrawns]] })
    assert_equal({}, p.post)
  end

  # IPv6 in an MP_REACH_NLRI with its next hop, and out in an
  # MP_UNREACH_NLRI.
  def test_an_ipv6_route_after_policy
    rib, _, p, q = post_monitor
    rib.announce(rib_route('2001:db8:1::/48'))
    reach = sent(q, p.session_info).first.update.to_hash[:path_attributes][:mp_reach]
    assert_equal({ :afi => 2, :safi => 1, :nexthop => ['2001:db8::1'], :nlris => '2001:db8:1::/48' }, reach)
    rib.withdraw(RIB_PEER, '2001:db8:1::/48')
    un = sent(q, p.session_info).first.update.to_hash[:path_attributes][:mp_unreach]
    assert_equal({ :afi => 2, :safi => 1, :nlris => '2001:db8:1::/48' }, un)
  end

  # RFC 6811 section 3 puts the validation state in route policy: an
  # Invalid route under invalid: reject is out of the view, and counted
  # once for stat 0; a VRP change that makes it Valid brings it in
  # (Table#revalidate), and one that makes it Invalid again takes it out.
  Validator = Struct.new(:invalid, :states) do
    def state(route) ; states.fetch(route.prefix, :not_found) ; end
    def word(route) ; state(route).to_s ; end
  end

  def test_what_reject_keeps_out
    rib, m, p, q = post_monitor
    v = Validator.new('reject', { '10.1.0.0/16' => :invalid })
    rib.validator = v
    rib.announce(rib_route('10.1.0.0/16'))
    rib.announce(rib_route('10.2.0.0/16'))
    assert_equal([['10.2.0.0/16']], sent(q, p.session_info).collect { |x| x.update.to_hash[:nlris] })
    assert_equal(1, p.rejected_count)
    rib.revalidate(['10.2.0.0/16'])
    assert_equal([], sent(q, p.session_info), 'nothing moved, nothing sent')
    v.states['10.1.0.0/16'] = :valid
    rib.revalidate(['10.1.0.0/16'])
    assert_equal([['10.1.0.0/16']], sent(q, p.session_info).collect { |x| x.update.to_hash[:nlris] })
    v.states['10.1.0.0/16'] = :invalid
    rib.revalidate(['10.1.0.0/16'])
    assert_equal([['10.1.0.0/16']], sent(q, p.session_info).collect { |x| x.update.to_hash[:withdrawns] })
    rib.revalidate(['10.1.0.0/16'])
    assert_equal(2, p.rejected_count, 'once each time it is rejected')
    m.send(:send_stats)
    stats = sent(q, p.session_info).first.stats.collect { |st| [st.type, st.value] }
    assert_equal([[0, 2], [7, 0], [11, 0], [12, 0]], stats)
    v.invalid = 'accept'
    rib.revalidate(['10.1.0.0/16'])
    assert_equal([['10.1.0.0/16']], sent(q, p.session_info).collect { |x| x.update.to_hash[:nlris] }, 'accept keeps it')
  end

  # stop takes the monitor off the table.
  def test_stop_stops_watching_the_table
    rib, m, = post_monitor
    m.stations.first.queue = nil
    m.stop
    assert_equal(false, rib.off_import(m.instance_variable_get(:@import_listener)), 'already off')
  end

  # A route from a session that is not up, or a peer not monitored, is
  # no matter.
  def test_a_peer_not_up_is_not_reported
    rib, m, p, q = post_monitor
    other = BGP::Rib::Peer.new(address: '192.0.2.9', remote_as: 65_009, router_id: '10.0.0.9', local_as: 65_000)
    rib.announce(BGP::Rib::Route.new('10.9.0.0/16', rib_route('10.9.0.0/16').path_attribute, other))
    assert_equal([], sent(q, p.session_info))
    m.instance_variable_get(:@peers).clear
    rib.announce(rib_route('10.1.0.0/16'))
    assert_equal([], sent(q, p.session_info))
  end

  # The dump: each view and its End-of-RIBs, pre-policy first; only the
  # views monitored.
  def test_the_dump_of_both_views
    rib, m, p, q = post_monitor
    m.received(p, BGP::Update.new(BGP::Path_attribute.new(BGP::Origin.new, BGP::As_path.new(65_001), BGP::Next_hop.new('192.0.2.1'),
                                                          BGP::Local_pref.new(300)), BGP::Nlri.new('10.1.0.0/16')))
    rib.announce(rib_route('10.1.0.0/16', BGP::Local_pref.new(300)))
    q.clear
    got = m.send(:dump, p).collect { |o| BGP::Bmp::Message.factory(o, p.session_info) }
    assert_equal([[false, ['10.1.0.0/16'], 300], [false, nil, nil], [false, nil, nil],
                  [true, ['10.1.0.0/16'], nil], [true, nil, nil], [true, nil, nil]],
                 got.collect { |x| h = x.update.to_hash ; [x.peer.post_policy?, h[:nlris], h.dig(:path_attributes, :local_pref)] })
    _, post_only, pp, = post_monitor(%w[post_policy])
    assert_equal([true, true], post_only.send(:dump, pp).collect { |o| BGP::Bmp::Message.factory(o, pp.session_info).peer.post_policy? })
    post_only.received(pp, BGP::Update.new(BGP::Withdrawn.new('10.1.0.0/16')))
    assert_equal(true, post_only.stations.first.queue.empty?, 'no pre-policy message')
  end

  # Section 3.2: retry doubling while dials fail, and from retry again
  # after a session; each failure logged.
  # A monitor of the Loc-RIB alone, on a table of AS 65000, router ID
  # 10.0.0.3, with one station's queue.
  def loc_monitor(seed = nil)
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [], 'rib' => true)
    seed&.call(speaker.rib)
    m = BGP::Daemon::BmpMonitor.new(speaker, ok.merge('monitor' => %w[loc_rib]), :clock => -> { T0 })
    m.watch_loc_rib
    st = m.stations.first
    st.queue = Queue.new
    [speaker.rib, m, st.queue]
  end

  # What the Loc-RIB peer's messages are read with: its own OPEN.
  def loc_info(m) ; m.send(:loc_info) ; end

  # RFC 9069 section 5.1: type 3, zero distinguisher and address, our AS
  # and router ID, F clear. Section 5.2: zero local address and ports,
  # the same fabricated OPEN sent and received, with the 4-octet AS and a
  # Multiprotocol capability for each family, and the TLV "global".
  # Section 5.3: reason 6 with that TLV.
  def test_the_loc_rib_peer
    _, m, = loc_monitor
    up = BGP::Bmp::Message.factory(m.send(:loc_rib_up).encode)
    assert_equal({ :peer_type => 3, :flags => 0, :distinguisher => '0' * 16, :address => '0.0.0.0', :asn => 65_000,
                   :bgp_id => '10.0.0.3', :seconds => T0.to_i, :microseconds => 250 }, up.peer.to_hash)
    assert_equal([true, false], [up.peer.loc_rib?, up.peer.filtered?])
    assert_equal(['0.0.0.0', 0, 0], [up.local_address, up.local_port, up.remote_port])
    assert_equal(up.sent_open.encode, up.received_open.encode)
    caps = up.sent_open.to_hash[:capabilities]
    assert_equal([{ :code => 65, :capability => { :as => 65_000 } }, { :code => 1, :capability => { :afi => 1, :safi => 1 } },
                  { :code => 1, :capability => { :afi => 2, :safi => 1 } }], caps)
    assert_equal([65_000, '10.0.0.3'], [up.sent_open.to_hash[:my_as], up.sent_open.to_hash[:bgp_id]])
    assert_equal([[3, 'global']], up.information.collect { |t| [t.type, t.value] })
    down = BGP::Bmp::Message.factory(m.send(:loc_rib_down).encode)
    assert_equal([3, '0.0.0.0', 6, [[3, 'global']]],
                 [down.peer.peer_type, down.peer.address, down.reason, down.information.collect { |t| [t.type, t.value] }])
  end

  # Section 5.2: My AS is AS_TRANS when ours needs four octets (RFC 6793
  # section 9), and the 4-octet AS capability carries it.
  def test_a_four_octet_as
    speaker = BGP::Daemon::Speaker.new('as' => 4_200_000_001, 'router_id' => '10.0.0.3', 'neighbors' => [], 'rib' => true)
    m = BGP::Daemon::BmpMonitor.new(speaker, ok.merge('monitor' => %w[loc_rib]))
    h = m.send(:loc_open).to_hash
    assert_equal([23_456, 4_200_000_001], [h[:my_as], h[:capabilities].first[:capability][:as]])
    assert_equal(4_200_000_001, m.send(:loc_header, 0, 0).asn)
  end

  # Each change of best route is one Route Monitoring on the Loc-RIB
  # peer, stamped with its install time: the route as decided, nothing
  # for a path that does not win, the new best when the first goes, then
  # a withdrawal when the prefix has none.
  def test_the_loc_rib_follows_the_table
    rib, m, q = loc_monitor
    rib.announce(rib_route('10.1.0.0/16', BGP::Multi_exit_disc.new(20)))
    rm = sent(q, loc_info(m))
    assert_equal([[3, T0.to_i, 250]], rm.collect { |x| [x.peer.peer_type, x.peer.seconds, x.peer.microseconds] })
    assert_equal({ :origin => :igp, :as_path => { :sequence => [65_001] }, :next_hop => '192.0.2.1', :med => 20 },
                 rm.first.update.to_hash[:path_attributes])
    assert_equal(['10.1.0.0/16'], rm.first.update.to_hash[:nlris])
    other = BGP::Rib::Peer.new(address: '192.0.2.9', remote_as: 65_009, router_id: '10.0.0.9', local_as: 65_000)
    longer = BGP::Path_attribute.new(BGP::Origin.new, BGP::As_path.new(65_009, 65_010), BGP::Next_hop.new('192.0.2.9'))
    rib.announce(BGP::Rib::Route.new('10.1.0.0/16', longer, other))
    assert_equal([], sent(q, loc_info(m)), 'a path that does not win: nothing')
    rib.withdraw(RIB_PEER, '10.1.0.0/16')
    rm = sent(q, loc_info(m))
    assert_equal([{ :sequence => [65_009, 65_010] }], rm.collect { |x| x.update.to_hash[:path_attributes][:as_path] })
    rib.withdraw(other, '10.1.0.0/16')
    rm = sent(q, loc_info(m))
    assert_equal([[3, ['10.1.0.0/16']]], rm.collect { |x| [x.peer.peer_type, x.update.to_hash[:withdrawns]] })
    assert_equal({}, m.instance_variable_get(:@loc))
  end

  # RFC 9069 section 4.2: our own routes are in the Loc-RIB; an IPv6 one
  # in an MP_REACH_NLRI, with :: since its next hop is the router ID.
  # One best path each, so no path ID.
  def test_our_own_routes
    rib, m, q = loc_monitor
    rib.originate('10.9.0.0/16')
    rib.originate('2001:db8:9::/48')
    rib.announce(BGP::Rib::Route.new('10.8.0.0/16', rib_route('10.8.0.0/16').path_attribute, RIB_PEER, path_id: 7))
    rm = sent(q, loc_info(m)).collect { |x| x.update.to_hash }
    assert_equal({ :origin => :igp, :as_path => {}, :next_hop => '10.0.0.3' }, rm[0][:path_attributes])
    assert_equal({ :afi => 2, :safi => 1, :nexthop => ['::'], :nlris => '2001:db8:9::/48' }, rm[1][:path_attributes][:mp_reach])
    assert_nil(rm[1][:path_attributes][:next_hop])
    assert_equal(['10.8.0.0/16'], rm[2][:nlris], 'no path ID')
  end

  # The dump: the Loc-RIB peer's Peer Up, each best route, an End-of-RIB
  # for each family. A route the table held before the monitor began has
  # an install time of zero, section 5.1's "unavailable".
  def test_the_loc_rib_dump
    rib, m, q = loc_monitor(->(r) { r.originate('10.9.0.0/16') })
    rib.originate('2001:db8:9::/48')
    sent(q, loc_info(m))
    out = m.instance_variable_get(:@lock).synchronize { m.send(:loc_dump) }.collect { |o| BGP::Bmp::Message.factory(o, loc_info(m)) }
    assert_equal([BGP::Bmp::Peer_up] + [BGP::Bmp::Route_monitoring] * 4, out.collect(&:class))
    assert_equal([0, T0.to_i], out[1, 2].collect { |x| x.peer.seconds })
    assert_equal([3] * 5, out.collect { |x| x.peer.peer_type })
    assert_equal([[1, 1], [2, 1]].collect { |f| BGP::Daemon::EndOfRib.marker(*f).encode(loc_info(m)) },
                 out[3, 2].collect { |x| x.update.encode(loc_info(m)) })
  end

  # Section 5.6: stats 8 and 10 on the Loc-RIB peer.
  def test_the_loc_rib_stats
    rib, m, q = loc_monitor
    rib.originate('10.9.0.0/16')
    rib.originate('10.8.0.0/16')
    rib.originate('2001:db8:9::/48')
    sent(q, loc_info(m))
    m.send(:send_stats)
    st = sent(q, loc_info(m))
    assert_equal([3], st.collect { |x| x.peer.peer_type })
    assert_equal([{ :type => 8, :value => 3 }, { :type => 10, :value => 2, :afi => 1, :safi => 1 },
                  { :type => 10, :value => 1, :afi => 2, :safi => 1 }], st.first.stats.collect(&:to_hash))
  end

  # The Loc-RIB peer goes down only with the station's session: its
  # Peer Down, then the Termination. stop takes the listener off.
  def test_stop_with_the_loc_rib
    rib, m, q = loc_monitor
    m.stop
    out = []
    out << q.pop until q.empty?
    assert_equal(:close, out.pop)
    out = out.collect { |o| BGP::Bmp::Message.factory(o, loc_info(m)) }
    assert_equal([BGP::Bmp::Peer_down, BGP::Bmp::Termination], out.collect(&:class))
    assert_equal([3, 6], [out[0].peer.peer_type, out[0].reason])
    assert_equal(false, rib.off_change(m.instance_variable_get(:@change_listener)), 'already off')
  end

  def test_dialing
    waits = Queue.new
    log = []
    _, m = with_clock(:sleep => ->(n) { waits << n ; sleep 0.05 }, :logger => ->(_, msg) { log << msg })
    closed = TCPServer.new('127.0.0.1', 0)
    port = closed.addr[1]
    closed.close
    s = M::Station.new('address' => '127.0.0.1', 'port' => port, 'retry' => 0.5)
    t = Thread.new { m.send(:dial, s) }
    assert_equal([0.5, 1.0, 2.0], Array.new(3) { waits.pop })
    assert_match(/\Abgp4r: bmp: 127\.0\.0\.1:#{port}: /, log.first)
    assert_not_nil(s.last_error)
    t.kill
    listener = TCPServer.new('127.0.0.1', port)
    waits.clear
    t = Thread.new { m.send(:dial, s) }
    3.times { listener.accept.close }
    assert_equal([0.5, 0.5, 0.5], Array.new(3) { waits.pop })
    assert_nil(s.last_error, 'a session clears it')
  ensure
    t&.kill
    listener&.close
  end

  def test_closing_a_station
    speaker, m = with_clock
    a, b = UNIXSocket.pair
    s = m.stations.first
    s.socket, s.queue, s.state = a, Queue.new, 'up'
    m.send(:close_station, s, 'why')
    m.send(:close_station, s, 'again')
    assert_equal([true, nil, 'connecting'], [a.closed?, s.queue, s.state])
    downs = speaker.events.since(0).select { |e| e.kind == :bmp }
    assert_equal(['BMP station 127.0.0.1:5000 down: why'], downs.collect(&:message), 'once')
  ensure
    b&.close
  end

  # Section 4.5: after the Termination bgp4rd closes the session, if the
  # station does not.
  def test_stop_closes_what_the_station_keeps_open
    listener = TCPServer.new('127.0.0.1', 0)
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [])
    m = BGP::Daemon::BmpMonitor.new(speaker, { 'stations' => [{ 'address' => '127.0.0.1', 'port' => listener.addr[1] }] }).start
    sock = listener.accept
    got = ''.b
    got << sock.readpartial(4096) until BGP::Bmp.slices(got)[0].size == 1
    m.stop
    got << sock.read
    assert_equal([BGP::Bmp::Initiation, BGP::Bmp::Termination], BGP::Bmp.messages(got)[0].collect(&:class), 'then the end of the stream')
  ensure
    sock&.close
    listener&.close
  end

  def test_start_and_stop
    speaker, m = with_clock(:sleep => ->(_) { sleep 0.05 })
    listeners = speaker.events.instance_variable_get(:@listeners)
    n = listeners.size
    assert_same(m, m.start)
    assert_equal(n + 1, listeners.size)
    threads = m.instance_variable_get(:@threads)
    assert_same(m, m.stop)
    assert_equal(n, listeners.size, 'the listener goes')
    assert(threads.all? { |t| t.join(1) && !t.alive? }, 'and every thread')
  end

  def test_show_bmp
    assert(BGP::Daemon::Api::METHODS.key?('show.bmp'))
    speaker = BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.3', 'neighbors' => [])
    assert_nil(speaker.bmp)
    assert_equal([], BGP::Daemon::Views.new(speaker).bmp[:rows])
    m = monitor
    assert_equal(['127.0.0.1:5000'], m.rows.collect { |r| r[:station] })
  end
end
