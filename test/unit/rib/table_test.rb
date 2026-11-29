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

class TestBgpRibTable < Test::Unit::TestCase
  include BGP
  include BGP::Rib

  LOCAL_AS = 65001
  E1 = Peer.new(address: '10.0.0.2', remote_as: 65002, router_id: '2.2.2.2', local_as: LOCAL_AS)
  E2 = Peer.new(address: '10.0.0.3', remote_as: 65003, router_id: '3.3.3.3', local_as: LOCAL_AS)
  I1 = Peer.new(address: '10.0.0.4', remote_as: LOCAL_AS, router_id: '4.4.4.4', local_as: LOCAL_AS)

  def route(peer, prefix='10.1.0.0/16', local_pref: nil, as_path: nil, med: nil, path_id: nil)
    attrs = [Origin.new(0), Next_hop.new(peer.address)]
    attrs << As_path.new(*(as_path || (peer.ebgp? ? [peer.remote_as] : [])))
    attrs << Local_pref.new(local_pref) if local_pref
    attrs << Multi_exit_disc.new(med) if med
    Route.new(prefix, Path_attribute.new(*attrs), peer, path_id: path_id)
  end

  def setup
    @rib = BGP::Rib.new(local_as: LOCAL_AS, router_id: '1.1.1.1')
    @changes = []
    @rib.on_change { |c| @changes << c }
  end

  def test_shortcut_builds_a_table
    assert_kind_of(Table, @rib)
    assert_equal(LOCAL_AS, @rib.local_as)
    assert_equal('1.1.1.1', @rib.router_id)
  end

  def test_announce_withdraw_and_fallback
    a, b = route(E1), route(E2)
    assert_equal([:added], @rib.announce(a).map(&:type))
    assert_equal([], @rib.announce(b), 'E1 still wins on router ID')
    assert_same(a, @rib.best('10.1.0.0/16'))
    changes = @rib.withdraw(E1, '10.1.0.0/16')
    assert_equal([[:replaced, a, b]], changes.map { |c| [c.type, c.old, c.new] })
    assert_equal([:withdrawn], @rib.withdraw(E2, '10.1.0.0/16').map(&:type))
    assert_equal([:added, :replaced, :withdrawn], @changes.map(&:type), 'listeners see the same changes')
  end

  # A destination named by an IPAddr is the same destination named by a
  # String. Route.normalize read the length off IPAddr#to_s, which drops
  # it, so an IPAddr announcement landed on a /32 and a /8 lookup missed
  # it. Nothing raised; the route was simply not there.
  def test_a_prefix_given_as_an_ipaddr_is_the_same_destination
    r = route(E1, IPAddr.new('10.1.0.0/16'))
    assert_equal([:added], @rib.announce(r).map(&:type))
    assert_same(r, @rib.best('10.1.0.0/16'), 'found by its String spelling')
    assert_same(r, @rib.best(IPAddr.new('10.1.0.0/16')))
    assert_equal(1, @rib.candidates('10.1.0.0/16').size)
    assert_equal([:withdrawn], @rib.withdraw(E1, IPAddr.new('10.1.0.0/16')).map(&:type),
                 'and withdrawn by either')
  end

  def test_withdraw_unknown_changes_nothing
    assert_equal([], @rib.withdraw(E1, '10.1.0.0/16'))
    assert_equal([], @changes)
  end

  def test_peer_down_falls_back_on_every_prefix
    %w[10.1.0.0/16 10.2.0.0/16].each do |p|
      @rib.announce(route(E1, p))
      @rib.announce(route(E2, p))
    end
    @rib.announce(route(E1, '10.3.0.0/16'))
    changes = @rib.peer_down(E1)
    assert_equal({ '10.1.0.0/16' => :replaced, '10.2.0.0/16' => :replaced, '10.3.0.0/16' => :withdrawn },
                 changes.to_h { |c| [c.prefix, c.type] })
    assert @rib.adj_rib_in(E1).empty?
    assert_equal([E2, E2], %w[10.1.0.0/16 10.2.0.0/16].map { |p| @rib.best(p).peer })
    assert_equal([], @rib.peer_down(E1), 'twice is harmless')
  end

  def test_local_pref_from_ebgp_is_ignored
    # RFC 4271 section 5.1.5. With it, E2 would win on LOCAL_PREF.
    @rib.announce(route(E1))
    @rib.announce(route(E2, local_pref: 500))
    assert_same(E1, @rib.best('10.1.0.0/16').peer)
    imported = @rib.candidates('10.1.0.0/16').find { |r| r.peer == E2 }
    assert_nil(imported.local_pref)
    assert_equal(500, @rib.adj_rib_in(E2)['10.1.0.0/16'].local_pref, 'the Adj-RIB-In keeps the route as received')
  end

  def test_local_pref_from_ibgp_is_used
    @rib.announce(route(E1))
    @rib.announce(route(I1, as_path: [65009], local_pref: 500))
    assert_same(I1, @rib.best('10.1.0.0/16').peer)
    assert_equal(:local_pref, @rib.result('10.1.0.0/16').reason)
  end

  def test_import_block_can_change_or_reject
    rib = BGP::Rib.new(local_as: LOCAL_AS, router_id: '1.1.1.1', import: lambda { |r|
      next nil if r.prefix == '10.9.0.0/16'
      next r unless r.peer == E2
      pa = Path_attribute.new(r.path_attribute.encode(true), true)
      pa.add(Local_pref.new(300))
      r.with_path_attribute(pa)
    })
    rib.announce(route(E1))
    rib.announce(route(E2))
    assert_same(E2, rib.best('10.1.0.0/16').peer, 'policy set LOCAL_PREF 300 on E2 routes')
    assert_equal([], rib.announce(route(E1, '10.9.0.0/16')), 'rejected')
    assert_equal(1, rib.adj_rib_in(E1).paths('10.9.0.0/16').size, 'still in the Adj-RIB-In')
    assert_equal([], rib.candidates('10.9.0.0/16'))
  end

  def test_refresh_reruns_import_and_decision
    reject = false
    rib = BGP::Rib.new(local_as: LOCAL_AS, router_id: '1.1.1.1', import: ->(r) { reject && r.peer == E1 ? nil : r })
    rib.announce(route(E1))
    rib.announce(route(E2))
    assert_same(E1, rib.best('10.1.0.0/16').peer)
    reject = true
    changes = rib.refresh
    assert_equal([[:replaced, E1, E2]], changes.map { |c| [c.type, c.old.peer, c.new.peer] })
  end

  def test_add_path_routes_from_one_peer
    a, b = route(E1, path_id: 1, med: 20), route(E1, path_id: 2, med: 10)
    @rib.announce(a)
    @rib.announce(b)
    assert_same(b, @rib.best('10.1.0.0/16'))
    assert_equal(:med, @rib.result('10.1.0.0/16').reason)
    @rib.withdraw(E1, '10.1.0.0/16', 2)
    assert_same(a, @rib.best('10.1.0.0/16'))
  end

  # Random announcements, withdrawals and session drops. After every step
  # the table must match a decision run from scratch over everything the
  # peers have sent, and the change events must describe exactly what moved.
  # RIB_MODEL_STEPS=5000 runs a longer check.
  def test_model_check_against_a_full_recompute
    steps = Integer(ENV.fetch('RIB_MODEL_STEPS', 400))
    [11, 23, 42].each { |seed| model_check(seed, steps) }
  end

  # Thread safety. A Table takes one reentrant lock, so several sessions can
  # feed it while another thread reads it.

  # synchronize must keep a feeder out for as long as the block runs, which
  # is the whole point of offering it: a read of several things sees one
  # state. Without the lock the announce lands while the block is running.
  def test_synchronize_keeps_a_feeder_out
    started = Queue.new
    feeder = nil
    @rib.synchronize do
      feeder = Thread.new do
        started << true
        @rib.announce(route(E1, '10.9.0.0/16'))
      end
      started.deq                       # the thread is running
      sleep 0.05                        # and has had time to get in, if it could
      assert_nil(@rib.best('10.9.0.0/16'), 'the feeder got in while the lock was held')
      assert_equal(0, @rib.loc_rib.size)
    end
    feeder.join
    assert_not_nil(@rib.best('10.9.0.0/16'), 'the feeder got in once the lock was free')
  end

  # The lock is reentrant for the thread that holds it, so a listener may
  # call back into the table. A plain Mutex#synchronize would deadlock here,
  # which is why Table#sync checks Mutex#owned? first.
  def test_a_listener_may_call_back_into_the_table
    seen = []
    @rib.on_change do |c|
      # Every one of these takes the lock again on this thread.
      seen << [c.prefix, @rib.best(c.prefix), @rib.candidates(c.prefix).size, @rib.peers.size]
    end
    a = route(E1, '10.1.0.0/16')
    @rib.announce(a)
    assert_equal([['10.1.0.0/16', a, 1, 1]], seen)
    @rib.withdraw(E1, '10.1.0.0/16')
    assert_equal(['10.1.0.0/16', nil, 0, 1], seen.last)
  end

  # A listener may also announce, which is the shape an export rule takes.
  def test_a_listener_may_change_the_table
    @rib.on_change do |c|
      @rib.announce(route(E2, '10.2.0.0/16')) if c.prefix == '10.1.0.0/16' && c.new
    end
    @rib.announce(route(E1, '10.1.0.0/16'))
    assert_not_nil(@rib.best('10.2.0.0/16'), 'the listener\'s own announce landed')
    assert_equal(%w[10.1.0.0/16 10.2.0.0/16], @changes.map(&:prefix).sort)
  end

  # ---- off_change ----

  # The counterpart on_change went without for as long as it existed. The
  # Proc is the handle, so a caller keeps the one it registered.
  def test_off_change_stops_a_listener_being_called
    seen = []
    listener = proc { |c| seen << c.prefix }
    @rib.on_change(&listener)
    assert_equal(2, @rib.listener_count, 'setup registered one and this is the second')
    @rib.announce(route(E1, '10.1.0.0/16'))
    assert_equal(['10.1.0.0/16'], seen)
    @rib.off_change(listener)
    assert_equal(1, @rib.listener_count)
    @rib.announce(route(E1, '10.2.0.0/16'))
    assert_equal(['10.1.0.0/16'], seen, 'nothing more reached it')
    assert_equal(%w[10.1.0.0/16 10.2.0.0/16], @changes.map(&:prefix).sort,
                 'and the other listener is untouched')
  end

  # True when it took one off and false when there was nothing to take, so
  # a caller removing one twice can tell which call did it.
  def test_off_change_says_whether_it_removed_one
    listener = proc { |_c| }
    assert_equal(false, @rib.off_change(listener), 'it was never registered')
    @rib.on_change(&listener)
    assert_equal(true, @rib.off_change(listener))
    assert_equal(false, @rib.off_change(listener), 'and not twice')
  end

  # **The one that pins the copy-on-write.** decide reads @listeners once
  # and walks that Array, so deleting from it in place while it is being
  # walked makes Array#each skip the element after the one removed: the
  # listener that removed itself sat at index 0, the next moved down into
  # it, and the walk went on at index 1. So the listener beside it would
  # miss the very change it was called about, silently. on_change and
  # off_change replace the Array instead, and freeze it.
  def test_a_listener_that_removes_itself_does_not_hide_the_change_from_the_next
    seen = []
    first = nil
    first = proc { |c| seen << [:first, c.prefix] ; @rib.off_change(first) }
    second = proc { |c| seen << [:second, c.prefix] }
    @rib.on_change(&first)
    @rib.on_change(&second)
    @rib.announce(route(E1, '10.1.0.0/16'))
    assert_equal([[:first, '10.1.0.0/16'], [:second, '10.1.0.0/16']], seen,
                 'both ran, in order, on the change the first one removed itself during')
    @rib.announce(route(E1, '10.2.0.0/16'))
    assert_equal([:second, '10.2.0.0/16'], seen.last)
    assert_equal(1, seen.count { |(who, _)| who == :first }, 'the first ran once')
  end

  # Frozen, so a later `<<` raises here rather than quietly costing the
  # guarantee above.
  def test_the_listener_list_is_frozen
    assert(@rib.instance_variable_get(:@listeners).frozen?)
    @rib.on_change { |_c| }
    assert(@rib.instance_variable_get(:@listeners).frozen?, 'and after a second one')
  end

  # Several threads feeding one table must lose nothing. Each thread owns its
  # own prefixes and peer, so the expected end state is exact.
  def test_many_threads_feeding_one_table
    peers = (2..9).map do |i|
      Peer.new(address: "10.0.0.#{i}", remote_as: 65000 + i, router_id: "#{i}.#{i}.#{i}.#{i}", local_as: LOCAL_AS)
    end
    per_peer = 40
    peers.map.with_index do |peer, i|
      Thread.new do
        per_peer.times { |n| @rib.announce(route(peer, "10.#{i + 100}.#{n}.0/24")) }
      end
    end.each(&:join)

    expected = peers.size * per_peer
    assert_equal(expected, @rib.loc_rib.size)
    assert_equal(expected, @changes.size, 'no change was lost')
    assert_equal(expected, @changes.map(&:prefix).uniq.size, 'and none was counted twice')
    assert_equal(peers.sort_by(&:address), @rib.peers.sort_by(&:address))
    peers.each_with_index do |peer, i|
      assert_equal(per_peer, @rib.adj_rib_in(peer).size)
      assert_equal(peer, @rib.best("10.#{i + 100}.0.0/24").peer)
    end
  end

  # The same prefix from every thread, so they contend on one decision. One
  # route wins and the Loc-RIB holds exactly one, whatever the interleaving.
  def test_threads_contending_on_one_prefix
    peers = (2..9).map do |i|
      Peer.new(address: "10.0.0.#{i}", remote_as: 65000 + i, router_id: "#{i}.#{i}.#{i}.#{i}", local_as: LOCAL_AS)
    end
    peers.map { |peer| Thread.new { 20.times { @rib.announce(route(peer, '10.1.0.0/16')) } } }.each(&:join)

    assert_equal(1, @rib.loc_rib.size)
    assert_equal(peers.size, @rib.candidates('10.1.0.0/16').size, 'one path per peer')
    # Router ID is the last tie break here (RFC 4271 section 9.1.2.2 f), and
    # every route is otherwise equal, so the lowest wins.
    assert_equal('2.2.2.2', @rib.best('10.1.0.0/16').router_id)
    peers.map { |peer| Thread.new { @rib.peer_down(peer) } }.each(&:join)
    assert_equal(0, @rib.loc_rib.size)
    assert_equal([], @rib.candidates('10.1.0.0/16'))
  end

  # Originating our own prefixes. RFC 4271 section 5.1.2 wants an empty
  # AS_PATH on an originated route, which is also what makes the export
  # step come out right in both directions; see Table#originate.

  def test_originate_puts_a_prefix_of_ours_in_the_table
    assert_equal([:added], @rib.originate('10.9.0.0/16').map(&:type))
    assert_equal(1, @rib.loc_rib.size)
    r = @rib.best('10.9.0.0/16')
    assert(r.local?)
    assert_equal('empty', r.as_path, 'RFC 4271 section 5.1.2')
    assert_equal('1.1.1.1', r.next_hop, 'a placeholder the export step replaces')
    assert_equal(0, r.origin)
    assert_equal(['10.9.0.0/16'], @rib.originated)
  end

  def test_the_local_peer_is_one_object
    @rib.originate('10.9.0.0/16')
    @rib.originate('10.8.0.0/16')
    assert_same(@rib.local_peer, @rib.local_peer)
    assert_equal([@rib.local_peer], @rib.peers)
    assert_equal(2, @rib.adj_rib_in(@rib.local_peer).size)
  end

  def test_withdrawing_what_we_originated
    @rib.originate('10.9.0.0/16')
    assert_equal([:withdrawn], @rib.withdraw(@rib.local_peer, '10.9.0.0/16').map(&:type))
    assert(@rib.loc_rib.empty?)
    assert_equal([], @rib.originated)
  end

  # Section 5.1.1: "The ORIGIN attribute is generated by the speaker that
  # originates the associated routing information", and it does not say
  # which value, so the caller picks. 2 is INCOMPLETE.
  def test_the_origin_is_the_callers
    @rib.originate('10.9.0.0/16', :origin => 2)
    assert_equal(2, @rib.best('10.9.0.0/16').origin)
  end

  # A script that wants communities or a MED on what it originates passes
  # the attributes itself, and nothing is added to them.
  def test_attributes_can_be_given_whole
    pa = BGP::Path_attribute.new(Origin.new(0), As_path.new, Next_hop.new('1.1.1.1'),
                                 Communities.new('65001:9'))
    @rib.originate('10.9.0.0/16', :path_attribute => pa)
    assert_equal('65001:9', @rib.best('10.9.0.0/16').path_attribute[Communities].communities)
  end

  # Ours competes with a peer's for the same prefix, through the ordinary
  # decision process: the local peer carries our router ID, so the usual
  # tie breaks apply and nothing special is done for being ours.
  def test_an_originated_route_competes_with_a_peers
    @rib.originate('10.1.0.0/16')
    @rib.announce(route(E1))
    assert_equal(2, @rib.candidates('10.1.0.0/16').size)
    assert_equal(1, @rib.loc_rib.size)
  end

  # RFC 7313 section 4 on the table: a BoRR marks one AFI, the decision
  # does not look at the mark, and the EoRR's removal is decided again.
  def test_stale_routes_by_afi
    @rib.announce(route(E1, '10.1.0.0/16'))
    @rib.announce(route(E1, '2001:db8::/32'))
    @rib.announce(route(E2, '10.1.0.0/16', as_path: [65003, 65009]))
    assert_equal(1, @rib.mark_stale('10.0.0.2', 1))
    assert_equal(['refresh', nil], [@rib.stale(E1, '10.1.0.0/16'), @rib.stale(E1, '2001:db8::/32')])
    assert_equal(E1, @rib.best('10.1.0.0/16').peer, 'still best while stale (RFC 4724 section 4.2)')
    assert_equal(1, @rib.stale_size('10.0.0.2'))
    assert_equal(0, @rib.stale_size('10.0.0.3'))
    gone = @rib.purge_stale('10.0.0.2', 1)
    assert_equal(['10.1.0.0/16'], gone.collect(&:prefix))
    assert_equal(E2, @rib.best('10.1.0.0/16').peer, 'decided again: the other path')
    assert_not_nil(@rib.best('2001:db8::/32'), 'IPv6 was not marked, so it stays')
  end

  # An EoRR for one AFI leaves the other's stale routes alone.
  def test_a_purge_of_one_afi_leaves_the_other_stale
    @rib.announce(route(E1, '10.1.0.0/16'))
    @rib.announce(route(E1, '2001:db8::/32'))
    @rib.mark_stale('10.0.0.2', 1)
    @rib.mark_stale('10.0.0.2', 2)
    assert_equal(['10.1.0.0/16'], @rib.purge_stale('10.0.0.2', 1).collect(&:prefix))
    assert_equal('refresh', @rib.stale(E1, '2001:db8::/32'))
  end

  # on_import: each route as import left it, nil when it goes; again
  # for each route of a prefix revalidate decides; off_import stops it.
  def test_on_import
    seen = []
    l = proc { |prefix, peer, path_id, r| seen << [prefix, peer.address, path_id, r ? r.local_pref || :none : :gone] }
    assert_same(@rib, @rib.on_import(&l), 'self, as on_change answers')
    @rib.announce(route(E1, '10.1.0.0/16', local_pref: 300))
    assert_equal([['10.1.0.0/16', '10.0.0.2', nil, :none]], seen, 'as import left it: no LOCAL_PREF from an external peer')
    @rib.revalidate(['10.1.0.0/16'])
    assert_equal(['10.1.0.0/16', '10.0.0.2', nil, :none], seen.last, 'told again')
    @rib.withdraw(E1, '10.1.0.0/16')
    assert_equal(['10.1.0.0/16', '10.0.0.2', nil, :gone], seen.last)
    @rib.revalidate(['10.1.0.0/16'])
    assert_equal(3, seen.size, 'nothing imported, nothing to tell')
    assert_equal(true, @rib.off_import(l))
    assert_equal(false, @rib.off_import(l))
    @rib.announce(route(E1, '10.2.0.0/16'))
    assert_equal(3, seen.size)
  end

  def test_show_rows_say_stale
    @rib.announce(route(E1, '10.1.0.0/16'))
    @rib.mark_stale('10.0.0.2', 1)
    view = @rib.view
    assert_equal('refresh', view.rib('10.1.0.0/16').first[:paths].first[:stale])
    assert_equal('refresh', view.adj_in('10.0.0.2').first[:stale])
    assert_equal('refresh', view.routes('10.1.0.0/16').first[:stale], 'the best route per prefix too')
    @rib.announce(route(E1, '10.1.0.0/16', med: 3))
    assert_equal(false, view.adj_in('10.0.0.2').first.key?(:stale), 'a fresh row has no key')
    assert_equal(false, view.routes('10.1.0.0/16').first.key?(:stale), 'a fresh row has no key')
  end

  # LLGR_STALE on the best route's row, as on the others (RFC 9494
  # section 3.2), and no key on a route without it.
  def test_show_routes_says_llgr_stale
    r = route(E1, '10.1.0.0/16')
    @rib.announce(Route.new(r.prefix, Path_attribute.new(r.path_attribute.encode(true), true) << Communities.new(:llgr_stale), E1))
    @rib.announce(route(E1, '10.2.0.0/16'))
    view = @rib.view
    assert_equal(true, view.routes('10.1.0.0/16').first[:llgr_stale])
    assert_equal(false, view.routes('10.2.0.0/16').first.key?(:llgr_stale))
  end

  # RFC 4724 section 4.2 on the table: the kept family is marked
  # 'restart', a route already stale too, and stays best; the other goes.
  # Deleting what was stale is the helper's, before this, and only with
  # no N bit (RFC 8538 section 4.1).
  def test_peer_down_keeps_a_family
    @rib.announce(route(E1, '10.1.0.0/16'))
    @rib.announce(route(E1, '10.2.0.0/16'))
    @rib.announce(route(E1, '2001:db8::/32'))
    @rib.mark_stale('10.0.0.2', 1)
    @rib.announce(route(E1, '10.1.0.0/16', med: 5))
    @rib.peer_down(E1, [[1, 1]])
    assert_equal({ '10.1.0.0/16' => 'restart', '10.2.0.0/16' => 'restart' },
                 @rib.adj_rib_in(E1).prefixes.to_h { |p| [p, @rib.stale(E1, p)] }, 'IPv6 not kept')
    assert_equal(E1, @rib.best('10.1.0.0/16').peer)
    assert_nil(@rib.best('2001:db8::/32'))
    @rib.peer_down(E1, [[1, 1]])
    assert_equal(2, @rib.adj_rib_in(E1).size, 'a second restart keeps them too')
  end

  # Origin validation, as bgp/daemon/rpki.rb answers it, with a state
  # set by prefix.
  class Rov
    attr_accessor :invalid, :states
    def initialize(invalid) ; @invalid, @states = invalid, {} ; end
    def state(route) ; @states.fetch(route.prefix, :not_found) ; end
    def word(route) ; state(route).to_s ; end
  end

  def marked(peer, value)
    attrs = [Origin.new(0), Next_hop.new(peer.address), As_path.new(*(peer.ebgp? ? [peer.remote_as] : [])),
             Extended_communities.new(Origin_validation_state.new(value), Route_target.new(1, 1))]
    Route.new('10.1.0.0/16', Path_attribute.new(*attrs), peer)
  end

  # RFC 8097 section 2: from an external peer the community is dropped,
  # with origin validation on. Without it, and from an internal peer, it
  # stays.
  def test_rfc_8097_community_from_an_external_peer_is_dropped
    @rib.validator = Rov.new('accept')
    @rib.announce(marked(E1, :valid))
    ec = @rib.candidates('10.1.0.0/16').first.path_attribute[Extended_communities]
    assert_equal([Route_target], ec.communities.collect(&:class), 'the other community stays')
    @rib.announce(marked(I1, :valid))
    assert(Export.validation_state?(@rib.candidates('10.1.0.0/16').find { |r| r.peer == I1 }.path_attribute))
    only = Route.new('10.2.0.0/16', Path_attribute.new(Origin.new(0), Next_hop.new('10.0.0.2'), As_path.new(65002),
                                                         Extended_communities.new(Origin_validation_state.new(:valid))), E1)
    @rib.announce(only)
    assert(!@rib.candidates('10.2.0.0/16').first.path_attribute.has?(Extended_communities), 'and the attribute, empty')
    rt = Route.new('10.3.0.0/16', Path_attribute.new(Origin.new(0), Next_hop.new('10.0.0.2'), As_path.new(65002),
                                                     Extended_communities.new(Route_target.new(1, 1))), E1)
    @rib.announce(rt)
    assert_same(rt, @rib.candidates('10.3.0.0/16').first, 'no copy without the community')
    plain = BGP::Rib.new(local_as: LOCAL_AS, router_id: '1.1.1.1')
    plain.announce(marked(E1, :valid))
    assert(Export.validation_state?(plain.candidates('10.1.0.0/16').first.path_attribute))
  end

  # RFC 6811 section 4: revalidate decides the prefixes again.
  def test_revalidate
    rov = Rov.new('reject')
    @rib.validator = rov
    assert_same(rov, @rib.decision.validator)
    @rib.announce(route(E1))
    rov.states['10.1.0.0/16'] = :invalid
    assert(@rib.best('10.1.0.0/16'), 'nothing decided yet')
    assert_equal([:withdrawn], @rib.revalidate(['10.1.0.0/16', '10.1.0.0/16']).map(&:type))
    assert_nil(@rib.best('10.1.0.0/16'))
    assert_equal('invalid', @rib.validation(route(E1)))
    rov.states.clear
    assert_equal([:added], @rib.revalidate(['10.1.0.0/16']).map(&:type))
    assert_equal([], @rib.revalidate(['10.9.0.0/16']))
  end

  private

  def model_check(seed, steps)
    rng = Random.new(seed)
    peers = [E1, E2, I1, Peer.new(address: '10.0.0.5', remote_as: 65002, router_id: '5.5.5.5', local_as: LOCAL_AS)]
    prefixes = %w[10.1.0.0/16 10.2.0.0/16 10.3.0.0/16 10.4.0.0/24 10.5.0.0/24]
    rib = BGP::Rib.new(local_as: LOCAL_AS, router_id: '1.1.1.1')
    oracle = Decision.new(local_as: LOCAL_AS, router_id: '1.1.1.1')
    sent = {}   # [peer, prefix, path_id] => route, what each peer has sent
    mirror = {} # prefix => best route, rebuilt only from change events
    rib.on_change { |c| c.new ? mirror[c.prefix] = c.new : mirror.delete(c.prefix) }

    steps.times do |step|
      before = expected_best(oracle, sent, prefixes)
      peer = peers[rng.rand(peers.size)]
      prefix = prefixes[rng.rand(prefixes.size)]
      path_id = peer == peers[3] ? [nil, 1, 2][rng.rand(3)] : nil
      case rng.rand(10)
      when 0..5
        path = Array.new(rng.rand(4)) { [65002, 65003, 65004, 65005][rng.rand(4)] }
        path = [peer.remote_as] + path if peer.ebgp?
        path << LOCAL_AS if rng.rand(15) == 0 # a loop now and then
        r = route(peer, prefix, as_path: path, path_id: path_id,
                  local_pref: [nil, 90, 100, 200][rng.rand(4)], med: [nil, 0, 10, 20][rng.rand(4)])
        changes = rib.announce(r)
        sent[[peer, r.prefix, path_id]] = r
        touched = [r.prefix]
      when 6..8
        changes = rib.withdraw(peer, prefix, path_id)
        sent.delete([peer, prefix, path_id])
        touched = [prefix]
      else
        changes = rib.peer_down(peer)
        sent.delete_if { |(p, _, _), _| p == peer }
        touched = prefixes
      end
      after = expected_best(oracle, sent, prefixes)
      msg = "seed #{seed} step #{step}"
      prefixes.each do |p|
        assert(same?(after[p], rib.best(p)), "#{msg}: best for #{p}")
        assert(same?(after[p], mirror[p]), "#{msg}: change events for #{p}")
      end
      moved = prefixes.reject { |p| same?(before[p], after[p]) }
      assert_equal(moved.sort, changes.map(&:prefix).sort, "#{msg}: one change per prefix that moved")
      assert((changes.map(&:prefix) - touched).empty?, "#{msg}: only touched prefixes change")
    end
  end

  # What the decision picks from scratch, after the import rule.
  def expected_best(oracle, sent, prefixes)
    prefixes.to_h do |p|
      cands = sent.select { |(_, pfx, _), _| pfx == p }.values.map do |r|
        next r unless r.peer.ebgp? && r.local_pref
        pa = Path_attribute.new(r.path_attribute.encode(true), true)
        pa.delete(Local_pref)
        r.with_path_attribute(pa)
      end
      [p, oracle.best(cands).best]
    end
  end

  def same?(a, b)
    (a.nil? && b.nil?) || (a && b && a.same_path?(b))
  end
end
