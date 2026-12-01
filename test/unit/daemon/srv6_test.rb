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
  # answers them, and strict mode.
  class Kernel
    attr_reader :sent, :sids
    attr_accessor :strict, :refuse

    def initialize
      @sent = []
      @sids = {}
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
          { 'dst' => sid, 'encap' => { 'encap_type' => 'seg6local', 'action' => action, 'vrftable' => table }, 'dev' => dev }
        end))
      in ['ip', '-6', 'route', 'replace', sid, 'encap', 'seg6local', 'action', action, 'vrftable', table, 'dev', dev, 'proto', 'bgp']
        return result(argv, 2, "Error: Table has no associated VRF device.\n") if @refuse == dev
        @sids[sid] = [action, table, dev]
        result(argv, 0, '')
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
    assert_equal('srv6: unknown key(s) locatr: use one of locator, isisd, functions, encap, transposition, next_hop',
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
end
