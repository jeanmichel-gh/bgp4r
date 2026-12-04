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
require 'bgp/daemon'
require 'test/helpers/fake_isisd'

# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
#
# A PE's SRv6 SIDs: the srv6: block, the locator, the functions and the
# seg6local routes, against a fake `ip` and a fake isisd.
# docs/design/srv6-services.md, pull request 4.
class TestBgpDaemonSrv6 < Test::Unit::TestCase

  STATIC = { 'prefix' => 'fc00:0:1::/48', 'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 } }.freeze

  # The kernel's seg6local routes, as `ip -j -6 route show proto bgp`
  # answers them, and strict mode; and its local routes, the MAC-VRFs'
  # SIDs, as `ip -j -6 route show table local proto bgp` answers them
  # (measured, iproute2 6.19).
  class Kernel
    attr_reader :sent, :sids, :locals
    attr_accessor :strict, :refuse, :main_as_name

    def initialize
      @sent = []
      @sids = {}
      @locals = []
      @strict = '1'
    end

    def call(argv)
      line = argv.join(' ')
      @sent << line unless line.include?(' -j ') || argv.first == 'sysctl'
      case argv
      in ['sysctl', '-n', 'net.vrf.strict_mode']
        result(argv, 0, "#{@strict}\n")
      in ['ip', '-j', '-6', 'route', 'show', 'proto', 'bgp']
        result(argv, 0, JSON.generate(@sids.collect do |sid, (action, table, dev)|
          t = @main_as_name && table == '254' ? 'main' : table
          { 'dst' => sid, 'encap' => { 'encap_type' => 'seg6local', 'action' => action, 'vrftable' => t }, 'dev' => dev }
        end))
      in ['ip', '-6', 'route', 'replace', sid, 'encap', 'seg6local', 'action', action, 'vrftable', table, 'dev', dev, 'proto', 'bgp']
        return result(argv, 2, "Error: Table has no associated VRF device.\n") if @refuse == dev
        @sids[sid] = [action, table, dev]
        result(argv, 0, '')
      in ['ip', '-j', '-6', 'route', 'show', 'table', 'local', 'proto', 'bgp']
        result(argv, 0, JSON.generate(@locals.collect { |s| { 'type' => 'local', 'dst' => s, 'dev' => 'lo' } }))
      in ['ip', '-6', 'route', 'replace', 'local', sid, 'dev', 'lo', 'proto', 'bgp']
        @locals |= [sid]
        result(argv, 0, '')
      in ['ip', '-6', 'route', 'del', 'local', sid, 'dev', 'lo', 'proto', 'bgp']
        @locals.delete(sid)
        result(argv, 0, '')
      in ['ip', '-6', '-j', 'route', 'get', 'fibmatch', sid]
        @fibmatch ? result(argv, 0, @fibmatch) : result(argv, 2, "RTNETLINK answers: Network is unreachable\n")
      in ['ip', '-6', 'route', 'del', sid, 'proto', 'bgp']
        @sids.delete(sid)
        result(argv, 0, '')
      end
    end

    def result(argv, status, out) ; BGP::Rib::Fib::IpRoute::Result.new(argv, status, out) ; end
  end

  def setup
    @kernel = Kernel.new
    @vrfs = BGP::Rib::Vrf.list([
      { 'name' => 'A', 'table' => 100, 'rd' => '65000:1', 'import' => ['65000:100'], 'export' => ['65000:100'] },
      { 'name' => 'B', 'table' => 200, 'rd' => '65000:2', 'export' => ['65000:200'], 'srv6' => 'per_af' },
      { 'name' => 'C', 'table' => 300, 'import' => ['65000:300'] }])
  end

  def teardown
    @srv6&.stop
    @isisd&.stop
  end

  def srv6(config, **opts)
    @srv6 = BGP::Daemon::Srv6.new(config, @vrfs, runner: @kernel, **opts)
  end

  def refused(config)
    BGP::Daemon::Srv6.check(config)
    nil
  rescue ArgumentError => e
    e.message
  end

  def test_what_the_block_refuses
    assert_equal('srv6: is a mapping', refused('main'))
    assert_match(/\Asrv6: locator is required/, refused({}))
    assert_equal('srv6: unknown key(s) locatr: use one of locator, isisd, functions, encap, transposition, next_hop, ' \
                 'global, main_vrf',
                 refused('locatr' => 'main'))
    assert_equal('srv6: encap is encap or encap.red, not inline', refused('locator' => 'main', 'encap' => 'inline'))
    assert_equal('srv6: transposition is true or false, not "yes"', refused('locator' => 'main', 'transposition' => 'yes'))
    assert_equal('srv6: next_hop 10.0.0.1 is not an IPv6 address (RFC 9252 section 5)',
                 refused('locator' => 'main', 'next_hop' => '10.0.0.1'))
    assert_match(/isisd names where a locator is read/, refused('locator' => STATIC, 'isisd' => '/x'))
    assert_match(/prefix "10.0.0.0\/8" is not an IPv6 prefix/, refused('locator' => STATIC.merge('prefix' => '10.0.0.0/8')))
    assert_match(/structure: \{ block:, node:, function:, argument: \} is required/,
                 refused('locator' => { 'prefix' => 'fc00::/48' }))
    assert_match(/functions: start and size are numbers/, refused('locator' => 'main', 'functions' => { 'size' => 0 }))
    assert_nil(refused('locator' => 'main'))
    # Pull request 5, the global table.
    assert_match(/global needs main_vrf/, refused('locator' => 'main', 'global' => { 'ipv4' => true }))
    assert_equal('srv6: global: unknown key(s) v4: use ipv4 and ipv6', refused('locator' => 'main', 'global' => { 'v4' => true }))
    assert_equal('srv6: global: ipv6 is true or false, not 1', refused('locator' => 'main', 'global' => { 'ipv6' => 1 }))
    assert_nil(refused('locator' => 'main', 'global' => { 'ipv4' => false }), 'off needs no device')
  end

  # RFC 9252 sections 5.3 and 5.4: one SID per global family, End.DT4 and
  # End.DT6, vrftable 254 on main_vrf (measured: End.DT6 with the legacy
  # `table 254` loses the reply). They come after the VRFs' functions.
  def test_the_global_table_gets_a_sid_per_family
    s = srv6({ 'locator' => STATIC, 'global' => { 'ipv4' => true, 'ipv6' => true }, 'main_vrf' => 'gmain' }).start
    assert_equal(['fc00:0:1:e003::', 'End.DT4', 'global', 254, 'ipv4', 'installed'],
                 s.rows[3].values_at('sid', 'behavior', 'vrf', 'table', 'family', 'state'))
    assert_equal(['End.DT6', '254', 'gmain'], @kernel.sids['fc00:0:1:e004::'])
    assert_equal('fc00:0:1:e003::', s.global_sid(1)['sid'])
    assert_equal('End.DT6', s.global_sid(2)['behavior'])
    assert_nil(s.sid_for('gmain', 1), 'a global SID is not a VRF\'s')
    assert(s.global?(1) && s.global?(2))
    assert(!srv6({ 'locator' => STATIC }).global?(1))
  end

  # The kernel reads vrftable 254 back as "main": a quiet sync must not
  # put the SIDs in again.
  def test_main_reads_back_as_254
    s = srv6({ 'locator' => STATIC, 'global' => { 'ipv6' => true }, 'main_vrf' => 'gmain' }).start
    @kernel.main_as_name = true
    @kernel.sent.clear
    s.sync!
    assert_equal([], @kernel.sent)
  end

  # A static locator: one End.DT46 for A, End.DT4 and End.DT6 for B
  # (per_af), none for C, which exports nothing; functions from 0xe000 in
  # configuration order, on each VRF's device.
  def test_a_static_locator_gives_out_the_functions_in_order
    s = srv6({ 'locator' => STATIC }).start
    assert_equal({ 'fc00:0:1:e000::' => ['End.DT46', '100', 'A'],
                   'fc00:0:1:e001::' => ['End.DT4', '200', 'B'],
                   'fc00:0:1:e002::' => ['End.DT6', '200', 'B'] }, @kernel.sids)
    assert_equal([['fc00:0:1:e000::', 0xe000, 'End.DT46', 'A', 100, nil, 'installed'],
                  ['fc00:0:1:e001::', 0xe001, 'End.DT4', 'B', 200, 'ipv4', 'installed'],
                  ['fc00:0:1:e002::', 0xe002, 'End.DT6', 'B', 200, 'ipv6', 'installed']],
                 s.rows.collect { |r| r.values_at('sid', 'function', 'behavior', 'vrf', 'table', 'family', 'state') })
    assert_equal({ 'sid' => 'fc00:0:1:e000::', 'behavior' => 'End.DT46', 'structure' => [32, 16, 16, 0] }, s.sid_for('A', 1))
    assert_equal(s.sid_for('A', 1), s.sid_for('A', 2), 'End.DT46 serves both families')
    assert_equal('End.DT4', s.sid_for('B', 1)['behavior'])
    assert_equal('End.DT6', s.sid_for('B', 2)['behavior'])
    assert_nil(s.sid_for('C', 1))
    assert_equal({ 'locator' => 'fc00:0:1::/48', 'prefix' => 'fc00:0:1::/48', 'structure' => STATIC['structure'],
                   'source' => 'static', 'error' => nil }, s.status)
  end

  # show.vrfs's srv6: one SID for End.DT46, a list per family with
  # per_af, none for a VRF that does not export; state says why one is
  # not installed, and before the locator is known there is no SID yet.
  def test_what_show_vrfs_says_of_each_vrf
    s = srv6({ 'locator' => STATIC }).start
    assert_equal({ 'sid' => 'fc00:0:1:e000::', 'behavior' => 'End.DT46', 'state' => 'installed' }, s.vrf_srv6('A'))
    assert_equal([{ 'sid' => 'fc00:0:1:e001::', 'behavior' => 'End.DT4', 'family' => 'ipv4', 'state' => 'installed' },
                  { 'sid' => 'fc00:0:1:e002::', 'behavior' => 'End.DT6', 'family' => 'ipv6', 'state' => 'installed' }],
                 s.vrf_srv6('B'))
    assert_nil(s.vrf_srv6('C'), 'C exports nothing')
    @kernel.refuse = 'B'
    @kernel.sids.clear
    s.sync!
    assert_match(/\Athe kernel refused it/, s.vrf_srv6('B').first['state'])
  end

  # The Speaker puts that on each show.vrfs row, and leaves a row alone
  # when there is no srv6: block or the VRF gives out no SID.
  def test_show_vrfs_rows_carry_it
    l3vpn = Struct.new(:vrf_rows).new([{ 'name' => 'A' }, { 'name' => 'C' }])
    speaker = BGP::Daemon::Speaker.allocate
    speaker.instance_variable_set(:@l3vpn, l3vpn)
    assert_equal([{ 'name' => 'A' }, { 'name' => 'C' }], speaker.vrfs_rows, 'no srv6: block')
    speaker.instance_variable_set(:@srv6, srv6({ 'locator' => STATIC }).start)
    assert_equal([{ 'name' => 'A', 'srv6' => { 'sid' => 'fc00:0:1:e000::', 'behavior' => 'End.DT46', 'state' => 'installed' } },
                  { 'name' => 'C' }], speaker.vrfs_rows)
  end

  # Read back: a SID removed by hand is put back by the next sync, and a
  # quiet sync sends nothing.
  def test_a_sid_removed_by_hand_is_put_back
    s = srv6({ 'locator' => STATIC }).start
    @kernel.sent.clear
    s.sync!
    assert_equal([], @kernel.sent, 'nothing to do')
    @kernel.sids.delete('fc00:0:1:e000::')
    s.sync!
    assert_equal(['ip -6 route replace fc00:0:1:e000:: encap seg6local action End.DT46 vrftable 100 dev A proto bgp'],
                 @kernel.sent)
  end

  # The spec's "In the kernel": vrftable needs strict mode, and with it 0
  # no SID is installed and none is sent.
  def test_with_strict_mode_off_no_sid_is_installed
    @kernel.strict = '0'
    s = srv6({ 'locator' => STATIC }).start
    assert_equal({}, @kernel.sids)
    assert_nil(s.sid_for('A', 1))
    assert_match(/strict_mode is 0/, s.rows.first['state'])
    @kernel.strict = '1'
    s.sync!
    assert_equal(3, @kernel.sids.size)
  end

  def test_a_refused_sid_is_not_given_out
    @kernel.refuse = 'B'
    s = srv6({ 'locator' => STATIC }).start
    assert_not_nil(s.sid_for('A', 1))
    assert_nil(s.sid_for('B', 1))
    assert_match(/\Athe kernel refused it: Error: Table has no associated VRF device/, s.rows[1]['state'])
  end

  # EVPN over SRv6 (docs/design/evpn-srv6.md, decisions 2 and 4): two
  # SIDs per SRv6 MAC-VRF, after the VRFs', each a local route.

  def macvrfs
    BGP::Rib::Macvrf.list([{ 'vni' => 100, 'encapsulation' => 'srv6' }, { 'vni' => 200 },
                           { 'vni' => 300, 'encapsulation' => 'srv6' }], address: '10.255.0.1', as: 65000)
  end

  def test_srv6_macvrfs_get_two_sids_each_after_the_vrfs
    s = srv6({ 'locator' => STATIC })
    s.add_macvrfs(macvrfs).start
    assert_equal(%w[fc00:0:1:e000:: fc00:0:1:e001:: fc00:0:1:e002::], @kernel.sids.keys, "the VRFs' SIDs do not move")
    assert_equal(%w[fc00:0:1:e003:: fc00:0:1:e004:: fc00:0:1:e005:: fc00:0:1:e006::], @kernel.locals)
    assert_include(@kernel.sent, 'ip -6 route replace local fc00:0:1:e003:: dev lo proto bgp')
    assert_equal([['fc00:0:1:e003::', 'End.DT2U', 100, nil, 'installed'], ['fc00:0:1:e004::', 'End.DT2M', 100, nil, 'installed'],
                  ['fc00:0:1:e005::', 'End.DT2U', 300, nil, 'installed'], ['fc00:0:1:e006::', 'End.DT2M', 300, nil, 'installed']],
                 s.rows.select { |r| r['macvrf'] }.collect { |r| r.values_at('sid', 'behavior', 'macvrf', 'vrf', 'state') })
    assert_equal({ 'unicast' => { 'sid' => 'fc00:0:1:e003::', 'behavior' => 'End.DT2U', 'structure' => [32, 16, 16, 0] },
                   'bum' => { 'sid' => 'fc00:0:1:e004::', 'behavior' => 'End.DT2M', 'structure' => [32, 16, 16, 0] } },
                 s.macvrf_sids(100))
    assert_nil(s.macvrf_sids(200), 'a VXLAN MAC-VRF has none')
    assert_nil(s.rows.find { |r| r['vrf'] == 'A' }['macvrf'], 'a VRF row has no macvrf')
    assert_nil(s.vrf_srv6(nil), 'no VRF row answers for a MAC-VRF')
  end

  # A local route needs no VRF, so strict mode holds back only the
  # vrftable SIDs.
  def test_with_strict_mode_off_the_macvrf_sids_are_still_installed
    @kernel.strict = '0'
    s = srv6({ 'locator' => STATIC })
    s.add_macvrfs(macvrfs).start
    assert_equal({}, @kernel.sids)
    assert_equal(4, @kernel.locals.size)
    assert_not_nil(s.macvrf_sids(100))
    assert_match(/strict_mode is 0/, s.rows.first['state'])
  end

  # Read back, as for a VRF's SID: one removed by hand is put back, a
  # quiet sync sends nothing, and stop removes them.
  def test_a_macvrf_sid_removed_by_hand_is_put_back_and_stop_removes_them
    s = srv6({ 'locator' => STATIC })
    s.add_macvrfs(macvrfs).start
    @kernel.sent.clear
    s.sync!
    assert_equal([], @kernel.sent, 'nothing to do')
    @kernel.locals.delete('fc00:0:1:e004::')
    s.sync!
    assert_equal(['ip -6 route replace local fc00:0:1:e004:: dev lo proto bgp'], @kernel.sent)
    s.stop
    assert_equal([], @kernel.locals)
    @srv6 = nil
  end

  # Decision 5: transposed, the function at the top of the 24-bit field;
  # otherwise the SID whole and Implicit NULL, 0x000030 (RFC 9252
  # section 6.2).
  def test_the_l2_prefix_sid
    sid = { 'sid' => 'fc00:0:1:e001::', 'behavior' => 'End.DT2U', 'structure' => [32, 16, 16, 0] }
    psid, field = BGP::Daemon::Srv6.l2_prefix_sid(sid, true)
    assert_equal(0xe00100, field, 'measured in the spec: 0xe001 gives 0xe00100')
    info = psid.srv6_l2_service.sid_information
    assert_equal(['fc00:0:1::', 23, 16, 48], [info.sid, info.behavior, info.structure.transposition_length,
                                              info.structure.transposition_offset])
    assert_nil(psid.srv6_l3_service)
    psid, field = BGP::Daemon::Srv6.l2_prefix_sid(sid, false)
    assert_equal(0x000030, field)
    info = psid.srv6_l2_service.sid_information
    assert_equal(['fc00:0:1:e001::', 0, 0], [info.sid, info.structure.transposition_length, info.structure.transposition_offset])
  end

  def test_stop_removes_what_it_installed
    s = srv6({ 'locator' => STATIC }).start
    s.stop
    assert_equal({}, @kernel.sids)
    @srv6 = nil
  end

  # Section 5.1: a function of more than 20 bits cannot be transposed;
  # and the functions must fit the function length.
  def test_functions_must_fit_the_locator
    wide = STATIC.merge('structure' => STATIC['structure'].merge('function' => 24))
    s = srv6({ 'locator' => wide })
    assert_match(/a 24 bit function cannot be transposed into a 20 bit label/, s.rows.first['error'])
    assert_equal('none', s.rows.first['state'])
    s2 = srv6({ 'locator' => wide, 'transposition' => false })
    assert_equal('fc00:0:1:e0::', s2.rows.first['sid'], 'a 24 bit function sits 24 bits lower')
    narrow = STATIC.merge('structure' => STATIC['structure'].merge('function' => 8))
    assert_match(/functions 57344 to 61439 do not fit a 8 bit function/, srv6({ 'locator' => narrow }).rows.first['error'])
    assert_equal('fc00:0:1:1000::', srv6({ 'locator' => narrow, 'functions' => { 'start' => 16, 'size' => 4 } }).rows.first['sid'])
  end

  # isisd's locator by name, from its show.srv6 (isis
  # lib/isis/daemon/views.rb): a function isisd holds is skipped.
  def isisd_srv6(held = [])
    { 'enabled' => true,
      'locators' => [{ 'name' => 'main', 'prefix' => 'fc00:0:1::/48', 'algorithm' => 0,
                       'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0 } }],
      'sids' => [{ 'sid' => 'fc00:0:1::', 'behavior' => 'End', 'kind' => 'end', 'locator' => 'main' },
                 { 'sid' => 'fc00:0:1:1::', 'behavior' => 'End.DT6', 'kind' => 'decap', 'locator' => 'main' }] +
                held.collect { |f| { 'sid' => format('fc00:0:1:%x::', f), 'behavior' => 'End.X', 'kind' => 'end_x', 'locator' => 'main' } } }
  end

  def wait_for(what)
    deadline = Time.now + 5
    until yield
      flunk("timed out waiting for #{what}") if Time.now > deadline
      sleep 0.02
    end
  end

  def test_isisds_locator_is_read_by_name
    @isisd = BGP::TestHelpers::FakeIsisd.new
    @isisd.srv6 = isisd_srv6([0xe001])
    s = srv6({ 'locator' => 'main', 'isisd' => @isisd.path }, retry_after: 0.05).start
    wait_for('the SIDs') { @kernel.sids.size == 3 }
    assert_equal(%w[fc00:0:1:e000:: fc00:0:1:e002:: fc00:0:1:e003::], @kernel.sids.keys.sort,
                 'e001 is isisd\'s End.X, so it is skipped')
    assert_equal('isisd', s.status['source'])
    assert_equal(%w[events.subscribe show.srv6], @isisd.requests.collect { |r| r['method'] })
  end

  # Each `srv6` event is a reason to read show.srv6 again.
  def test_an_srv6_event_reads_isisd_again
    @isisd = BGP::TestHelpers::FakeIsisd.new
    @isisd.srv6 = isisd_srv6
    s = srv6({ 'locator' => 'main', 'isisd' => @isisd.path }, retry_after: 0.05).start
    wait_for('the SIDs') { @kernel.sids.size == 3 }
    @isisd.event('kind' => 'srv6', 'message' => 'policy.srv6 withdraws main fc00:0:1::/48', 'data' => {})
    wait_for('a second read') { @isisd.requests.count { |r| r['method'] == 'show.srv6' } == 2 }
    @isisd.event('kind' => 'spf', 'data' => { 'level' => 2 })
    sleep 0.2
    assert_equal(2, @isisd.requests.count { |r| r['method'] == 'show.srv6' }, 'not on another kind')
    assert_not_nil(s.sid_for('A', 1))
  end

  def test_a_locator_isisd_does_not_have_gives_no_sid
    @isisd = BGP::TestHelpers::FakeIsisd.new
    @isisd.srv6 = isisd_srv6
    s = srv6({ 'locator' => 'other', 'isisd' => @isisd.path }, retry_after: 0.05).start
    wait_for('the answer') { s.rows.first['error'] }
    assert_equal('isisd has no SRv6 locator named other', s.rows.first['error'])
    assert_equal({}, @kernel.sids)
    assert_nil(s.status)
  end

  def test_with_no_isisd_it_says_so_and_keeps_trying
    s = srv6({ 'locator' => 'main', 'isisd' => '/nonexistent/isisd.sock' }, retry_after: 0.05).start
    wait_for('the error') { s.rows.first['error'] }
    assert_match(%r{\Aisisd at /nonexistent/isisd.sock: }, s.rows.first['error'])
  end

  def test_a_listener_is_told_of_a_change
    calls = 0
    s = srv6({ 'locator' => STATIC })
    s.on_change { calls += 1 }
    s.start
    assert_equal(1, calls, 'the SIDs went in')
    s.sync!
    assert_equal(1, calls, 'nothing changed')
  end

  # --- The Speaker's side: the neighbor key and the block -----------

  def speaker(neighbor, extra = {})
    BGP::Daemon::Speaker.new({ 'as' => 65_000, 'router_id' => '10.0.0.1',
                               'neighbors' => [{ 'address' => 'fc00:12::2', 'as' => 65_000 }.merge(neighbor)] }.merge(extra),
                             :ip_runner => @kernel)
  end

  def speaker_refused(neighbor, extra = {})
    speaker(neighbor, extra)
    nil
  rescue ArgumentError => e
    e.message
  end

  VPN4 = ['mbgp_ipv4_mpls_vpn_unicast'].freeze
  ENH = { 'extended_nexthop' => [1, 128, 2] }.freeze

  # An SRv6 MAC-VRF needs an srv6: block and an IPv6 address; given both,
  # the PE gives it its two SIDs at start, after the VRFs'.
  def test_what_an_srv6_macvrf_needs
    mv = { 'macvrfs' => [{ 'vni' => 100, 'encapsulation' => 'srv6' }], 'evpn' => { 'vtep' => '/nonexistent' } }
    assert_equal('macvrf 100: encapsulation srv6 needs an srv6: block', speaker_refused({}, mv))
    assert_match(/macvrf 100: encapsulation srv6 needs an IPv6 address: srv6: next_hop/,
                 speaker_refused({}, mv.merge('srv6' => { 'locator' => STATIC })))
    sp = speaker({}, mv.merge('srv6' => { 'locator' => STATIC, 'next_hop' => 'fc00:0:1::1' }))
    assert_equal('fc00:0:1::1', sp.evpn_srv6_address)
    sp.srv6.sync!
    assert_equal(%w[fc00:0:1:e000:: fc00:0:1:e001::], @kernel.locals)
    assert_equal('End.DT2M', sp.srv6.macvrf_sids(100)['bum']['behavior'])
  end

  def test_what_a_neighbor_s_srv6_needs
    assert_equal('neighbor fc00:12::2: srv6 is true or false, not "yes"', speaker_refused('srv6' => 'yes'))
    assert_equal('neighbor fc00:12::2: srv6: true needs an srv6: block', speaker_refused('srv6' => true))
    assert_match(/srv6 with VPN-IPv4 needs \{extended_nexthop: \[1, 128, 2\]\} \(RFC 9252 section 5.1, RFC 8950\)/,
                 speaker_refused({ 'srv6' => true, 'capabilities' => VPN4 }, 'srv6' => { 'locator' => STATIC }))
    assert_nil(speaker_refused({ 'srv6' => true, 'capabilities' => VPN4 + [ENH] }, 'srv6' => { 'locator' => STATIC }))
    assert_nil(speaker_refused({ 'srv6' => true, 'capabilities' => ['mbgp_ipv6_mpls_vpn_unicast'] },
                               'srv6' => { 'locator' => STATIC }), 'VPN-IPv6 has an IPv6 next hop of its own')
    assert_nil(speaker_refused('srv6' => false))
  end

  def test_the_block_is_checked_at_start
    assert_match(/\Asrv6: encap is encap or encap.red/, speaker_refused({}, 'srv6' => { 'locator' => STATIC, 'encap' => 'x' }))
  end

  # The VRFs' SIDs and the exports that carry them: one block, one PE.
  def test_a_pe_gives_its_exporting_vrfs_a_sid
    s = speaker({}, 'srv6' => { 'locator' => STATIC }, 'l3vpn' => { 'labels' => { 'start' => 24_000, 'size' => 10 } },
                'vrfs' => [{ 'name' => 'A', 'table' => 100, 'rd' => '65000:1', 'export' => ['65000:100'] }])
    assert_equal(['fc00:0:1:e000::'], s.srv6.rows.collect { |r| r['sid'] })
    assert_same(s.srv6, s.l3vpn.instance_variable_get(:@srv6))
    assert_equal('encap', s.l3vpn.instance_variable_get(:@srv6_mode))
    red = speaker({}, 'srv6' => { 'locator' => STATIC, 'encap' => 'encap.red' },
                  'vrfs' => [{ 'name' => 'A', 'table' => 100, 'import' => ['65000:100'] }])
    assert_equal('encap.red', red.l3vpn.instance_variable_get(:@srv6_mode), 'H.Encaps.Red for what is received')
  end

  # --- The global table, pull request 5 ------------------------------

  # An Fib::IpRoute stand-in: whether each SID resolves, which a test
  # changes.
  class Resolver
    attr_accessor :reachable
    def initialize ; @reachable = {} ; end
    def resolve_sid(sid) ; @reachable[sid] ? %w[fc00:12::2 p1p2] : "no route to SID #{sid}" ; end
  end

  class Revalidating
    attr_reader :asked
    def revalidate(prefixes) ; (@asked ||= []) << prefixes ; [] ; end
  end

  # Section 5: a SID that does not resolve sets its routes aside, and one
  # that comes to resolve has their prefixes decided again.
  def test_reach_asks_once_and_redecides_on_a_change
    ip = Resolver.new
    reach = BGP::Daemon::Srv6::Reach.new(ip)
    table = Revalidating.new
    reach.instance_variable_set(:@table, table)
    assert_equal('no route to SID fc00:0:2:e003::', reach.why_not('fc00:0:2:e003::', '10.255.0.2/32'))
    reach.why_not('fc00:0:2:e003::', '10.255.0.3/32')
    assert_equal([], reach.poll, 'nothing changed')
    ip.reachable['fc00:0:2:e003::'] = true
    assert_equal(['10.255.0.2/32', '10.255.0.3/32'], reach.poll)
    assert_equal([['10.255.0.2/32', '10.255.0.3/32']], table.asked)
    assert_nil(reach.why_not('fc00:0:2:e003::', '10.255.0.2/32'))
  end

  GLOBAL = { 'locator' => STATIC, 'global' => { 'ipv4' => true, 'ipv6' => true }, 'main_vrf' => 'gmain',
             'next_hop' => 'fc00:12::1' }.freeze
  ENH4 = { 'extended_nexthop' => [1, 1, 2] }.freeze

  def test_global_ipv4_needs_the_extended_next_hop_for_ipv4_unicast
    assert_match(/srv6 with global ipv4 needs \{extended_nexthop: \[1, 1, 2\]\} \(RFC 9252 section 5.3, RFC 8950\)/,
                 speaker_refused({ 'srv6' => true }, 'srv6' => GLOBAL))
    assert_nil(speaker_refused({ 'srv6' => true, 'capabilities' => [ENH4] }, 'srv6' => GLOBAL))
  end

  def global_route(prefix, peer: nil, structure: [32, 16, 16, 0, 0, 0])
    psid = BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l3_service.new(
      BGP::Prefix_sid::Srv6_sid_information.new('fc00:0:2:e003::', 'End.DT4', BGP::Prefix_sid::Srv6_sid_structure.new(*structure))))
    peer ||= BGP::Rib::Peer.new(:address => 'fc00:12::2', :remote_as => 65000, :router_id => '10.255.0.2', :local_as => 65000)
    BGP::Rib::Route.new(prefix, BGP::Path_attribute.new(BGP::Origin.new(0), BGP::As_path.new, psid), peer)
  end

  # The unicast decision's hook: section 7's checks, then section 5's,
  # this one through the FIB's own `ip` when there is a FIB.
  def test_the_decision_sets_a_global_route_aside
    s = speaker({ 'srv6' => true, 'capabilities' => [ENH4] }, 'srv6' => GLOBAL, 'rib' => true)
    plain = global_route('10.9.0.0/16')
    plain.path_attribute.delete(BGP::Prefix_sid)
    assert_nil(s.send(:srv6_ineligible, plain), 'no SRv6 L3 Service TLV, nothing to say')
    assert_equal(:srv6_sid_invalid, s.send(:srv6_ineligible, global_route('10.255.0.2/32', structure: [32, 16, 16, 0, 16, 48])),
                 'no label field, so nothing may be transposed (section 7)')
    assert_nil(s.send(:srv6_ineligible, global_route('10.255.0.2/32')), 'no FIB: resolvability is the FIB\'s')
    @kernel.instance_variable_set(:@fibmatch, nil)
    f = speaker({ 'srv6' => true, 'capabilities' => [ENH4] }, 'srv6' => GLOBAL, 'fib' => { 'table' => 254 })
    assert_equal(:srv6_sid_unreachable, f.send(:srv6_ineligible, global_route('10.255.0.2/32')))
  end

  # A route we originate goes to an srv6 neighbor with the global SID,
  # whole, and the IPv6 next hop; to any other neighbor as before.
  def test_an_originated_route_is_decorated_for_an_srv6_neighbor
    s = speaker({ 'srv6' => true, 'capabilities' => [ENH4] }, 'srv6' => GLOBAL, 'rib' => true)
    s.srv6.sync!
    local = BGP::Rib::Route.new('10.255.0.1/32', BGP::Path_attribute.new(BGP::Origin.new(0), BGP::As_path.new,
                                                                          BGP::Next_hop.new('10.0.0.1')), BGP::Rib::LocalPeer.new(:local_as => 65_000, :router_id => '10.0.0.1'))
    plain = BGP::Rib::Export::Result.new(local.path_attribute, '10.0.0.1', nil)
    rib_peer = BGP::Rib::Peer.new(:address => 'fc00:12::2', :remote_as => 65000, :router_id => '10.255.0.2', :local_as => 65000)
    r = s.send(:srv6_decorate, local, rib_peer, plain)
    info = r.path_attribute[BGP::Prefix_sid].srv6_l3_service.sid_information
    assert_equal(['fc00:12::1', 'fc00:0:1:e000::', 19, [32, 16, 16, 0, 0, 0]],
                 [r.next_hop, info.sid, info.behavior, info.structure.to_hash[:structure].values])
    other = BGP::Rib::Peer.new(:address => '10.9.9.9', :remote_as => 65000, :router_id => '9.9.9.9', :local_as => 65000)
    assert_same(plain, s.send(:srv6_decorate, local, other, plain), 'not an srv6 neighbor')
    learned = global_route('10.255.0.2/32')
    assert_same(plain, s.send(:srv6_decorate, learned, rib_peer, plain), 'only a route we originate')
    @kernel.sids.clear
    @kernel.refuse = 'gmain'
    s.srv6.sync!
    assert_equal(:srv6_sid_not_installed, s.send(:srv6_decorate, local, rib_peer, plain).reason)
  end

  # show.routes's srv6 for a route we originate: the global SID it is
  # sent with, whole, while an srv6 neighbor is configured and the SID
  # installed; nothing for a family with no global SID.
  def test_an_originated_routes_row_carries_the_sid_it_is_sent_with
    s = speaker({ 'srv6' => true, 'capabilities' => [ENH4] }, 'srv6' => GLOBAL.merge('global' => { 'ipv4' => true }), 'rib' => true)
    s.srv6.sync!
    assert_equal({ 'sid' => 'fc00:0:1:e000::', 'behavior' => 'End.DT4', 'transposed' => false,
                   'structure' => { 'block' => 32, 'node' => 16, 'function' => 16, 'argument' => 0,
                                    'transposition_length' => 0, 'transposition_offset' => 0 } },
                 s.originated_srv6('10.255.0.1/32'))
    assert_nil(s.originated_srv6('2001:db8::1/128'), 'no global IPv6 SID')
    @kernel.sids.clear
    @kernel.refuse = 'gmain'
    s.srv6.sync!
    assert_nil(s.originated_srv6('10.255.0.1/32'), 'a SID not installed is not sent')
    plain = speaker({ 'capabilities' => [ENH4] }, 'srv6' => GLOBAL.merge('global' => { 'ipv4' => true }), 'rib' => true)
    plain.srv6.sync!
    assert_nil(plain.originated_srv6('10.255.0.1/32'), 'no srv6 neighbor')
  end

  # Section 5.4: an IPv6 route needs an IPv6 next hop of ours, and
  # srv6: next_hop is one, unless export: next_hops names another.
  def test_srv6s_next_hop_is_the_exports_ipv6_next_hop
    s = speaker({}, 'srv6' => GLOBAL, 'export' => {})
    assert_equal({ 2 => 'fc00:12::1' }, s.send(:export_options)[:next_hops])
    s = speaker({}, 'srv6' => GLOBAL, 'export' => { 'next_hops' => { 2 => '2001:db8::9' } })
    assert_equal({ 2 => '2001:db8::9' }, s.send(:export_options)[:next_hops])
    assert_nil(speaker({}, 'export' => {}).send(:export_options)[:next_hops])
  end
end
