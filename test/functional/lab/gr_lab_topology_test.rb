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
require 'yaml'
require 'stringio'
require 'bgp4r'
require 'bgp/daemon'
require 'bgp/sim/injector'
require 'bgp/fault'

# routescope/labs/gr-lab read out of its own files, with no Docker, no
# router and no socket, so it runs anywhere and in the `local` group.
# CI deploys the lab and runs its gate.sh (.github/workflows/capture.yml);
# this is the cover its files have on every pull request.
class LabGrLabTopologyTest < Test::Unit::TestCase

  ROOT = File.expand_path('../../..', __dir__)
  DIR = File.join(ROOT, 'routescope/labs/gr-lab')

  def read(rel, dir = DIR) ; File.read(File.join(dir, rel), :encoding => 'UTF-8') ; end
  def clab ; @clab ||= YAML.safe_load(read('gr-lab.clab.yml')) ; end
  def nodes ; clab['topology']['nodes'] ; end

  def node_file(name)
    err = StringIO.new
    c = BGP::Daemon::Server.new(StringIO.new, err).load_config(:config => File.join(DIR, name, 'bgp4rd.yml'))
    assert_not_nil(c, err.string)
    BGP::Daemon::Server.with_defaults(c)
  end

  def neighbor(name, address) ; node_file(name)['neighbors'].find { |n| n['address'] == address } ; end
  def sim ; YAML.safe_load(read('s1/sim.yml')) ; end

  def test_four_nodes_three_links
    assert_equal(%w[r1 r2 r3 s1], nodes.keys.sort)
    assert_equal([%w[r1:eth1 r2:eth1], %w[r1:eth2 r3:eth1], %w[r1:eth3 s1:eth1]],
                 clab['topology']['links'].map { |l| l['endpoints'] })
    %w[r1 r3 s1].each { |n| assert_equal('bgp4r-lab:latest', nodes[n]['image'], n) }
    assert_equal('quay.io/frrouting/frr:10.7.1', nodes['r2']['image'])
    assert_equal(%w[bgp4r frr bgp4r bgp4r-sim], %w[r1 r2 r3 s1].map { |n| nodes[n]['labels']['routescope.kind'] })
  end

  # r1 dials r2 and r3 at once, so it starts once its last address is
  # there; with-bfdd4r is repeated because its cmd is a shell.
  def test_r1_starts_once_eth3_has_its_address
    r1 = nodes['r1']
    assert_equal('with-bfdd4r', r1['entrypoint'])
    assert_equal('ip addr add 10.0.14.1/30 dev eth3', r1['exec'].last)
    assert_match(%r{until ip -4 -o addr show dev eth3 2>/dev/null \| grep -q 10\.0\.14\.1/30}, r1['cmd'])
    assert_match(%r{exec ruby -I/app /app/exe/bgp4rd -f /etc/bgp4r/bgp4rd.yml}, r1['cmd'])
  end

  # Both node files build a Speaker, and r1 helps every peer.
  def test_r1_helps_every_peer_and_passes_routes_on
    s = BGP::Daemon::Speaker.new(node_file('r1'))
    %w[10.0.12.2 10.0.13.2 10.0.14.2].each do |a|
      n = neighbor('r1', a)
      assert_equal([true, {}], n.values_at('graceful_restart', 'long_lived_graceful_restart'), a)
      assert_not_nil(s.peer(a), a)
    end
    assert_equal({}, node_file('r1')['export'])
    assert_nothing_raised { BGP::Daemon::Speaker.new(node_file('r3')) }
  end

  # Each session carries one protection, and both ends agree on it.
  def test_each_session_carries_its_protection_and_both_ends_agree
    r2 = neighbor('r1', '10.0.12.2')
    conf = read('r2/frr.conf')
    assert_match(/^ neighbor 10\.0\.12\.1 password #{Regexp.escape(r2['password'])}$/, conf)
    assert_equal(1, r2['ttl_security'])
    assert_match(/^ neighbor 10\.0\.12\.1 ttl-security hops 1$/, conf)
    ours, theirs = neighbor('r1', '10.0.13.2')['tcp_ao'], neighbor('r3', '10.0.13.1')['tcp_ao']
    assert_equal(ours, theirs, 'one key, the same IDs: each is its own SendID and RecvID')
    k = ours['keys'].first
    assert_equal(k['send_id'], k['recv_id'])
    assert_equal([true, {}], neighbor('r3', '10.0.13.1').values_at('graceful_restart', 'long_lived_graceful_restart'),
                 'r3 lists LLGR, so r1 sends it LLGR_STALE routes (RFC 9494 section 4.3)')
  end

  # FRR restarts as a GR speaker that kept its forwarding, and watchfrr
  # brings bgpd back within seconds, every time.
  def test_r2_restarts_with_gr_and_watchfrr_comes_back_quickly
    conf = read('r2/frr.conf')
    ['bgp graceful-restart', 'bgp graceful-restart preserve-fw-state',
     'bgp long-lived-graceful-restart stale-time 60'].each { |l| assert_match(/^ #{l}$/, conf) }
    assert_match(/--min-restart-interval 1 --max-restart-interval 5 \$\(daemon_list\)/, nodes['r2']['cmd'])
    assert_match(/^bgpd=yes$/, read('r2/daemons'))
  end

  # s1 restarts past its Restart Time and back before its LLST.
  def test_s1_is_away_past_its_restart_time_and_back_before_its_llst
    caps = sim['neighbors'].first['capabilities']
    gr = caps.find { |c| c.is_a?(Hash) && c.key?('graceful_restart') }['graceful_restart']
    llgr = caps.find { |c| c.is_a?(Hash) && c.key?('llgr') }['llgr']
    away = read('gate.sh')[/"name":"llgr_long_restart","away":(\d+)/, 1].to_i
    assert_operator(gr[1], :<, away)
    assert_operator(away, :<, llgr[3])
    assert_include(BGP::Fault::BEHAVIOURS.map(&:first), :llgr_long_restart)
    assert_nothing_raised { BGP::Sim::Injector.new(sim) }
  end

  def test_the_gate_checks_each_restart_and_exits_on_a_failure
    gate = read('gate.sh')
    assert_match(/docker exec "\$R2" pkill -9 bgpd/, gate)
    assert_match(/check "r3: no update from r1 through FRR's restart" test "\$before" = "\$after"/, gate)
    assert_match(/'p\["stale"\] == "restart"'/, gate)
    assert_match(/'p\["stale"\] == "long_lived" && p\["llgr_stale"\]'/, gate)
    assert_match(/include\?\("65535:6"\)/, gate)
    assert_match(/clear bgp 10\.0\.12\.1 soft in/, gate)
    assert_match(/peer\.refresh peer=10\.0\.12\.2/, gate)
    assert_match(/^exit "\$FAILED"$/, gate)
    # The marks it reads are the ones bgp4rd writes.
    assert_equal('long_lived', BGP::Rib::Llgr::MARK)
  end

  def test_ci_deploys_it_and_runs_its_gate
    job = read('.github/workflows/capture.yml', ROOT)[/^  gr-lab:$.*\z/m]
    assert_not_nil(job, 'capture.yml has a gr-lab job')
    assert_match(%r{docker pull -q quay\.io/frrouting/frr:10\.7\.1}, job)
    assert_match(%r{bash routescope/labs/gr-lab/gate\.sh}, job)
  end

  def test_about_names_the_lab_its_role_and_each_scenario
    about = read('ABOUT.md')
    front = YAML.safe_load(about[/\A---\n(.*?)\n---\n/m, 1])
    assert_equal('main', front['role'])
    %w[r1 r2 r3 s1].each { |n| assert_match(/`#{n}`/, about) }
    Dir[File.join(DIR, 'scenarios', '*.yml')].each do |f|
      assert_match(/`#{File.basename(f, '.yml')}`/, about, f)
      assert_kind_of(Array, YAML.safe_load(File.read(f))['steps'], f)
    end
  end
end
