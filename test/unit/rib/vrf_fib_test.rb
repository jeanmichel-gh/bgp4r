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
require 'bgp/rib'

# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
# Each command line is the form measured in a network namespace,
# iproute2 6.19 (bgp/rib/vrf_fib.rb).
class TestBgpRibVrfFib < Test::Unit::TestCase

  Hop = BGP::Rib::VpnTransport::Hop

  def setup
    @fib = BGP::Rib::VrfFib.new
  end

  def test_an_mpls_route_pushes_the_transport_then_the_vpn_label
    hop = Hop.new('mpls', [17003], '10.0.12.2', 'eth2', nil)
    assert_equal('ip route replace vrf A 192.168.2.0/30 encap mpls 17003/24001 via 10.0.12.2 dev eth2 proto bgp',
                 @fib.install_argv('A', '192.168.2.0/30', [17003, 24001], hop).join(' '))
  end

  def test_a_gre_route_pushes_the_vpn_label_into_the_tunnel
    hop = Hop.new('gre', [], nil, 'gre-pe2', nil)
    assert_equal('ip route replace vrf A 192.168.2.0/30 encap mpls 24001 dev gre-pe2 proto bgp',
                 @fib.install_argv('A', '192.168.2.0/30', [24001], hop).join(' '))
  end

  def test_remove_flush_and_the_device
    assert_equal('ip route del vrf A 192.168.2.0/30 proto bgp', @fib.remove_argv('A', '192.168.2.0/30').join(' '))
    assert_equal('ip route flush vrf A proto bgp', @fib.flush_argv('A').join(' '))
    assert_equal('ip -j -d link show dev A', @fib.link_argv('A').join(' '))
  end

  # Pull request 3: the VRF's label popped into it, and its connected
  # prefixes read back.
  def test_the_label_route_and_the_connected_prefixes
    assert_equal('ip -f mpls route replace 24000 dev A proto bgp', @fib.label_argv(24000, 'A').join(' '))
    assert_equal('ip -f mpls route del 24000 proto bgp', @fib.label_remove_argv(24000).join(' '))
    assert_equal('ip -f mpls route flush proto bgp', @fib.label_flush_argv.join(' '))
    assert_equal('ip -j route show vrf A proto kernel scope link', @fib.connected_argv('A').join(' '))
  end

  # Pull request 5: flush needs -6, replace takes the family from the
  # prefix (measured), so an IPv6 route is the same form, its gateway a
  # link-local.
  def test_ipv6_forms
    assert_equal('ip -6 route flush vrf A proto bgp', @fib.flush6_argv('A').join(' '))
    assert_equal('ip -6 -j route show vrf A proto kernel', @fib.connected6_argv('A').join(' '))
    hop = Hop.new('mpls', [17003], 'fe80::a8c1:abff:fef2:d683', 'eth1', nil, 'eui-64')
    assert_equal('ip route replace vrf A 2001:db8:2::/64 encap mpls 17003/16 via fe80::a8c1:abff:fef2:d683 dev eth1 proto bgp',
                 @fib.install_argv('A', '2001:db8:2::/64', [17003, 16], hop).join(' '))
  end

  # What is installed is read back from the kernel at each sync, and
  # compared as [labels, gateway, dev] (measured JSON, iproute2 6.19).
  def test_the_read_back_and_its_signature
    assert_equal('ip -j route show vrf A proto bgp', @fib.installed_argv('A').join(' '))
    assert_equal('ip -6 -j route show vrf A proto bgp', @fib.installed6_argv('A').join(' '))
    assert_equal('ip -j -f mpls route show proto bgp', @fib.labels_argv.join(' '))
    mpls = Hop.new('mpls', [17003], '10.0.12.2', 'eth1', nil)
    sent = @fib.install_argv('A', '192.168.2.0/24', [17003, 16], mpls)
    read = { 'dst' => '192.168.2.0/24', 'encap' => { 'encap_type' => 'mpls', 'dst' => '17003/16' },
             'gateway' => '10.0.12.2', 'dev' => 'eth1', 'flags' => [] }
    assert_equal(['17003/16', '10.0.12.2', 'eth1'], BGP::Rib::VrfFib.signature(sent))
    assert_equal(BGP::Rib::VrfFib.signature(sent), BGP::Rib::VrfFib.kernel_signature(read))
    gre = @fib.install_argv('A', '192.168.2.0/24', [24001], Hop.new('gre', [], nil, 'gre-pe2', nil))
    assert_equal(['24001', nil, 'gre-pe2'], BGP::Rib::VrfFib.signature(gre))
    assert_equal(['24001', nil, 'gre-pe2'],
                 BGP::Rib::VrfFib.kernel_signature({ 'dst' => '192.168.2.0/24', 'encap' => { 'encap_type' => 'mpls', 'dst' => '24001' }, 'dev' => 'gre-pe2' }))
  end

  # SRv6, docs/design/srv6-services.md pull request 3: each form taken by
  # the kernel and read back, iproute2 6.19, kernel 7.0, 2026-12-01. An
  # IPv4 route's IPv6 gateway is `via inet6` and reads back under "via".
  def test_an_srv6_route_and_how_it_reads_back
    hop = Hop.new('srv6', [], 'fc00:12::2', 'ab', nil)
    v4 = @fib.seg6_install_argv('A', '192.168.2.0/24', 'fc00:0:2:e000::', hop)
    assert_equal('ip route replace vrf A 192.168.2.0/24 encap seg6 mode encap segs fc00:0:2:e000:: via inet6 fc00:12::2 dev ab proto bgp',
                 v4.join(' '))
    v6 = @fib.seg6_install_argv('A', '2001:db8:2::/64', 'fc00:0:2:e000::', hop)
    assert_equal('ip route replace vrf A 2001:db8:2::/64 encap seg6 mode encap segs fc00:0:2:e000:: via fc00:12::2 dev ab proto bgp',
                 v6.join(' '))
    red = @fib.seg6_install_argv('A', '192.168.3.0/24', 'fc00:0:2:e000::', Hop.new('srv6', [], nil, 'ab', nil), 'encap.red')
    assert_equal('ip route replace vrf A 192.168.3.0/24 encap seg6 mode encap.red segs fc00:0:2:e000:: dev ab proto bgp',
                 red.join(' '))
    read4 = { 'dst' => '192.168.2.0/24', 'encap' => { 'encap_type' => 'seg6', 'mode' => 'encap', 'segs' => ['fc00:0:2:e000::'] },
              'via' => { 'family' => 'inet6', 'host' => 'fc00:12::2' }, 'dev' => 'ab', 'flags' => [] }
    read6 = { 'dst' => '2001:db8:2::/64', 'encap' => { 'encap_type' => 'seg6', 'mode' => 'encap', 'segs' => ['fc00:0:2:e000::'] },
              'gateway' => 'fc00:12::2', 'dev' => 'ab', 'metric' => 1024, 'flags' => [], 'pref' => 'medium' }
    readred = { 'dst' => '192.168.3.0/24', 'encap' => { 'encap_type' => 'seg6', 'mode' => 'encap.red', 'segs' => ['fc00:0:2:e000::'] },
                'dev' => 'ab', 'scope' => 'link', 'flags' => [] }
    assert_equal(['seg6 encap fc00:0:2:e000::', 'fc00:12::2', 'ab'], BGP::Rib::VrfFib.signature(v4))
    assert(BGP::Rib::VrfFib.same?(v4, BGP::Rib::VrfFib.kernel_signature(read4)))
    assert(BGP::Rib::VrfFib.same?(v6, BGP::Rib::VrfFib.kernel_signature(read6)))
    assert(BGP::Rib::VrfFib.same?(red, BGP::Rib::VrfFib.kernel_signature(readred)))
    assert(!BGP::Rib::VrfFib.same?(v4, BGP::Rib::VrfFib.kernel_signature(readred)), 'another mode and gateway')
    moved = read4.merge('encap' => read4['encap'].merge('segs' => ['fc00:0:2:e001::']))
    assert(!BGP::Rib::VrfFib.same?(v4, BGP::Rib::VrfFib.kernel_signature(moved)), 'another SID')
  end

  # Pull request 7: a CE's route, its gateway alone; the kernel names the
  # device, which is then not compared.
  def test_a_ce_route_and_how_it_reads_back
    argv = @fib.ce_install_argv('A', '172.16.1.0/24', '192.168.1.2')
    assert_equal('ip route replace vrf A 172.16.1.0/24 via 192.168.1.2 proto bgp', argv.join(' '))
    read = BGP::Rib::VrfFib.kernel_signature({ 'dst' => '172.16.1.0/24', 'gateway' => '192.168.1.2', 'dev' => 'eth3' })
    assert(BGP::Rib::VrfFib.same?(argv, read))
    assert(!BGP::Rib::VrfFib.same?(argv, [nil, '192.168.1.9', 'eth3']), 'another gateway')
    assert(!BGP::Rib::VrfFib.same?(argv, ['17003', '192.168.1.2', 'eth3']), 'a label it did not send')
    assert(!BGP::Rib::VrfFib.same?(argv, nil), 'not there')
    mpls = @fib.install_argv('A', '192.168.2.0/24', [17003, 16], Hop.new('mpls', [17003], '10.0.12.2', 'eth1', nil))
    assert(!BGP::Rib::VrfFib.same?(mpls, ['17003/16', '10.0.12.2', 'eth2']), 'a device it named counts')
  end

  # With no runner a real process runs, and its exit status is read.
  def test_with_no_runner_the_command_runs
    assert_equal(0, BGP::Rib::VrfFib.new(bin: 'true').run(%w[true]).status)
    assert_equal(1, BGP::Rib::VrfFib.new(bin: 'false').run(%w[false]).status)
    assert_equal(-1, BGP::Rib::VrfFib.new.run(%w[/nonexistent/ip]).status)
  end

  def test_a_runner_takes_the_running
    seen = []
    fib = BGP::Rib::VrfFib.new(runner: ->(argv) { seen << argv; BGP::Rib::Fib::IpRoute::Result.new(argv, 0, '') })
    assert(fib.run(fib.flush_argv('A')).ok?)
    assert_equal([%w[ip route flush vrf A proto bgp]], seen)
  end
end
