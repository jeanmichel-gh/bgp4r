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

# routescope/labs/rpki-lab read out of its own files, with no Docker, no
# router and no socket, so it runs anywhere and in the `local` group.
# CI deploys the lab and runs its gate.sh (.github/workflows/capture.yml);
# this is the cover its files have on every pull request.
class LabRpkiLabTopologyTest < Test::Unit::TestCase

  ROOT = File.expand_path('../../..', __dir__)
  DIR = File.join(ROOT, 'routescope/labs/rpki-lab')
  PREFIXES = %w[10.1.0.0/24 10.2.0.0/24 10.3.0.0/24].freeze
  WORDS = { :valid => 'valid', :invalid => 'invalid', :not_found => 'notfound' }.freeze

  def read(rel, dir = DIR) ; File.read(File.join(dir, rel), :encoding => 'UTF-8') ; end
  def clab ; @clab ||= YAML.safe_load(read('rpki-lab.clab.yml')) ; end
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

  def test_four_nodes_four_links
    assert_equal(%w[c1 r1 r2 s1], nodes.keys.sort)
    assert_equal([%w[r1:eth1 s1:eth1], %w[r1:eth2 c1:eth1], %w[r2:eth1 s1:eth2], %w[r2:eth2 c1:eth2]],
                 clab['topology']['links'].map { |l| l['endpoints'] })
    %w[r1 s1 c1].each { |n| assert_equal('bgp4r-lab:latest', nodes[n]['image'], n) }
    assert_equal('quay.io/frrouting/frr:10.7.1', nodes['r2']['image'])
    assert_equal(%w[bgp4r frr bgp4r-sim linux], %w[r1 r2 s1 c1].map { |n| nodes[n]['labels']['routescope.kind'] })
    assert_match(%r{^exe/bgp4r-rtr /lab/rtr\.yml}, nodes['c1']['cmd'])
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
    assert_match(/^bgpd_options=".* -M rpki"$/, read('r2/daemons'))
    assert_match(/^bgpd=yes$/, read('r2/daemons'))
  end

  # Neither router drops an Invalid route, so both hold all three.
  def test_neither_router_rejects_an_invalid_route
    assert_equal('accept', node_file['rpki']['invalid'])
    assert_nothing_raised { BGP::Daemon::Speaker.new(node_file) }
    assert_no_match(/^ *(route-map|match rpki|neighbor .* route-map)/, read('r2/frr.conf'))
  end

  # s1 has a session to each router, and each router to s1.
  def test_s1_dials_both_routers
    assert_equal([%w[10.0.14.1 65001], %w[10.0.24.1 65002]], sim['neighbors'].map { |n| [n['address'], n['as'].to_s] })
    assert(sim['neighbors'].all? { |n| n['connect'] })
    assert_nil(sim['local_address'], 'two links: each session leaves from its own')
    assert_equal([['10.0.14.2', 65_004]], node_file['neighbors'].map { |n| n.values_at('address', 'as') })
    assert_match(/^ neighbor 10\.0\.24\.2 remote-as 65004$/, read('r2/frr.conf'))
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

  def test_ci_deploys_it_and_runs_its_gate
    job = read('.github/workflows/capture.yml', ROOT)[/^  rpki-lab:$.*?(?=^  [a-z-]+:$|\z)/m]
    assert_not_nil(job, 'capture.yml has an rpki-lab job')
    assert_match(%r{docker pull -q quay\.io/frrouting/frr:10\.7\.1}, job)
    assert_match(%r{sudo containerlab deploy -t routescope/labs/rpki-lab/rpki-lab\.clab\.yml}, job)
    assert_match(%r{bash routescope/labs/rpki-lab/gate\.sh}, job)
  end

  def test_about_names_the_lab_its_role_and_each_scenario
    about = read('ABOUT.md')
    front = YAML.safe_load(about[/\A---\n(.*?)\n---\n/m, 1])
    assert_equal('main', front['role'])
    %w[r1 r2 s1 c1].each { |n| assert_match(/`#{n}`/, about) }
    Dir[File.join(DIR, 'scenarios', '*.yml')].each do |f|
      assert_match(/`#{File.basename(f, '.yml')}`/, about, f)
      assert_kind_of(Array, YAML.safe_load(File.read(f))['steps'], f)
    end
  end
end
