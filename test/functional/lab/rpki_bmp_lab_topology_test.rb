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
require 'json'
require 'stringio'
require 'bgp4r'
require 'bgp/daemon'
require 'bgp/sim/injector'
require 'bgp/rtr/cache'
require 'bgp/rtr/vrps'

# routescope/labs/rpki-bmp-lab read out of its own files, with no Docker, no
# router and no socket, so it runs anywhere and in the `local` group.
# CI deploys the lab and runs its gate.sh (.github/workflows/capture.yml);
# this is the cover its files have on every pull request.
class LabRpkiBmpLabTopologyTest < Test::Unit::TestCase

  ROOT = File.expand_path('../../..', __dir__)
  DIR = File.join(ROOT, 'routescope/labs/rpki-bmp-lab')
  PREFIXES = %w[10.1.0.0/24 10.2.0.0/24 10.3.0.0/24].freeze
  WORDS = { :valid => 'valid', :invalid => 'invalid', :not_found => 'notfound' }.freeze

  def read(rel, dir = DIR) ; File.read(File.join(dir, rel), :encoding => 'UTF-8') ; end
  def clab ; @clab ||= YAML.safe_load(read('rpki-bmp-lab.clab.yml')) ; end
  def nodes ; clab['topology']['nodes'] ; end
  def gate ; @gate ||= read('gate.sh') ; end
  def rtr ; YAML.safe_load(read('c1/rtr.yml')) ; end
  def sim ; YAML.safe_load(read('s1/sim.yml')) ; end

  def node_file
    err = StringIO.new
    c = BGP::Daemon::Server.new(StringIO.new, err).load_config(:config => File.join(DIR, 'r1', 'bgp4rd.yml'))
    assert_not_nil(c, err.string)
    BGP::Daemon::Server.with_defaults(c)
  end

  # The states RFC 6811 section 2 gives s1's three prefixes, from AS
  # 65004, with these VRPs, in the gate's words and order.
  def states(vrps)
    set = BGP::Rtr::Vrps.new(vrps.collect { |v|
      a, l = v['prefix'].split('/')
      [a, l.to_i, v.fetch('max_length', l.to_i), v['asn']]
    })
    PREFIXES.collect { |p| WORDS.fetch(set.state(p, sim['as'])) }.join(' ')
  end

  # The JSON the gate posts to c1 at step 3.
  def change ; JSON.parse(gate[/api "\$C1" vrps '(\{"announce".*?\})'/m, 1]) ; end

  def test_five_nodes_six_links
    assert_equal(%w[c1 m1 r1 r2 s1], nodes.keys.sort)
    assert_equal([%w[r1:eth1 s1:eth1], %w[r1:eth2 c1:eth1], %w[r2:eth1 s1:eth2], %w[r2:eth2 c1:eth2],
                  %w[r1:eth3 m1:eth1], %w[r2:eth3 m1:eth2]],
                 clab['topology']['links'].map { |l| l['endpoints'] })
    %w[r1 s1 c1 m1].each { |n| assert_equal('bgp4r-lab:latest', nodes[n]['image'], n) }
    assert_equal('quay.io/frrouting/frr:10.7.1', nodes['r2']['image'])
    assert_equal(%w[bgp4r frr bgp4r-sim linux linux], %w[r1 r2 s1 c1 m1].map { |n| nodes[n]['labels']['routescope.kind'] })
    assert_match(%r{^exe/bgp4r-rtr /lab/rtr\.yml}, nodes['c1']['cmd'])
    assert_equal('exe/bgp4r-bmp', nodes['m1']['cmd'])
  end

  # Each end of r1's and r2's links, on the interface the links name.
  def test_r1_and_r2_have_an_address_on_each_link
    assert_equal(['ip addr add 10.0.14.1/30 dev eth1', 'ip addr add 10.0.15.1/30 dev eth2', 'ip addr add 10.0.16.1/30 dev eth3'],
                 nodes['r1']['exec'])
    assert_equal([%w[eth1 10.0.24.1/30], %w[eth2 10.0.25.1/30], %w[eth3 10.0.26.1/30]],
                 read('r2/frr.conf').scan(/^interface (\S+)\n description .*\n ip address (\S+)$/))
  end

  # c1's file is one bgp4r-rtr takes, and both routers reach it where
  # it listens.
  def test_both_routers_take_c1_as_their_cache
    assert_nothing_raised { BGP::Rtr::Cache.new(rtr) }
    assert_equal('0.0.0.0:323', rtr['listen'])
    assert_equal([{ 'address' => '10.0.15.2', 'port' => 323, 'preference' => 1, 'retry' => 2 }],
                 node_file['rpki']['caches'])
    assert_include(nodes['c1']['exec'], 'ip addr add 10.0.15.2/30 dev eth1')
    conf = read('r2/frr.conf')
    assert_match(/^ rpki cache tcp 10\.0\.25\.2 323 preference 1$/, conf)
    assert_include(nodes['c1']['exec'], 'ip addr add 10.0.25.2/30 dev eth2')
    assert_match(/^bgpd_options=".* -M rpki -M bmp"$/, read('r2/daemons'))
    assert_match(/^bgpd=yes$/, read('r2/daemons'))
  end

  # Neither router drops an Invalid route, so both hold all three.
  def test_neither_router_rejects_an_invalid_route
    assert_equal('accept', node_file['rpki']['invalid'])
    assert_nothing_raised { BGP::Daemon::Speaker.new(node_file) }
    assert_no_match(/^ *match rpki/, read('r2/frr.conf'))
  end

  # s1 has a session to each router, and each router to s1.
  def test_s1_dials_both_routers
    assert_equal([%w[10.0.14.1 65001], %w[10.0.24.1 65002]], sim['neighbors'].map { |n| [n['address'], n['as'].to_s] })
    assert(sim['neighbors'].all? { |n| n['connect'] })
    assert_nil(sim['local_address'], 'two links: each session leaves from its own')
    assert_equal([['10.0.14.2', 65_004]], node_file['neighbors'].map { |n| n.values_at('address', 'as') })
    assert_match(/^ neighbor 10\.0\.24\.2 remote-as 65004$/, read('r2/frr.conf'))
    assert_equal(%w[10.0.14.2 10.0.24.2], [gate[/^PEER_R1=(\S+)$/, 1], gate[/^PEER_R2=(\S+)$/, 1]])
    %w[10.0.14.1 10.0.24.1].each { |a| assert_match(/session\/(stop|start) "\{\\"peer\\":\\"#{Regexp.escape(a)}\\"\}"/, gate) }
    assert_nothing_raised { BGP::Sim::Injector.new(sim) }
  end

  # The states the gate expects are the ones c1's VRPs give, before the
  # change, after it, and with the file's table again.
  def test_the_gate_expects_what_the_vrps_give
    assert_equal('valid invalid notfound', states(rtr['vrps']))
    assert_match(/states_are "valid invalid notfound"/, gate)
    after = rtr['vrps'].reject { |v| change['withdraw'].include?(v) } + change['announce']
    assert_equal('notfound valid invalid', states(after))
    assert_match(/states_are "notfound valid invalid"/, gate)
    assert_match(/r1_vrps 4$/, gate)
    assert_equal(4, after.size)
    file_vrps = JSON.parse(gate[/^FILE_VRPS='(.*?)'$/m, 1])['vrps']
    assert_equal(rtr['vrps'], file_vrps, "the gate puts back c1's file")
    assert_equal(PREFIXES.join(' '), gate[/^PREFIXES="(.*)"$/, 1])
  end

  def test_the_gate_reads_both_routers_and_exits_on_a_failure
    assert_match(/bgp4r-cli show\.routes/, gate)
    assert_match(/\["validation"\]/, gate)
    assert_match(/\["rpkiValidationState"\]/, gate)
    assert_match(/"not found" => "notfound"/, gate)
    assert_match(/^exit "\$FAILED"$/, gate)
  end

  # Both routers dial m1 where it listens, 5000, the station's default.
  def test_both_routers_dial_m1
    bmp = node_file['bmp']
    assert_equal([{ 'address' => '10.0.16.2', 'port' => 5000, 'retry' => 2 }], bmp['stations'])
    assert_equal(%w[pre_policy post_policy loc_rib], bmp['monitor'])
    assert_equal('r1', bmp['sys_name'], "the name gate.sh asks m1's API for")
    assert_include(nodes['m1']['exec'], 'ip addr add 10.0.16.2/30 dev eth1')
    conf = read('r2/frr.conf')
    assert_match(/^ bmp targets m1$/, conf)
    assert_match(/^  bmp connect 10\.0\.26\.2 port 5000 /, conf)
    %w[pre-policy post-policy loc-rib].each { |v| assert_match(/^  bmp monitor ipv4 unicast #{v}$/, conf) }
    assert_match(/^hostname r2$/, conf, "FRR's sysName, which gate.sh asks m1's API for")
    assert_include(nodes['m1']['exec'], 'ip addr add 10.0.26.2/30 dev eth2')
    assert_match(/^bgpd_options=".* -M rpki -M bmp"$/, read('r2/daemons'))
    assert_match(/^  neighbor 10\.0\.24\.2 soft-reconfiguration inbound$/, conf)
    assert_nothing_raised { BGP::Daemon::Speaker.new(node_file) }
  end

  # Neither router's own route has a VRP that covers it, so c1's changes
  # leave both alone.
  def test_the_own_routes_are_apart_from_the_validated_ones
    set = BGP::Rtr::Vrps.new(rtr['vrps'].collect { |v|
      a, l = v['prefix'].split('/')
      [a, l.to_i, v.fetch('max_length', l.to_i), v['asn']]
    })
    %w[10.5.1.0/24 10.5.2.0/24].each { |p| assert_equal(:not_found, set.state(p, 65_001), p) }
  end

  # Each router has a route of its own, in its Loc-RIB only. r1's
  # originate: builds the table that post_policy and loc_rib need, and
  # r2's route-map makes its post-policy view differ from pre-policy.
  def test_own_routes_and_r2s_policy
    c = node_file
    assert_equal([{ 'prefixes' => ['10.5.1.0/24'] }], c['originate'])
    assert_equal({ 1 => '10.0.14.1' }, c['export']['next_hops'], "r1's address toward s1")
    conf = read('r2/frr.conf')
    assert_match(/^  network 10\.5\.2\.0\/24$/, conf)
    assert_match(/^ no bgp network import-check$/, conf)
    assert_match(/^  neighbor 10\.0\.24\.2 route-map FROM-S1 in$/, conf)
    assert_match(/^ip prefix-list DENIED seq 5 permit 10\.4\.3\.0\/24$/, conf)
    assert_match(/^route-map FROM-S1 deny 10\n match ip address prefix-list DENIED$/, conf)
    assert_match(/^ set metric 77\n set community 65002:7 additive$/, conf)
  end

  def test_the_gate_checks_the_post_policy_views_and_the_loc_ribs
    %w[post_policy loc_rib].each { |v| assert_match(/holds r1 #{v} /, gate) }
    assert_match(/loc_peer r1 65001 10\.255\.0\.1/, gate)
    assert_match(/loc_peer r2 65002 10\.255\.0\.2/, gate)
    assert_match(/loc_is_table r1/, gate)
    assert_match(/loc_is_table r2/, gate)
    assert_match(/holds r1 loc_rib "10\.5\.1\.0\/24"$/, gate)
    assert_match(/holds r2 post_policy "10\.4\.1\.0\/24 10\.4\.2\.0\/24"$/, gate)
  end

  def test_the_gate_compares_both_views
    assert_match(/view=pre_policy/, gate)
    assert_match(/reject \{ \|k, _\| k == 'next_hop' \}/, gate)
    assert_match(/routers_are "r1 r2"/, gate)
    assert_match(/"sequence"\] == \[65004, 65010\]'$/, gate)
    assert_match(/"as_path":\[65010\]/, gate)
    assert_match(/p\["end_of_rib"\] == \[\{ "afi" => 1, "safi" => 1 \}\]/, gate)
  end

  def test_ci_deploys_it_and_runs_its_gate
    job = read('.github/workflows/capture.yml', ROOT)[/^  rpki-bmp-lab:$.*?(?=^  [a-z-]+:$|\z)/m]
    assert_not_nil(job, 'capture.yml has an rpki-bmp-lab job')
    assert_match(%r{docker pull -q quay\.io/frrouting/frr:10\.7\.1}, job)
    assert_match(%r{sudo containerlab deploy -t routescope/labs/rpki-bmp-lab/rpki-bmp-lab\.clab\.yml}, job)
    assert_match(%r{bash routescope/labs/rpki-bmp-lab/gate\.sh}, job)
  end

  def test_about_names_the_lab_its_role_and_each_scenario
    about = read('ABOUT.md')
    front = YAML.safe_load(about[/\A---\n(.*?)\n---\n/m, 1])
    assert_equal('main', front['role'])
    %w[r1 r2 s1 c1 m1].each { |n| assert_match(/`#{n}`/, about) }
    Dir[File.join(DIR, 'scenarios', '*.yml')].each do |f|
      assert_match(/`#{File.basename(f, '.yml')}`/, about, f)
      assert_kind_of(Array, YAML.safe_load(File.read(f))['steps'], f)
    end
  end
end
