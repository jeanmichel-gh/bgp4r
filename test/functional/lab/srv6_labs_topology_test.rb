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

# routescope/labs/srv6-l3vpn-ruby and srv6-l3vpn-frr, the labs of
# docs/design/srv6-services.md, read out of their own files: no Docker,
# no router and no socket, so it runs anywhere and in the `local` group.
# CI deploys both and runs their gate.sh (.github/workflows/capture.yml);
# this is the cover their files have on every pull request.
#
# The SIDs each gate expects are worked out here from the node files,
# isisd's locator and bgp4rd's functions, so a renumbered locator or a
# VRF added fails here and not in a deploy.
class LabSrv6LabsTopologyTest < Test::Unit::TestCase

  ROOT = File.expand_path('../../..', __dir__)
  RUBY = File.join(ROOT, 'routescope/labs/srv6-l3vpn-ruby')
  FRR = File.join(ROOT, 'routescope/labs/srv6-l3vpn-frr')

  def read(dir, rel) ; File.read(File.join(dir, rel), :encoding => 'UTF-8') ; end
  def clab(dir) ; YAML.safe_load(read(dir, "#{File.basename(dir)}.clab.yml")) ; end
  def nodes(dir) ; clab(dir)['topology']['nodes'] ; end

  # A node file as bgp4rd reads it, defaults filled in.
  def bgp4rd(dir, node)
    err = StringIO.new
    c = BGP::Daemon::Server.new(StringIO.new, err).load_config(:config => File.join(dir, node, 'bgp4rd.yml'))
    assert_not_nil(c, err.string)
    BGP::Daemon::Server.with_defaults(c)
  end

  # The Speaker it builds, with no kernel: every `ip` answers an empty
  # success.
  def speaker(dir, node)
    BGP::Daemon::Speaker.new(bgp4rd(dir, node), :ip_runner => ->(a) { BGP::Rib::Fib::IpRoute::Result.new(a, 0, '[]') })
  end

  # The SIDs of a PE: isisd's locator `main` and bgp4rd's functions, as
  # [behaviour, VRF, SID].
  def sids(dir, pe)
    isis = YAML.safe_load(read(dir, "#{pe}/isisd.yml"))
    loc = isis['srv6']['locators'].find { |l| l['name'] == 'main' }
    s = speaker(dir, "#{pe}-bgp").srv6
    s.instance_variable_get(:@lock).synchronize do
      s.send(:set_locator, { 'prefix' => loc['prefix'], 'structure' => loc['structure'] }, 'isisd')
    end
    s.rows.collect { |r| r.values_at('behavior', 'vrf', 'sid') }
  end

  def gate(dir) ; read(dir, 'gate.sh') ; end

  # ---- srv6-l3vpn-ruby ------------------------------------------------

  def test_the_ruby_lab_has_its_nodes_and_links
    n = nodes(RUBY)
    assert_equal(%w[ce1a ce1b ce2a ce2b inj p pe1 pe1-bgp pe2 pe2-bgp], n.keys.sort)
    %w[pe1 p pe2 ce1a ce1b ce2a ce2b].each { |k| assert_equal('isis4r:latest', n[k]['image'], k) }
    %w[pe1-bgp pe2-bgp inj].each { |k| assert_equal('bgp4r-lab:latest', n[k]['image'], k) }
    assert_equal('container:pe1', n['pe1-bgp']['network-mode'])
    assert_equal('container:pe2', n['pe2-bgp']['network-mode'])
    assert_equal(%w[bgp4r bgp4r bgp4r-sim], %w[pe1-bgp pe2-bgp inj].collect { |k| n[k]['labels']['routescope.kind'] })
    # isisd's socket, shared by a PE's two containers.
    %w[pe1 pe2].each do |pe|
      assert_include(n[pe]['binds'], "#{pe}-run:/run/isis4r")
      assert_include(n["#{pe}-bgp"]['binds'], "#{pe}-run:/run/isis4r")
      assert(File.exist?(File.join(RUBY, "#{pe}-run/.gitkeep")), "#{pe}-run is kept")
    end
  end

  # What bgp4rd leaves to the lab: strict mode, rp_filter 0, sr0,
  # tunsrc, the VRF devices on their tables and gmain on 254. Written to
  # /proc/sys: the isis4r image has no sysctl (measured).
  def test_each_pe_sets_what_bgp4rd_leaves_to_the_lab
    %w[pe1 pe2].each_with_index do |pe, i|
      cmd = nodes(RUBY)[pe]['cmd']
      assert_no_match(/sysctl/, cmd, pe)
      assert_match(%r{echo 1 > /proc/sys/net/vrf/strict_mode}, cmd, pe)
      assert_match(%r{for f in /proc/sys/net/ipv4/conf/\*/rp_filter; do echo 0 > \$f; done}, cmd, pe)
      assert_match(/ip link add sr0 type dummy/, cmd, pe)
      assert_match(/ip sr tunsrc set 2001:db8:ff::#{i + 1}/, cmd, pe)
      assert_match(/ip link add A type vrf table 100/, cmd, pe)
      assert_match(/ip link add B type vrf table 200/, cmd, pe)
      assert_match(/ip link add gmain type vrf table 254/, cmd, pe)
      assert(cmd.index('rp_filter') < cmd.index('ip link add A'), "#{pe}: rp_filter 0 before the devices")
    end
  end

  # pe1 dials pe2 and inj from its IPv6 loopback; pe2 listens on IPv6,
  # inj too, and inj names pe1 by that loopback.
  def test_the_sessions_meet
    p1, p2 = bgp4rd(RUBY, 'pe1-bgp'), bgp4rd(RUBY, 'pe2-bgp')
    assert_equal(%w[2001:db8:ff::1 2001:db8:ff::2], [p1['local_address'], p2['local_address']])
    assert_equal([['2001:db8:ff::2', true, true], ['2001:db8:19::2', true, nil]],
                 p1['neighbors'].collect { |x| x.values_at('address', 'connect', 'srv6') })
    assert_equal('::', p2['listen_address'])
    assert_equal([['2001:db8:ff::1', nil, true]], p2['neighbors'].collect { |x| x.values_at('address', 'connect', 'srv6') })
    sim = YAML.safe_load(read(RUBY, 'inj/sim.yml'))
    assert_equal('::', sim['listen_address'])
    assert_equal(['2001:db8:ff::1'], sim['neighbors'].collect { |x| x['address'] })
    assert_nothing_raised { BGP::Sim::Injector.new(sim) }
  end

  # The SIDs the gate expects are the ones the node files give.
  def test_the_gate_expects_the_sids_the_node_files_give
    pe1 = sids(RUBY, 'pe1')
    pe2 = sids(RUBY, 'pe2')
    assert_equal([['End.DT46', 'A', 'fc00:0:1:e000::'], ['End.DT46', 'B', 'fc00:0:1:e001::'],
                  ['End.DT4', 'global', 'fc00:0:1:e002::'], ['End.DT6', 'global', 'fc00:0:1:e003::']], pe1)
    assert_equal(%w[fc00:0:2:e000:: fc00:0:2:e001:: fc00:0:2:e002:: fc00:0:2:e003:: fc00:0:2:e004:: fc00:0:2:e005::],
                 pe2.collect(&:last))
    g = gate(RUBY)
    assert_match(/vrf_route pe1-bgp A 192\.168\.2\.0\/24 #{pe2[0][2]}/, g, "pe2's End.DT4 for A")
    assert_match(/vrf_route pe1-bgp A 2001:db8:2::\/64 #{pe2[1][2]}/, g, "pe2's End.DT6 for A")
    assert_match(/vrf_route pe1-bgp B 192\.168\.2\.0\/24 #{pe2[2][2]}/, g)
    assert_match(/vrf_route pe2-bgp A 192\.168\.1\.0\/24 #{pe1[0][2]}/, g)
    assert_match(/vrf_route pe2-bgp B 192\.168\.1\.0\/24 #{pe1[1][2]}/, g)
    assert_match(/\[\\"#{Regexp.escape(pe2[4][2])}\\"\]/, g, "pe2's global End.DT4")
  end

  # inj's SID sits in pe2's locator, so it resolves, and moves by one.
  def test_inj_s_sid_and_its_move
    spec = YAML.safe_load(read(RUBY, 'inj/sim.yml'))['specs']['vrf_a']
    first = BGP::Gen.new(spec).expected.first['srv6']['sid']
    moved = BGP::Gen.new(spec.merge('srv6' => spec['srv6'].merge('function' => spec['srv6']['function'] + 1))).expected.first['srv6']['sid']
    assert_equal(%w[fc00:0:2:f000:: fc00:0:2:f001::], [first, moved])
    assert_match(/inj_sid #{first}/, gate(RUBY))
    assert_match(/inj_sid #{moved}/, gate(RUBY))
    assert_match(/srv6_sid_moves/, gate(RUBY))
    assert_equal('65000:100', spec['route_target'], "VRF A's Route Target, so pe1 imports it")
  end

  # ---- srv6-l3vpn-frr -------------------------------------------------

  def test_the_frr_lab_has_its_nodes_and_links
    n = nodes(FRR)
    assert_equal(%w[ce1a ce1b ce2a ce2b p pe1 pe1-bgp pe2], n.keys.sort)
    %w[p pe2].each { |k| assert_equal('quay.io/frrouting/frr:10.7.1', n[k]['image'], k) }
    assert_equal('bgp4r-lab:latest', n['pe1-bgp']['image'])
    assert_match(/^bgpd=yes$/, read(FRR, 'pe2/daemons'))
    assert_match(/^bgpd=no$/, read(FRR, 'p/daemons'))
  end

  # zebra installs a VRF's SIDs the moment it appears and does not try a
  # refused one again (measured): strict mode first, after the module.
  def test_frr_s_pe_sets_strict_mode_before_its_vrfs
    exec = nodes(FRR)['pe2']['exec']
    strict = exec.index { |l| l.include?('net.vrf.strict_mode=1') }
    vrf = exec.index { |l| l.include?('ip link add A type vrf') }
    assert(strict && vrf && strict < vrf, exec.inspect)
    assert_match(/vrf-probe type vrf/, exec[strict], 'a throwaway VRF loads the module')
  end

  def test_frr_and_bgp4rd_meet
    p1 = bgp4rd(FRR, 'pe1-bgp')
    assert_equal([['2001:db8:ff::2', true, true]], p1['neighbors'].collect { |x| x.values_at('address', 'connect', 'srv6') })
    conf = read(FRR, 'pe2/frr.conf')
    assert_match(/^ neighbor 2001:db8:ff::1 remote-as 65000$/, conf)
    assert_match(/^ neighbor 2001:db8:ff::1 update-source 2001:db8:ff::2$/, conf)
    assert_match(/^ neighbor 2001:db8:ff::1 capability extended-nexthop$/, conf)
    assert_match(/^ sid vpn per-vrf export auto$/, conf, 'VRF A, End.DT46')
    assert_match(/^  sid vpn export auto$/, conf, 'VRF B, per family')
    assert_match(/^    prefix fc00:0:2::\/48 block-len 32 node-len 16 func-bits 16$/, conf)
    assert_nothing_raised { speaker(FRR, 'pe1-bgp') }
  end

  def test_the_frr_gate_expects_bgp4rd_s_sids_and_frr_s_reading
    pe1 = sids(FRR, 'pe1')
    assert_equal([['End.DT46', 'A', 'fc00:0:1:e000::'], ['End.DT46', 'B', 'fc00:0:1:e001::']], pe1)
    g = gate(FRR)
    assert_match(/frr_kernel A 192\.168\.1\.0\/24 #{pe1[0][2]}/, g)
    assert_match(/frr_kernel B 192\.168\.1\.0\/24 #{pe1[1][2]}/, g)
    # Transposed: FRR holds the SID with the function zeroed and Label
    # Value 0xe000 << 4 for A, 0xe001 << 4 for B (RFC 9252 section 4).
    assert_match(/frr_vpn 65000:11 #{0xe0000}/, g)
    assert_match(/frr_vpn 65000:12 #{0xe0010}/, g)
  end

  # ---- both -----------------------------------------------------------

  def test_ci_deploys_both_and_runs_their_gates
    yml = read(ROOT, '.github/workflows/capture.yml')
    %w[srv6-l3vpn-ruby srv6-l3vpn-frr].each do |lab|
      job = yml[/^  #{lab}:$.*?(?=^  [a-z0-9-]+:$|\z)/m]
      assert_not_nil(job, "capture.yml has a #{lab} job")
      assert_match(%r{git clone -q --depth 1 https://github.com/jeanmichel-gh/isis \.\./isis}, job)
      assert_match(/-t isis4r:latest/, job)
      assert_match(%r{sudo containerlab deploy -t routescope/labs/#{lab}/#{lab}\.clab\.yml}, job)
      assert_match(%r{bash routescope/labs/#{lab}/gate\.sh}, job)
    end
  end

  def test_each_gate_exits_on_a_failure
    [RUBY, FRR].each { |d| assert_match(/^exit "\$FAILED"$/, gate(d), d) }
  end

  def test_about_names_the_lab_its_role_and_each_scenario
    { RUBY => 'main', FRR => 'interop' }.each do |dir, role|
      about = read(dir, 'ABOUT.md')
      front = YAML.safe_load(about[/\A---\n(.*?)\n---\n/m, 1])
      assert_equal(role, front['role'], dir)
      nodes(dir).each_key { |n| assert_match(/`#{n}`/, about, "#{dir}: #{n}") }
      Dir[File.join(dir, 'scenarios', '*.yml')].each do |f|
        assert_match(/`#{File.basename(f, '.yml')}`/, about, f)
        assert_kind_of(Array, YAML.safe_load(File.read(f))['steps'], f)
      end
    end
  end
end
