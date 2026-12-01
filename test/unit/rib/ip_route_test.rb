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

# Every command line asserted here was run against iproute2 6.1.0 in a
# network namespace before it was written down. Nothing in this file needs
# iproute2, root, or a routing table: argv is a pure function, which is
# the whole reason it is separate from running it.
#
# BGP:: names are written out in full here, see Conventions in CLAUDE.md.
class TestBgpRibIpRoute < Test::Unit::TestCase

  def install(prefix = '192.0.2.0/24', next_hop = '10.0.0.2')
    BGP::Rib::Fib::Op.new(:install, prefix, next_hop)
  end

  def remove(prefix = '192.0.2.0/24')
    BGP::Rib::Fib::Op.new(:remove, prefix, nil)
  end

  # No default, so nobody reaches the main routing table without naming
  # it. Any table is accepted once named; this refuses no value.
  def test_the_table_is_required
    assert_raise(ArgumentError) { BGP::Rib::Fib::IpRoute.new(:table => nil) }
    assert_raise(ArgumentError) { BGP::Rib::Fib::IpRoute.new }
    assert_nothing_raised { BGP::Rib::Fib::IpRoute.new(:table => 254) }
  end

  def test_the_defaults
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal('100', ip.table)
    assert_equal('bgp', ip.proto)
    assert_nil(ip.netns)
    assert_nil(ip.dev)
  end

  # replace rather than add: on a prefix the table does not have it adds,
  # on one it has it changes the next hop, so one action covers both and
  # re-running it is harmless.
  def test_an_install
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal(%w[ip route replace 192.0.2.0/24 via 10.0.0.2
                    table 100 proto bgp], ip.argv(install))
  end

  def test_an_install_with_a_device
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :dev => 'veth0')
    assert_equal(%w[ip route replace 192.0.2.0/24 via 10.0.0.2 dev veth0
                    table 100 proto bgp], ip.argv(install))
  end

  # ip -n NS rather than ip netns exec NS ip: one process, not two.
  def test_an_install_in_a_namespace
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :netns => 'bgp4r')
    assert_equal(%w[ip -n bgp4r route replace 192.0.2.0/24 via 10.0.0.2
                    table 100 proto bgp], ip.argv(install))
  end

  def test_another_proto
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :proto => 'static')
    assert_equal('static', ip.argv(install).last)
  end

  # ip takes the family before the subcommand, and a v6 prefix with no -6
  # is rejected rather than guessed.
  def test_an_ipv6_install
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal(%w[ip -6 route replace 2001:db8:1::/48 via 2001:db8::1
                    table 100 proto bgp],
                 ip.argv(install('2001:db8:1::/48', '2001:db8::1')))
  end

  def test_an_ipv6_install_in_a_namespace
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :netns => 'bgp4r')
    argv = ip.argv(install('2001:db8:1::/48', '2001:db8::1'))
    assert_equal(%w[ip -6 -n bgp4r route replace], argv[0, 6],
                 'the family comes before the namespace')
  end

  # No via and no dev on a del: the prefix, the table and the proto name
  # the route, and naming a next hop that has since changed would mean
  # matching nothing.
  def test_a_removal
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :dev => 'veth0')
    assert_equal(%w[ip route del 192.0.2.0/24 table 100 proto bgp],
                 ip.argv(remove))
  end

  # proto on a del reads as a filter, so this removes the route only if it
  # is one bgp4r put there. Without it a del would take out a route of the
  # same prefix that something else owns.
  def test_a_removal_keeps_the_proto_filter
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal(%w[proto bgp], ip.argv(remove).last(2))
  end

  def test_an_ipv6_removal
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal(%w[ip -6 route del 2001:db8:1::/48 table 100 proto bgp],
                 ip.argv(remove('2001:db8:1::/48')))
  end

  def test_argv_of_nothing_raises
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_raise(ArgumentError) { ip.argv(nil) }
  end

  # A show has no prefix to read the family off, and ip shows one family
  # at a time, so a table holding both takes two commands.
  def test_show
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :netns => 'bgp4r')
    assert_equal(%w[ip -n bgp4r route show table 100 proto bgp],
                 ip.show_argv)
    assert_equal(%w[ip -6 -n bgp4r route show table 100 proto bgp],
                 ip.show_argv(:ipv6 => true))
  end

  def test_flush
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    assert_equal(%w[ip route flush table 100 proto bgp], ip.flush_argv)
    assert_equal(%w[ip -6 route flush table 100 proto bgp],
                 ip.flush_argv(:ipv6 => true))
  end

  # Nothing here is handed to a shell, so a prefix is an argument and not
  # a string to be quoted.
  def test_every_command_is_an_array_of_arguments
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100)
    [ip.argv(install), ip.argv(remove), ip.show_argv, ip.flush_argv].each do |argv|
      assert_instance_of(Array, argv)
      argv.each { |a| assert_instance_of(String, a) }
    end
  end

  def test_another_binary
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :bin => '/usr/sbin/ip')
    assert_equal('/usr/sbin/ip', ip.argv(install).first)
  end

  # Running the commands. A runner means nothing here starts a process, and
  # the cases below that do start one use coreutils rather than iproute2,
  # so none of this needs root or a routing table.

  def test_a_runner_is_used_instead_of_running_anything
    seen = []
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100,
                                    :runner => lambda { |argv|
                                      seen << argv
                                      BGP::Rib::Fib::IpRoute::Result.new(argv, 0, '')
                                    })
    assert(ip.run(install).ok?)
    assert(ip.show.ok?)
    assert(ip.flush(:ipv6 => true).ok?)
    assert_equal(3, seen.size)
    assert_equal(%w[ip route replace], seen[0][0, 3])
    assert_equal(%w[ip route show], seen[1][0, 3])
    assert_equal(%w[ip -6 route flush], seen[2][0, 4])
  end

  # The real path, through IO.popen. /bin/true ignores its arguments and
  # exits 0, which is enough to prove the command ran and the status was
  # read back.
  def test_without_a_runner_it_runs_the_command
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :bin => 'true')
    result = ip.run(install)
    assert(result.ok?)
    assert_equal(0, result.status)
    assert_equal('true', result.argv.first)
  end

  def test_a_failing_command_is_a_failed_result
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :bin => 'false')
    result = ip.run(install)
    assert(!result.ok?)
    assert_equal(1, result.status)
  end

  # stderr is folded into the output, because that is where ip says what
  # went wrong and a caller wants it in the log beside the command. cat
  # stands in for ip here: it writes its complaint to stderr and exits 1.
  def test_the_output_carries_what_the_command_said_on_stderr
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100, :bin => 'cat')
    result = ip.run(install)
    assert(!result.ok?)
    assert_match(/No such file or directory/, result.output)
  end

  # No iproute2 on the machine at all is a failed result like any other,
  # not an exception the caller has to rescue.
  def test_a_missing_binary_is_a_failure_and_not_an_exception
    ip = BGP::Rib::Fib::IpRoute.new(:table => 100,
                                    :bin => '/nonexistent/bin/ip')
    result = nil
    assert_nothing_raised { result = ip.run(install) }
    assert(!result.ok?)
    assert_equal(-1, result.status, 'a status no exiting process produces')
    assert_match(/No such file or directory/, result.output)
  end

  def test_a_result_prints_the_command
    ok = BGP::Rib::Fib::IpRoute::Result.new(%w[ip route del 192.0.2.0/24], 0, '')
    assert(ok.ok?)
    assert_equal('ip route del 192.0.2.0/24', ok.command)
    assert_equal('ok: ip route del 192.0.2.0/24', ok.to_s)
    bad = BGP::Rib::Fib::IpRoute::Result.new(%w[ip route del 192.0.2.0/24], 2,
                                             "RTNETLINK answers: No such process\n")
    assert(!bad.ok?)
    assert_equal('failed (2): ip route del 192.0.2.0/24: ' \
                 'RTNETLINK answers: No such process', bad.to_s)
  end

  def test_to_s
    assert_equal('ip route, table 100, proto bgp',
                 BGP::Rib::Fib::IpRoute.new(:table => 100).to_s)
    assert_equal('ip route, table 100, proto bgp, netns bgp4r, dev veth0',
                 BGP::Rib::Fib::IpRoute.new(:table => 100, :netns => 'bgp4r',
                                            :dev => 'veth0').to_s)
  end


  # --- what another program holds ----------------------------------------

  # The table read once, both families. What `ip -j route show table 254`
  # answered on l3vpn-lab's ce1a (iproute2 6.19): a connected route, one
  # of ours, and a static one added by hand, which has no protocol.
  def test_holders_are_every_prefix_another_program_has
    v4 = '[{"dst":"192.168.1.0/24","dev":"eth1","protocol":"kernel","scope":"link","prefsrc":"192.168.1.2","flags":[]},' \
         '{"dst":"172.16.2.0/24","gateway":"192.168.1.1","dev":"eth1","protocol":"bgp","flags":[]},' \
         '{"dst":"10.9.9.9","gateway":"192.168.1.1","dev":"eth1","flags":[]},' \
         '{"dst":"default","gateway":"172.20.20.1","dev":"eth0","flags":[]}]'
    v6 = '[{"dst":"2001:db8:1::/64","dev":"eth1","protocol":"kernel","metric":256,"flags":[],"pref":"medium"},' \
         '{"type":"multicast","dst":"ff00::/8","dev":"eth1","protocol":"kernel","flags":[]}]'
    seen = []
    runner = lambda do |argv|
      seen << argv.join(' ')
      BGP::Rib::Fib::IpRoute::Result.new(argv, 0, argv.include?('-6') ? v6 : v4)
    end
    ip = BGP::Rib::Fib::IpRoute.new(:table => 254, :runner => runner)
    assert_equal({ '192.168.1.0/24' => 'kernel', '10.9.9.9/32' => 'static', '0.0.0.0/0' => 'static',
                   '2001:db8:1::/64' => 'kernel' }, ip.holders)
    assert_equal(['ip -j route show table 254', 'ip -6 -j route show table 254'], seen)
  end

  def test_holders_with_a_table_that_cannot_be_read_is_none
    runner = ->(argv) { BGP::Rib::Fib::IpRoute::Result.new(argv, 2, 'Error') }
    assert_equal({}, BGP::Rib::Fib::IpRoute.new(:table => 254, :runner => runner).holders)
  end

  # --- SRv6, docs/design/srv6-services.md pull request 5 ---------------
  #
  # `ip -j -6 route get fibmatch SID`, measured, iproute2 6.19.
  def srv6_ip(answer, status = 0, **opts)
    @calls = []
    runner = lambda do |argv|
      @calls << argv.join(' ')
      out = argv.include?('fibmatch') ? answer : ''
      BGP::Rib::Fib::IpRoute::Result.new(argv, argv.include?('fibmatch') ? status : 0, out)
    end
    BGP::Rib::Fib::IpRoute.new(:table => 254, :runner => runner, **opts)
  end

  LOCATOR = '[{"dst":"fc00:0:2::/48","gateway":"fc00:12::2","dev":"p1p2","flags":[]}]'

  def srv6_op(prefix) ; BGP::Rib::Fib::Op.new(:install, prefix, 'fc00:12::2', 'fc00:0:2:e003::') ; end

  def test_a_route_toward_a_sid_resolves_it_first
    ip = srv6_ip(LOCATOR)
    assert(ip.run(srv6_op('10.255.0.2/32')).ok?)
    assert_equal(['ip -6 -j route get fibmatch fc00:0:2:e003::',
                  'ip route replace 10.255.0.2/32 encap seg6 mode encap segs fc00:0:2:e003:: via inet6 fc00:12::2 dev p1p2 table 254 proto bgp'],
                 @calls)
    srv6_ip(LOCATOR, :srv6_mode => 'encap.red', :netns => 'pe1').run(srv6_op('2001:db8:ff::2/128'))
    assert_equal('ip -6 -n pe1 route replace 2001:db8:ff::2/128 encap seg6 mode encap.red segs fc00:0:2:e003:: via fc00:12::2 dev p1p2 table 254 proto bgp',
                 @calls.last)
  end

  # The spec's question 3: a default route does not resolve a SID, and
  # nothing is installed.
  def test_a_sid_with_no_route_or_only_a_default_is_not_installed
    r = srv6_ip('[{"dst":"default","gateway":"fc00:12::2","dev":"p1p2"}]').run(srv6_op('10.255.0.2/32'))
    assert(!r.ok?)
    assert_equal('SID fc00:0:2:e003:: is reached only by the default route', r.output)
    assert_equal(1, @calls.size, 'no install was run')
    r = srv6_ip("RTNETLINK answers: Network is unreachable\n", 2).run(srv6_op('10.255.0.2/32'))
    assert_match(/\Ano route to SID fc00:0:2:e003::/, r.output)
    assert_match(/has no device/, srv6_ip('[{"dst":"fc00::/16"}]').run(srv6_op('10.255.0.2/32')).output)
    assert_equal(['p1p2'], [srv6_ip('[{"dst":"fc00:12::/64","dev":"p1p2"}]').resolve_sid('x').last])
  end
end
