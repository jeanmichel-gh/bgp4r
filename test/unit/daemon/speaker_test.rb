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

# What the extraction out of lab/speaker.rb has to keep true, and the
# three things the daemon added to the shared classes.
#
# **Most of this file's subject is tested elsewhere and deliberately
# not repeated here.** The session loop, the node file keys, router
# mode and the state file are covered by
# test/functional/lab/speaker_test.rb and
# test/functional/lab/speaker_router_test.rb, which pass unchanged and
# are what says the move changed no behaviour. What is here is the
# contract of the move itself, which neither of those can see: that
# lab/speaker.rb holds no second copy, and that the names it used to
# define are the same objects.
#
#   ruby -I. test/unit/daemon/speaker_test.rb

require 'test/unit'
require 'bgp/daemon/speaker'
require 'lab/speaker'

class BGP_Daemon_Speaker_Test < Test::Unit::TestCase

  LAB_FILE = File.expand_path('../../../lab/speaker.rb', __dir__)

  def speaker(extra = {})
    BGP::Daemon::Speaker.new({ 'as' => 65_000, 'router_id' => '10.0.0.1',
                               'neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001 }] }.merge(extra))
  end

  # The three names lab/speaker.rb used to define are these classes and
  # not copies of them, which is what lets every topology and every lab
  # test that names Lab::Speaker keep working.
  def test_the_lab_names_are_these_classes
    assert_same(BGP::Daemon::Speaker, Lab::Speaker)
    assert_same(BGP::Daemon::Peer, Lab::Peer)
    assert_same(BGP::Daemon::Recorder, Lab::Recorder)
  end

  # Read as text, because that is the only way to say a file defines
  # nothing: assert_same above would pass just as well against a second
  # copy that happened to be assigned over the first.
  def test_the_lab_file_defines_no_class_of_its_own
    src = File.read(LAB_FILE)
    assert_equal([], src.scan(/^\s*class\s+\w/),
                 'lab/speaker.rb must hold no class: the machinery is in bgp/daemon/speaker.rb')
    assert_match(/^require 'bgp\/daemon\/speaker'$/, src)
  end

  # start and stop are split out of run so a program can own its own
  # main loop; bgp4rd's does. A run that did the work inline rather than
  # calling them would let the two drift.
  def test_run_is_built_from_start_and_stop
    src = File.read(File.expand_path('../../../bgp/daemon/speaker.rb', __dir__))
    body = src[/^      def run\n(.*?)^      end$/m, 1]
    assert_not_nil(body, 'Speaker#run must still be there')
    assert_match(/^        start$/, body)
    assert_match(/^        stop$/, body)
  end

  # One Events for every session, so the sequence numbers are one
  # ordered timeline across peers rather than N streams each numbering
  # from 1. A Neighbor builds its own when nobody hands it one.
  def test_every_session_publishes_to_one_event_stream
    s = speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001 },
                                { 'address' => '10.0.0.3', 'as' => 65_002 }])
    assert_kind_of(BGP::Events, s.events)
    streams = s.peers.collect { |p| p.send(:new_neighbor).events }
    assert_equal(2, streams.size)
    streams.each { |e| assert_same(s.events, e) }
  end

  def test_a_neighbor_on_its_own_still_has_an_event_stream_of_its_own
    assert_not_same(speaker.events, BGP::Neighbor.new(:my_as => 1, :id => '1.1.1.1').events)
  end

  # What the node file calls a peer. Nothing in the protocol carries it,
  # so it can only come from the configuration.
  def test_a_peer_carries_its_description_and_nil_without_one
    s = speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001, 'description' => 'inj1' },
                                { 'address' => '10.0.0.3', 'as' => 65_002 }])
    assert_equal('inj1', s.peers[0].description)
    assert_nil(s.peers[1].description)
  end

  def test_a_speaker_records_when_it_started
    assert_kind_of(Time, speaker.started_at)
  end

  # A flap is a session that had reached Established going down, which
  # is not established_count: three establishments with the third still
  # up is two flaps and three with the third gone is three.
  def test_a_session_that_never_established_is_not_a_flap
    r = BGP::Daemon::Recorder.new('routes')
    assert_equal(0, r.flaps)
    r.session_down!
    assert_equal(0, r.flaps, 'a session that never came up did not flap')
  end

  def test_a_session_that_established_and_went_down_is_one_flap
    r = BGP::Daemon::Recorder.new('routes')
    r.update(keepalive) # Established, as RFC 4271 section 8.2.2 has it
    assert_equal(0, r.flaps)
    r.session_down!
    assert_equal(1, r.flaps)
    r.update(keepalive)
    assert_equal(1, r.flaps, 'coming back up is not a flap on its own')
    r.session_down!
    assert_equal(2, r.flaps)
  end

  def test_the_flap_count_is_in_the_snapshot
    r = BGP::Daemon::Recorder.new('routes')
    r.update(keepalive)
    r.session_down!
    assert_equal(1, r.snapshot['flaps'])
  end

  # established_at is the Time a caller can do arithmetic on, which is
  # what a peer row's uptime needs; the snapshot's own key is a String.
  def test_established_at_is_a_time_and_is_nil_when_the_session_is_down
    r = BGP::Daemon::Recorder.new('routes')
    assert_nil(r.established_at)
    r.update(keepalive)
    assert_kind_of(Time, r.established_at)
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, r.snapshot['established_at'])
    r.session_down!
    assert_nil(r.established_at)
  end

  # The timestamps are written with strftime rather than Time#iso8601,
  # so the file needs no require 'time'. Same String either way, which
  # is the claim this pins.
  def test_the_timestamps_are_iso_8601_with_milliseconds
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, speaker.state['updated_at'])
    assert_equal([], File.read(File.expand_path('../../../bgp/daemon/speaker.rb', __dir__))
                          .scan(/^require 'time'$/),
                 "bgp/daemon/speaker.rb must not require 'time': see the comment on Recorder#iso")
  end

  # ====================================================================
  # The administrative state of one peer, which is what `peer.stop` and
  # `peer.start` act on.

  def test_a_peer_is_found_by_its_address_and_an_unknown_one_is_named
    s = speaker
    assert_equal('10.0.0.2', s.peer('10.0.0.2').address)
    assert_nil(s.peer('192.0.2.1'))
    e = assert_raise(ArgumentError) { s.peer!('192.0.2.1') }
    assert_match(/192\.0\.2\.1/, e.message)
    assert_match(/10\.0\.0\.2/, e.message, 'the refusal names the ones there are')
  end

  def test_a_speaker_with_no_neighbors_says_it_has_none
    e = assert_raise(ArgumentError) do
      BGP::Daemon::Speaker.new('as' => 65_000, 'router_id' => '10.0.0.1',
                               'neighbors' => []).peer!('10.0.0.2')
    end
    assert_match(/has none/, e.message)
  end

  # **The shutdown flag is the whole difference between `peer.stop` and
  # `peer.clear`**: without it the reconnect loop dials again after the
  # retry interval and an administrative stop reads as a session that
  # flapped.
  def test_admin_stop_sets_the_flag_and_clear_does_not
    peer = speaker.peer('10.0.0.2')
    assert_equal(false, peer.shutdown?)
    peer.admin_stop
    assert_equal(true, peer.shutdown?)
    peer.admin_start
    assert_equal(false, peer.shutdown?)
    peer.clear
    assert_equal(false, peer.shutdown?, 'a clear leaves the configuration alone')
  end

  # A passive peer cannot be stopped by not dialling, so a shut down one
  # refuses the connection the listener handed it. The socket is closed
  # rather than kept, or the peer would hold a session it will not run.
  def test_a_shut_down_peer_refuses_a_connection_it_is_handed
    peer = speaker.peer('10.0.0.2')
    peer.admin_stop
    sock = FakeSocket.new
    peer.accept(sock)
    assert_equal(true, sock.closed?)
    # And the other way, so this does not pass for a peer that refuses
    # every connection: a peer that is up again runs no session on a
    # socket this fake could serve, so the claim is narrowed to the one
    # thing a caller can see without a real socket, which is that the
    # shut down peer closed it.
    assert_equal(false, speaker.peer('10.0.0.2').shutdown?)
  end

  # The reconnect loop waits while shut down rather than ending, which is
  # what makes a start instant and keeps a second dialling thread from
  # being started beside one that is still sleeping out its retry
  # interval. Matched as code, since the alternative is a test whose
  # bound is machine timing.
  def test_the_reconnect_loop_waits_while_shut_down_rather_than_ending
    src = File.read(File.expand_path('../../../bgp/daemon/speaker.rb', __dir__))
    body = src[/^      def run_active\n(.*?)^      end$/m, 1]
    assert_not_nil(body, 'Peer#run_active must still be there')
    assert_match(/^        @thread \|\|= Thread\.new do$/, body,
                 'one thread for the life of the Speaker, and not one per start')
    assert_match(/^            wait_while_shutdown$/, body)
    assert_match(/^            backoff$/, body)
    assert_equal([], body.scan(/^\s+sleep\(/),
                 'it waits on the condition variable, so a stop during the retry ' \
                 'interval is noticed at once instead of being followed by one more dial')
  end

  # next_session: the capabilities and End-of-RIB of the next session
  # alone, which bgp4r-sim's graceful restart behaviours use. What the
  # session reads, set as run_session sets it.
  def test_next_session_changes_what_the_session_reads
    peer = speaker.peer('10.0.0.2')
    assert_equal([{}, false, false], [peer.session_changes, peer.quiet?, peer.end_of_rib?])
    peer.instance_variable_set(:@session, { 'capabilities' => ['route_refresh'], 'end_of_rib' => true, 'quiet' => true })
    assert_equal([true, true], [peer.quiet?, peer.end_of_rib?])
    n = peer.send(:new_neighbor)
    assert_equal([BGP::OPT_PARM::CAP::Route_refresh], n.instance_variable_get(:@opt_parms).collect(&:class),
                 'the changed list, not the config\'s as4_byte')
    gr = speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001, 'graceful_restart' => {} }]).peer('10.0.0.2')
    assert_equal(true, gr.end_of_rib?)
    gr.instance_variable_set(:@session, { 'end_of_rib' => false })
    assert_equal(false, gr.end_of_rib?, 'the session says no End-of-RIB, GR or not')
  end

  # It holds until a session reaches Established: one that fails before
  # does not use it up.
  def test_next_session_outlives_a_session_that_never_came_up
    peer = speaker('local_address' => '127.0.0.1').peer('10.0.0.2')
    peer.next_session(:quiet => true)
    assert_equal({ 'quiet' => true }, peer.instance_variable_get(:@next_session), 'keys as Strings')
    a, b = UNIXSocket.pair
    b.close
    peer.send(:run_session, a)
    assert_equal(true, peer.quiet?, 'the failed session had it')
    assert_equal({ 'quiet' => true }, peer.instance_variable_get(:@next_session), 'and it is still there')
    peer.next_session(nil)
    assert_nil(peer.instance_variable_get(:@next_session))
  end

  def test_redial_refuses_a_peer_with_no_session
    e = assert_raise(BGP::Daemon::NoSession) { speaker.peer('10.0.0.2').redial }
    assert_match(/no established session to 10\.0\.0\.2/, e.message)
  end

  # A ROUTE-REFRESH needs a session to go on, so what is here is the
  # refusal and the message built; what reaches the wire is
  # test/functional/daemon_test.rb's.
  def test_refresh_refuses_a_session_that_is_not_established
    e = assert_raise(ArgumentError) { speaker.peer('10.0.0.2').refresh }
    assert_match(/10\.0\.0\.2/, e.message)
    assert_match(/not established/, e.message)
  end

  # ---- the injected logger ----

  # **One logger reaches everything under a speaker**, which is what makes
  # two of them in one process able to log apart: before this every line
  # went to the process-wide Log whatever a program configured. Each of
  # these is a separate wiring site, so a missed one is a line a program
  # cannot redirect.
  def test_the_logger_reaches_every_object_under_a_speaker
    mine = ->(_level, _message) {}
    s = speaker_with_logger(mine, 'rib' => true)
    assert_same(mine, s.logger, 'the speaker itself')
    assert_same(mine, s.events.logger, 'its shared event stream')
    assert_same(mine, s.rib.logger, 'its table, and so the three objects the table builds')
    assert_same(mine, s.peers.first.send(:new_neighbor).logger, 'every session')
  end

  # The two BGP::IO threads log too, and they are set after construction
  # rather than passed, since their constructor takes observers as a
  # splat. So the only thing that can say they were wired is reading
  # init_io, which needs no socket.
  def test_the_two_io_threads_take_the_sessions_logger
    mine = ->(_level, _message) {}
    n = BGP::Neighbor.new(:my_as => 1, :id => '1.1.1.1', :remote_addr => '10.0.0.2',
                          :logger => mine)
    n.instance_variable_set(:@socket, nil)
    n.send(:init_io)
    assert_same(mine, n.instance_variable_get(:@in).logger)
    assert_same(mine, n.instance_variable_get(:@out).logger)
  ensure
    n.instance_variable_get(:@in)&.thread&.kill
    n.instance_variable_get(:@out)&.exit
  end

  # With no logger every one of them answers nil, so each falls back to
  # the process-wide Log, which is where these lines always went. That is
  # what makes every node file and every topology behave as it did.
  def test_a_speaker_with_no_logger_leaves_everything_on_the_process_log
    s = speaker('rib' => true)
    assert_nil(s.logger)
    assert_nil(s.events.logger)
    assert_nil(s.rib.logger)
    assert_nil(s.peers.first.send(:new_neighbor).logger)
  end

  # **A speaker handed a logger does not touch the process log**, and the
  # guard is the point rather than tidiness: `run` is lab/speaker.rb's own
  # main loop and one process there is one node, so configuring Log is
  # right. A speaker inside a program that gave it a callable is not
  # using Log, so setting Log.level would change a destination it does
  # not write to and another speaker in the same process may.
  def test_setup_log_leaves_the_process_log_alone_when_a_logger_was_given
    state = [Log.class_variable_get(:@@logger)]
    Log.class_variable_set(:@@logger, nil)
    speaker_with_logger(->(_l, _m) {}, 'log_level' => 'debug').send(:setup_log)
    assert_nil(Log.class_variable_get(:@@logger), 'nothing was created')
    # And with no logger it still does what lab/speaker.rb needs.
    speaker('log_level' => 'debug').send(:setup_log)
    assert_not_nil(Log.class_variable_get(:@@logger))
    assert_match(/DEBUG/, Log.level)
  ensure
    Log.class_variable_set(:@@logger, state[0])
  end

  # cluster_id is one value with two readers: the export side prepends it
  # to a CLUSTER_LIST and the decision process drops a route that already
  # carries it (RFC 4456 section 8). The Table used to be built without
  # it, so the decision process loop checked the router ID instead.
  def test_the_decision_process_takes_the_cluster_id_the_export_side_writes
    s = speaker('router_id' => '1.1.1.1',
                'export' => { 'route_reflector' => true, 'cluster_id' => '9.9.9.9' })
    assert_equal('9.9.9.9', s.send(:export_options)[:export].cluster_id)
    assert_equal('9.9.9.9', s.rib.decision.cluster_id)
  end

  # The behaviour that follows from it: a route reflected back to us by a
  # second reflector of our cluster is not usable. Before the fix it was.
  def test_a_route_carrying_our_cluster_id_is_not_usable
    s = speaker('router_id' => '1.1.1.1',
                'export' => { 'route_reflector' => true, 'cluster_id' => '9.9.9.9' })
    peer = BGP::Rib::Peer.new(address: '10.0.0.3', remote_as: 65_000,
                              router_id: '3.3.3.3', local_as: 65_000)
    pa = BGP::Path_attribute.new(BGP::Origin.new(0), BGP::Next_hop.new('10.0.0.3'),
                                 BGP::As_path.new, BGP::Local_pref.new(100),
                                 BGP::Originator_id.new('4.4.4.4'),
                                 BGP::Cluster_list.new('9.9.9.9'))
    route = BGP::Rib::Route.new('10.1.0.0/16', pa, peer)
    assert_equal(:cluster_list_loop, s.rib.decision.ineligible_reason(route))
  end

  # A neighbor key nothing reads used to be ignored, so a typo ran the
  # session with the default and said nothing. It is refused now, naming
  # the key and every key there is.
  def test_an_unknown_neighbor_key_is_refused_and_names_the_ones_there_are
    e = assert_raise(ArgumentError) do
      speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001, 'hold_tme' => 30 }])
    end
    assert_match(/neighbor 10\.0\.0\.2/, e.message)
    assert_match(/unknown key\(s\) hold_tme/, e.message)
    BGP::Daemon::Peer::KEYS.each { |k| assert_match(/\b#{k}\b/, e.message) }
  end

  # Pull request 7: a CE neighbor's VRF has to be one of the vrfs.
  def test_a_ce_neighbors_vrf_must_be_configured
    ce = { 'address' => '192.168.1.2', 'as' => 65_101, 'vrf' => 'B' }
    e = assert_raise(ArgumentError) do
      speaker('neighbors' => [ce], 'vrfs' => [{ 'name' => 'A', 'table' => 100, 'import' => ['65000:100'] }])
    end
    assert_equal('neighbor 192.168.1.2: vrf B is not in vrfs:', e.message)
    s = speaker('neighbors' => [ce.merge('vrf' => 'A')], 'vrfs' => [{ 'name' => 'A', 'table' => 100, 'import' => ['65000:100'] }])
    assert_not_nil(s.ce_table)
    assert_not_nil(s.vrf_ce_exporter)
    assert_equal('A', s.peers.first.vrf)
  end

  # Pull request 6: a speaker that reflects unicast reflects VPN routes,
  # by a client flag or by export: route_reflector; one that does not,
  # does not.
  def test_a_route_reflector_reflects_vpn_routes_too
    pe = { 'address' => '10.255.0.1', 'as' => 65_000 }
    assert_nil(speaker('neighbors' => [pe]).vpn_reflector)
    assert_not_nil(speaker('neighbors' => [pe.merge('route_reflector_client' => true)]).vpn_reflector)
    assert_not_nil(speaker('neighbors' => [pe], 'export' => { 'route_reflector' => true }).vpn_reflector)
  end

  # docs/design/evpn.md, pull request 4: and EVPN routes, the same way.
  def test_a_route_reflector_reflects_evpn_routes_too
    pe = { 'address' => '10.255.0.1', 'as' => 65_000 }
    assert_nil(speaker('neighbors' => [pe]).evpn_reflector)
    assert_not_nil(speaker('neighbors' => [pe.merge('route_reflector_client' => true)]).evpn_reflector)
    assert_not_nil(speaker('neighbors' => [pe], 'export' => { 'route_reflector' => true }).evpn_reflector)
  end

  def test_every_listed_key_is_accepted
    config = { 'address' => '10.0.0.2', 'as' => 65_001, 'capabilities' => [],
               'connect' => false, 'description' => 'd', 'hold_time' => 30,
               'open_timeout' => 5, 'port' => 179, 'record' => 'routes', 'retry' => 2,
               'route_reflector_client' => false, 'vrf' => 'A', 'as_override' => true, 'soo' => '65000:11',
               'bfd' => false, 'ttl_security' => 1, 'password' => 's3cret', 'end_of_rib' => true,
               'refresh_stale_time' => 180, 'graceful_restart' => { 'stale_time' => 60 },
               # nil: a VRF's CE refuses it, graceful_restart_test.rb.
               'long_lived_graceful_restart' => nil,
               # nil: with a password it is refused, tcp_auth_test.rb.
               'tcp_ao' => nil,
               # false: true needs an srv6: block, srv6_test.rb.
               'srv6' => false }
    assert_equal(BGP::Daemon::Peer::KEYS.sort, config.keys.sort, 'the case covers every key')
    assert_nothing_raised do
      speaker('neighbors' => [config], 'vrfs' => [{ 'name' => 'A', 'table' => 100, 'import' => ['65000:100'] }])
    end
  end

  # A commit reaches a running Peer through reconfigure, so the same
  # refusal has to be there too.
  def test_reconfigure_refuses_an_unknown_key
    peer = speaker.peers.first
    e = assert_raise(ArgumentError) do
      peer.reconfigure('address' => '10.0.0.2', 'as' => 65_001, 'conect' => true)
    end
    assert_match(/unknown key\(s\) conect/, e.message)
    assert_equal(65_001, peer.remote_as, 'the running configuration is untouched')
    assert_nil(peer.config['conect'])
  end

  # The list cannot drift from the code: every key the Peer class reads
  # off its configuration is listed, and every listed key is read
  # somewhere in the library. Read as text, because the reads are
  # `@config['x']` and `config.fetch('x', ...)` spread over the class.
  def test_every_key_a_peer_reads_is_listed
    src = File.read(File.expand_path('../../../bgp/daemon/speaker.rb', __dir__))
    body = src[/^    class Peer\b.*?^    end$/m]
    assert_not_nil(body, 'found the Peer class')
    read = body.scan(/\bconfig(?:\.fetch\(|\[)'([a-z_]+)'/).flatten.uniq
    assert_operator(read.size, :>=, 8, 'the pattern finds the reads')
    assert_equal([], read - BGP::Daemon::Peer::KEYS, 'read by Peer and not listed in KEYS')
    lib = Dir[File.expand_path('../../../bgp/**/*.rb', __dir__)].map { |f| File.read(f) }.join
    BGP::Daemon::Peer::KEYS.each do |k|
      assert_match(/config(?:\.fetch\(|\[)'#{k}'/, lib, "#{k} is listed and nothing reads it")
    end
  end

  # ---- route_reflector_client ----

  # Three internal neighbors, two of them flagged, and whatever export
  # block a test adds.
  def reflector(export = nil, flags = [true, true, nil])
    neighbors = %w[10.0.0.2 10.0.0.3 10.0.0.4].zip(flags).map do |a, f|
      n = { 'address' => a, 'as' => 65_000 }
      n['route_reflector_client'] = f unless f.nil?
      n
    end
    extra = { 'neighbors' => neighbors }
    extra['export'] = export if export
    speaker(extra)
  end

  # The flag is the client list and turns reflection on by itself, as
  # IOS's `route-reflector-client` does. With no export block the
  # speaker still builds a table and advertises.
  def test_the_flags_are_the_client_list_and_turn_reflection_on
    s = reflector
    assert_not_nil(s.rib, 'a client flag implies a table')
    s.start_rib
    begin
      assert_not_nil(s.router, 'a client flag starts a Router with no export block')
    ensure
      s.stop_rib
    end
    export = s.send(:export_options)[:export]
    assert(export.route_reflector?)
    assert_equal(%w[10.0.0.2 10.0.0.3], export.clients)
  end

  # The other export keys still reach Export beside the flags.
  def test_the_flags_sit_beside_the_other_export_keys
    export = reflector('cluster_id' => '9.9.9.9').send(:export_options)[:export]
    assert_equal('9.9.9.9', export.cluster_id)
    assert_equal(%w[10.0.0.2 10.0.0.3], export.clients)
  end

  # With no flag nothing changes: no export block is no Export at all.
  def test_with_no_flag_nothing_reflects
    s = reflector(nil, [nil, false, nil])
    assert(!s.send(:advertise?))
    assert_nil(s.send(:export_options)[:export])
  end

  # The flag decides RFC 4456 section 6's matrix: a route from the
  # non-client goes to a client and not to the other non-client.
  def test_the_flag_decides_who_gets_a_reflected_route
    export = reflector(nil, [true, nil, nil]).send(:export_options)[:export]
    peer = ->(a) { BGP::Rib::Peer.new(address: a, remote_as: 65_000, router_id: a, local_as: 65_000) }
    assert(export.client?(peer['10.0.0.2']))
    assert(!export.client?(peer['10.0.0.3']))
  end

  def test_a_flag_that_is_not_a_boolean_is_refused
    e = assert_raise(ArgumentError) { reflector(nil, ['yes', nil, nil]) }
    assert_match(/neighbor 10\.0\.0\.2: route_reflector_client is true or false, not "yes"/, e.message)
  end

  def test_a_flag_on_an_external_peer_is_refused
    e = assert_raise(ArgumentError) do
      speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001, 'route_reflector_client' => true }])
    end
    assert_match(/neighbor 10\.0\.0\.2: route_reflector_client on an external peer/, e.message)
  end

  def test_a_flag_beside_export_clients_is_refused
    e = assert_raise(ArgumentError) { reflector('clients' => ['10.0.0.2']) }
    assert_match(/clients and a neighbor route_reflector_client flag cannot both be given/, e.message)
  end

  # An empty list too, since `clients: []` and no key mean opposite things.
  def test_a_flag_beside_an_empty_export_clients_is_refused
    assert_raise(ArgumentError) { reflector('clients' => []) }
  end

  def test_a_flag_beside_route_reflector_false_is_refused
    e = assert_raise(ArgumentError) { reflector('route_reflector' => false) }
    assert_match(/route_reflector is false and a neighbor is a route_reflector_client/, e.message)
  end

  # route_reflector: true beside the flags says the same thing twice.
  def test_a_flag_beside_route_reflector_true_is_accepted
    assert(reflector('route_reflector' => true).send(:export_options)[:export].route_reflector?)
  end

  # With no cluster_id the default stays the router ID, on both sides.
  def test_with_no_cluster_id_both_sides_use_the_router_id
    s = speaker('router_id' => '1.1.1.1', 'export' => { 'route_reflector' => true })
    assert_equal('1.1.1.1', s.rib.decision.cluster_id)
    assert_equal('1.1.1.1', s.send(:export_options)[:export].cluster_id)
  end

  # default_local_pref has the same two readers: what an internal peer is
  # sent for a route with no LOCAL_PREF, and what that route is ranked at
  # here. A router that ranked at 100 and advertised 200 would disagree
  # with its own clients about the same route.
  def test_the_decision_process_takes_the_default_local_pref_the_export_side_sends
    s = speaker('export' => { 'default_local_pref' => 200 })
    assert_equal(200, s.send(:export_options)[:export].default_local_pref)
    peer = BGP::Rib::Peer.new(address: '10.0.0.2', remote_as: 65_001,
                              router_id: '2.2.2.2', local_as: 65_000)
    pa = BGP::Path_attribute.new(BGP::Origin.new(0), BGP::Next_hop.new('10.0.0.2'),
                                 BGP::As_path.new(65_001))
    route = BGP::Rib::Route.new('10.1.0.0/16', pa, peer)
    assert_equal(200, s.rib.decision.degree_of_preference(route))
  end

  # docs/design/evpn.md, pull request 2: the MAC-VRFs are built from
  # macvrfs:, their RD defaulting to local_address, else the router ID;
  # evpn: takes only the keys it knows; and with no macvrfs: there are
  # none, and no vtep4rd is dialled.
  def test_macvrfs_and_the_evpn_block
    assert_nil(speaker.macvrfs)
    s = speaker('local_address' => '10.255.0.12', 'macvrfs' => [{ 'vni' => 100 }],
                'evpn' => { 'vtep' => '/tmp/v.sock' })
    assert_equal([[100, '10.255.0.12:100']], s.macvrfs.macvrfs.collect { |m| [m.vni, m.rd] })
    assert_equal('/tmp/v.sock', s.vtep_path)
    assert_equal('10.0.0.1:100', speaker('macvrfs' => [{ 'vni' => 100 }]).macvrfs.macvrfs.first.rd)
    e = assert_raise(ArgumentError) { speaker('macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'duplicates' => 1 }) }
    assert_equal('evpn: unknown key(s) duplicates: use one of vtep, duplicate, vtep_hold, seq_memory, labels', e.message)
    m = speaker('macvrfs' => [{ 'vni' => 100 }],
                'evpn' => { 'duplicate' => { 'moves' => 3, 'seconds' => 60 }, 'vtep_hold' => 10 }).macvrfs
    assert_equal([3, 60, 10, 60], [m.moves_limit, m.seconds, m.hold, m.seq_memory], 'seq_memory follows seconds')
    assert_equal([5, 180, 30, 180],
                 speaker('macvrfs' => [{ 'vni' => 100 }]).macvrfs.then { |x| [x.moves_limit, x.seconds, x.hold, x.seq_memory] })
    assert_equal(20, speaker('macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'seq_memory' => 20 }).macvrfs.seq_memory)
    e = assert_raise(ArgumentError) { speaker('macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'seq_memory' => 'x' }) }
    assert_equal('evpn: seq_memory: "x" is not a positive number', e.message)
    e = assert_raise(ArgumentError) { speaker('macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'vtep_hold' => 0 }) }
    assert_equal('evpn: vtep_hold: 0 is not a positive number', e.message)
    e = assert_raise(ArgumentError) { speaker('macvrfs' => [{ 'vni' => 100 }], 'evpn' => { 'duplicate' => { 'n' => 1 } }) }
    assert_equal('evpn: duplicate: unknown key(s) n: use one of moves, seconds', e.message)
    e = assert_raise(ArgumentError) { speaker('evpn' => 'x') }
    assert_equal('evpn: is a mapping', e.message)
  end

  private

  def speaker_with_logger(logger, extra = {})
    BGP::Daemon::Speaker.new({ 'as' => 65_000, 'router_id' => '10.0.0.1',
                               'neighbors' => [{ 'address' => '10.0.0.2',
                                                 'as' => 65_001 }] }.merge(extra),
                             :logger => logger)
  end

  def keepalive ; BGP::Keepalive.new ; end

  # Enough of a socket for Peer#accept, which either closes it or hands
  # it to a session thread.
  class FakeSocket
    def initialize ; @closed = false ; end
    def close ; @closed = true ; end
    def closed? ; @closed ; end
    def local_address ; self ; end
    def ip_address ; '10.0.0.1' ; end
  end

  # Every speaker keeps a BGP-LS table, and only a `link_state:` block
  # makes a Producer. A bad block stops the speaker at start, naming
  # the key, as `export:` does.
  def test_a_link_state_block_makes_a_producer
    assert_instance_of(BGP::Daemon::LinkStateTable, speaker.link_state)
    assert_nil(speaker.link_state_producer)
    s = speaker('link_state' => { 'isisd' => '/tmp/none.sock', 'levels' => [1, 2], 'peers' => ['10.0.0.2'] })
    assert_equal([1, 2], s.link_state_producer.levels)
    assert_equal([], s.link_state_rows)
    e = assert_raise(ArgumentError) { speaker('link_state' => { 'peer' => ['10.0.0.2'] }) }
    assert_match(/link_state: unknown key\(s\) peer/, e.message)
    e = assert_raise(ArgumentError) { speaker('link_state' => { 'peers' => ['10.0.0.9'] }) }
    assert_match(/10\.0\.0\.9 are not configured neighbors/, e.message)
  end

  # `{mbgp: bgp_ls}` in a neighbor block is 16388/71 on the wire.
  def test_mbgp_bgp_ls_is_a_capability_a_neighbor_block_takes
    s = speaker('neighbors' => [{ 'address' => '10.0.0.2', 'as' => 65_001,
                                  'capabilities' => ['as4_byte', { 'mbgp' => 'bgp_ls' }] }])
    n = s.peers.first.send(:new_neighbor)
    mbgp = n.instance_variable_get(:@opt_parms).find { |c| c.is_a?(BGP::OPT_PARM::CAP::Mbgp) }
    assert_equal([16_388, 71], [mbgp.afi, mbgp.safi])
  end
end
