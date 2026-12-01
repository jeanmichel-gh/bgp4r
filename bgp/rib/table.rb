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

require 'bgp/logging'
require 'bgp/rib/adj_rib_in'
require 'bgp/rib/llgr'
require 'bgp/rib/loc_rib'
require 'bgp/rib/peer_feed'
require 'bgp/rib/router'
require 'bgp/rib/show'
require 'bgp/rib/view'

module BGP
  module Rib

    # The routing information bases of one BGP speaker, tied together:
    # an Adj-RIB-In per peer, import, the decision process and the Loc-RIB.
    #
    #   rib = BGP::Rib.new(local_as: 65001, router_id: '1.1.1.1')
    #   rib.on_change { |c| puts "#{c.type} #{c.prefix}" }
    #   rib.announce(route)
    #   rib.withdraw(peer, '192.168.1.0/24')
    #   rib.peer_down(peer)
    #
    # Every change returns the Loc-RIB changes it caused, and also hands them
    # to the on_change blocks. Only the prefixes a change touches are decided
    # again.
    #
    # A Table is thread safe: every method here takes one lock, so several
    # sessions can feed it while a console thread reads it. Three things
    # follow from that, and they are the whole of what a caller must know.
    #
    # The on_change blocks run on the thread that made the change, while the
    # lock is held, so the changes a listener sees are in the order they
    # happened. A listener may call back into the table, because the lock is
    # reentrant for the thread that holds it. A listener that blocks holds
    # every other thread up, so do the work elsewhere: put the change on a
    # Queue and let another thread have it. off_change takes one off again.
    #
    # The decision and loc_rib readers, and the AdjRibIn that adj_rib_in
    # returns, are the objects themselves and have no lock of their own.
    # Reading one while another thread is feeding the table can read a half
    # finished change, and writing to one goes behind the table's back.
    # Hold the lock for those:
    #
    #   rib.synchronize { rib.loc_rib.each { |prefix, r| puts "#{prefix} #{r}" } }
    #
    # The methods on Table need no such care: best, result, candidates and
    # peers each take the lock themselves and copy what they return.
    class Table
      # #log and #logger. **This is the one logger of the three objects
      # below**: Router, PeerFeed and FibInstaller are each handed the
      # Table and read it from here, so none of their signatures moved
      # and a program cannot give one of them a different destination
      # than the other two.
      include BGP::Logging

      attr_reader :decision, :loc_rib

      # import: a block that takes a Route and returns the Route to use, a
      #   changed copy, or nil to reject it. It runs after the built in rules.
      # logger: the ->(level, message) this table and the three objects it
      #   builds log through; with none it is the process-wide Log.
      # Other options go to Decision.new: resolver, default_local_pref,
      #   always_compare_med, missing_med_worst, cluster_id.
      def initialize(local_as:, router_id:, import: nil, logger: nil, **decision_options)
        @logger = logger
        @decision = Decision.new(local_as: local_as, router_id: router_id, **decision_options)
        @loc_rib = LocRib.new(@decision)
        @import = import
        @adj_in = {}     # peer => AdjRibIn
        @imported = {}   # prefix => { [peer, path_id] => imported route }
        # Replaced rather than appended to, and frozen so it cannot be
        # anything else. See on_change.
        @listeners = [].freeze
        @import_listeners = [].freeze
        @lock = Mutex.new
      end

      def local_as ; @decision.local_as ; end
      def router_id ; @decision.router_id ; end

      # Runs the block holding the table's lock, so a read of several things
      # sees one state, and nothing else changes the table meanwhile. It
      # nests: a block that calls a Table method, or synchronize again, does
      # not deadlock.
      def synchronize(&block)
        sync(&block)
      end

      # Runs block on every Loc-RIB change. Returns self, so **the block
      # itself is the handle**: keep a reference to it and off_change takes
      # it off again.
      #
      #   listener = proc { |change| puts change.prefix }
      #   rib.on_change(&listener)
      #   rib.off_change(listener)
      #
      # A separate handle object was the other shape and buys nothing here:
      # every caller in the library already has to keep the Proc alive to
      # close over its own state, and a handle would be one more object to
      # keep beside it.
      #
      # **The list is replaced and never mutated in place**, and that is
      # what makes off_change safe to call from inside a listener. decide
      # reads @listeners once and walks that Array; deleting from an Array
      # that is being walked makes Enumerable skip the element after the
      # one removed, silently, so a listener that removed itself would stop
      # the next listener seeing that change. The new Array is frozen so a
      # later `<<` raises here rather than failing there.
      def on_change(&block)
        sync { @listeners = (@listeners + [block]).freeze }
        self
      end

      # Stops calling listener, the Proc on_change was given. True when it
      # was registered and false when it was not, so a caller that removes
      # one twice can tell which call did it.
      #
      # It takes the table's lock, and decide runs the listeners holding
      # that same lock, so this cannot interleave with a change: once it
      # has returned, no further change reaches that listener. What was
      # already queued by it is still queued, which is why Router#stop and
      # FibInstaller#stop drain between taking their listener off and
      # standing down.
      def off_change(listener)
        sync do
          next false unless @listeners.include?(listener)
          @listeners = (@listeners - [listener]).freeze
          true
        end
      end

      # Runs block on each change to what the decision reads, the routes
      # as `import` left them: `(prefix, peer, path_id, route)`, route nil
      # when the path is gone. It runs again for each route of a prefix
      # `revalidate` decides again, since its RPKI state may have moved.
      # BMP's post-policy view is this (RFC 7854 section 2,
      # bgp/daemon/bmp.rb). It runs holding the table's lock, as on_change
      # does. Returns self, and the block is the handle, as on_change's.
      def on_import(&block)
        sync { @import_listeners = (@import_listeners + [block]).freeze }
        self
      end

      # Stops calling listener, the Proc on_import was given. True when it
      # was registered.
      def off_import(listener)
        sync do
          next false unless @import_listeners.include?(listener)
          @import_listeners = (@import_listeners - [listener]).freeze
          true
        end
      end

      # How many blocks are listening. For a caller diagnosing a table
      # that is advertising or installing twice, which is what off_change
      # exists to make impossible.
      def listener_count ; sync { @listeners.size } ; end

      # The Adj-RIB-In of peer, created on first use.
      def adj_rib_in(peer)
        sync { @adj_in[peer] ||= AdjRibIn.new(peer) }
      end

      def peers ; sync { @adj_in.keys } ; end

      # Stores route in its peer's Adj-RIB-In, imports it, and decides its
      # prefix again. Returns the Loc-RIB changes, an empty Array or one.
      def announce(route)
        sync do
          adj_rib_in(route.peer).announce(route)
          set_imported(route.prefix, route.peer, route.path_id, import(route))
          decide(route.prefix)
        end
      end

      # Removes a route peer sent. Returns the Loc-RIB changes.
      def withdraw(peer, prefix, path_id=nil)
        sync do
          old = adj_rib_in(peer).withdraw(prefix, path_id)
          next [] unless old
          set_imported(old.prefix, peer, old.path_id, nil)
          decide(old.prefix)
        end
      end

      # Removes every route from peer, as when its session goes down. RFC
      # 4271 section 6: closing a connection means "the associated
      # Adj-RIB-In has been cleared", then "Entries in the Loc-RIB
      # associated with the remote peer are marked as invalid" and "The
      # local system recalculates its best routes for the destinations of
      # the routes marked as invalid". Returning the changes is the rest of
      # that sentence: the speaker advertises "either withdraws for the
      # routes marked as invalid, or the new best routes", which is what
      # Router#run_changes does with them. Returns the Loc-RIB changes.
      # keep: the families to retain, as [afi, safi], when the peer is
      # one we help through a graceful restart (RFC 4724 section 4.2):
      # their routes are kept and marked stale, 'restart', a route stale
      # already among them. Every other family goes, as RFC 4271 section
      # 6 has it. Empty, the default, is that rule for all of them.
      # Deleting what was stale before, RFC 4724's consecutive restart
      # rule when no N bit was exchanged (RFC 8538 section 4.1), is the
      # helper's, before this runs (GracefulRestart#down).
      def peer_down(peer, keep = [])
        sync do
          ribin = @adj_in[peer]
          next [] unless ribin
          kept = ->(r) { keep.include?([Table.afi_of(r.prefix), IANA::SAFI::UNICAST]) }
          removed = if keep.empty?
                      ribin.flush
                    else
                      gone = ribin.routes.reject { |r| kept.(r) }
                      gone.each { |r| ribin.withdraw(r.prefix, r.path_id) }
                      # A route in its LLGR period keeps that mark at a
                      # second restart (RFC 9494 section 4.2).
                      ribin.mark_stale('restart') { |r| ribin.stale(r.prefix, r.path_id) != Llgr::MARK }
                      gone
                    end
          removed.each { |r| set_imported(r.prefix, peer, r.path_id, nil) }
          removed.map(&:prefix).uniq.flat_map { |prefix| decide(prefix) }
        end
      end

      # Marks stale the routes of one address family from the peer at
      # address, as a BoRR asks (RFC 7313 section 4). afi picks IPv4 or IPv6
      # by the prefix, since the table keeps both and keys a route by its
      # prefix alone. The decision does not look at the mark (RFC 4724
      # section 4.2). Returns how many were marked.
      def mark_stale(address, afi, reason = 'refresh')
        sync do
          ribins_of(address).sum { |ribin| ribin.mark_stale(reason) { |r| Table.afi_of(r.prefix) == afi } }
        end
      end

      # Removes what is still stale of that family from that peer, as an
      # EoRR asks, and decides the prefixes again. Returns the routes
      # removed; the Loc-RIB changes go to the listeners, as a withdrawal's
      # do.
      def purge_stale(address, afi)
        sync do
          gone = ribins_of(address).flat_map { |ribin| ribin.purge_stale { |r| Table.afi_of(r.prefix) == afi } }
          gone.each { |r| set_imported(r.prefix, r.peer, r.path_id, nil) }
          gone.map(&:prefix).uniq.each { |prefix| decide(prefix) }
          gone
        end
      end

      # RFC 9494 section 4.2, the LLGR period begins for one family of the
      # peer at address: each route of it still stale "MUST attach the
      # LLGR_STALE community", and one carrying NO_LLGR "MUST NOT be
      # retained". The prefixes are decided again, since such a route is
      # least preferred now (section 4.4), and the Router sends what
      # changed. Answers [routes marked, routes removed].
      def llgr_stale(address, afi)
        sync do
          marked, gone = [], []
          ribins_of(address).each do |ribin|
            ribin.stale_routes.each do |r, _|
              next unless Table.afi_of(r.prefix) == afi
              if Llgr.no_llgr?(r.path_attribute)
                ribin.withdraw(r.prefix, r.path_id)
                set_imported(r.prefix, r.peer, r.path_id, nil)
                gone << r
              else
                n = r.with_path_attribute(Llgr.attach(r.path_attribute))
                ribin.announce(n)
                ribin.mark(n, Llgr::MARK)
                set_imported(n.prefix, n.peer, n.path_id, import(n))
                marked << n
              end
            end
          end
          (marked + gone).map(&:prefix).uniq.each { |prefix| decide(prefix) }
          [marked.size, gone.size]
        end
      end

      # Long-lived graceful restart's least preferred routes (RFC 9494
      # section 4.3): a ->(route) the decision asks, or nil.
      def llgr=(v) ; sync { @decision.llgr = v } ; end

      # How many routes from the peer at address are marked stale.
      def stale_size(address)
        sync { ribins_of(address).sum(&:stale_size) }
      end

      # The reason the route is marked stale, or nil.
      def stale(peer, prefix, path_id = nil)
        sync { @adj_in[peer]&.stale(prefix, path_id) }
      end

      # 1 for an IPv4 prefix, 2 for IPv6: the AFI, IANA's numbers.
      def self.afi_of(prefix)
        prefix.include?(':') ? IANA::AFI::IPv6 : IANA::AFI::IPv4
      end

      # Runs import and the decision again for every route, for example
      # after the import block or the resolver changed what it returns.
      def refresh
        sync do
          @imported.clear
          @adj_in.each_value do |ribin|
            ribin.each { |r| set_imported(r.prefix, r.peer, r.path_id, import(r)) }
          end
          (@loc_rib.prefixes | @imported.keys).flat_map { |prefix| decide(prefix) }
        end
      end

      # What gives each unicast route its RPKI state, RFC 6811: an object
      # answering `word(route)`, and `state(route)` and `invalid` for the
      # decision, or nil when origin validation is off
      # (bgp/daemon/rpki.rb). It is the decision's.
      def validator ; @decision.validator ; end
      def validator=(v) ; sync { @decision.validator = v } ; end

      # The decision's ineligible hook, a ->(route) answering a reason of
      # Decision::INELIGIBLE or nil: an SRv6 SID that cannot be used or
      # does not resolve (bgp/daemon/srv6.rb). It is the decision's.
      def ineligible=(v) ; sync { @decision.ineligible = v } ; end

      # RFC 6811 section 4: decides prefixes again after a VRP change
      # moved the state of their routes. Returns the Loc-RIB changes.
      def revalidate(prefixes)
        sync do
          prefixes.flat_map do |prefix|
            (@imported[prefix] || {}).each_value { |r| imported_changed(prefix, r.peer, r.path_id, r) }
            decide(prefix)
          end
        end
      end

      # The route's state as the views word it, 'valid', 'invalid' or
      # 'notfound', or nil when origin validation is off.
      def validation(route) ; validator&.word(route) ; end

      # Every imported route whose prefix the block chooses, copied.
      def imported_routes
        sync { @imported.select { |prefix, _| yield(prefix) }.flat_map { |_, by_peer| by_peer.values } }
      end

      # The imported routes to prefix that the decision chooses from.
      def candidates(prefix)
        sync { (@imported[Route.normalize(prefix)] || {}).values }
      end

      def best(prefix) ; sync { @loc_rib.best(prefix) } ; end
      def result(prefix) ; sync { @loc_rib.result(prefix) } ; end

      # Feeding from live sessions. The PeerFeed holds one worker thread and
      # is built on the first attach, so a table nobody attached to costs no
      # thread. See PeerFeed and PeerAdapter.
      #
      #   rib.attach(neighbor)
      #   neighbor.start
      #   rib.drain
      #   rib.best('10.0.0.0/8')
      def attach(neighbor, retain: nil) ; feed.attach(neighbor, retain: retain) ; end

      # Stops feeding from neighbor and removes the routes it sent.
      def detach(neighbor) ; feed.detach(neighbor) ; end

      # Waits for what the sessions have already sent to reach the table,
      # since the worker runs behind them. True, or false on timeout.
      def drain(timeout = PeerFeed::DEFAULT_TIMEOUT)
        @feed ? @feed.drain(timeout) : true
      end

      def feed ; sync { @feed ||= PeerFeed.new(self) } ; end

      # Us, as the source of the routes we originate. One object, so every
      # originated route shares a peer and withdraw(local_peer, prefix)
      # takes one back.
      def local_peer
        sync { @local_peer ||= LocalPeer.new(:local_as => local_as, :router_id => router_id) }
      end

      # Announces a prefix of our own. Returns the Loc-RIB changes, as
      # announce does, and withdraw(local_peer, prefix) removes it.
      #
      #   rib.originate('10.0.0.0/8')
      #   rib.originate('10.1.0.0/16', :origin => 2)
      #   rib.withdraw(rib.local_peer, '10.0.0.0/8')
      #
      # The attributes it builds are the ones RFC 4271 asks an originating
      # speaker for, and the AS_PATH is the interesting one. Section 5.1.2
      # wants an **empty** AS_PATH toward an internal peer, "one whose
      # length field contains the value zero", and toward an external peer
      # our own AS as "the only entry the path segment, and this path
      # segment will be the only segment". Both fall out of starting empty:
      # the export step leaves an internal peer's AS_PATH alone, and
      # prepending our AS onto an empty one gives exactly one segment with
      # exactly one AS in it.
      #
      # NEXT_HOP is a placeholder here, because the export step replaces it
      # with our address on each session (section 5.1.3). It is set at all
      # because NEXT_HOP is well known mandatory.
      #
      # origin: section 5.1.1 says "The ORIGIN attribute is generated by the
      # speaker that originates the associated routing information" and does
      # not say which value, so this is the caller's. 0 is IGP.
      #
      # path_attribute: used as it stands instead, for a script that wants
      # communities or a MED on what it originates. Nothing is added to it.
      def originate(prefix, origin: 0, path_attribute: nil, path_id: nil)
        pa = path_attribute || Path_attribute.new(Origin.new(origin), As_path.new,
                                                  Next_hop.new(router_id))
        announce(Route.new(prefix, pa, local_peer, :path_id => path_id))
      end

      # The Loc-RIB written out the way a router prints it. See Show: the
      # output is in the style of those commands and not a copy of them.
      #
      #   puts rib.show                        # IOS, show ip bgp
      #   puts rib.show(:junos)                # Junos, show route detail
      #   puts rib.show(:junos, '10.0.0.0/8')  # one prefix, and why paths lost
      #   puts rib.show(:iosxr)                # IOS-XR, show bgp
      #   puts rib.show(:iosxr, '10.0.0.0/8')  # one prefix, the detail form
      def show(style = :ios, prefix = nil)
        Show.new(self, :style => style).to_s(prefix)
      end

      # The same state as plain data, ready for JSON, with no formatting.
      # See View: this is what a console or a driver reads, where show is
      # for a person.
      #
      #   rib.view.routes               # one row per prefix, its best path
      #   rib.view.rib('10.0.0.0/8')    # every path to it, and why each lost
      #   rib.view.json(:status)        # as JSON text
      def view ; sync { @view ||= View.new(self) } ; end

      # Every prefix we originated, as the Loc-RIB knows them.
      def originated
        sync { @loc_rib.routes.select { |r| r.local? }.map(&:prefix) }
      end

      # Router mode: advertise the Loc-RIB to the peers this table is
      # attached to. Off until asked for, because a table that only listens
      # is the normal use and a router is the other one.
      #
      #   rib.attach(neighbor)   # receive from it
      #   rib.advertise          # and advertise to it
      #
      # Options go to Router.new: export, next_hops. Returns the Router,
      # the same one on a second call.
      def advertise(**options)
        r = sync { @router ||= Router.new(self, feed, **options) }
        r.start
      end

      # The Router, or nil when router mode was never turned on.
      def router ; sync { @router } ; end

      # `Router#resend`, run on the feed's worker thread so it cannot race
      # a Loc-RIB change being advertised, and waited for. Answers what it
      # sent, or nil when there is no Router or no session to address.
      def resend(address, prefixes, timeout = PeerFeed::DEFAULT_TIMEOUT)
        return nil unless router
        reply = Queue.new
        feed << [:resend, address.to_s, prefixes, reply]
        answer = reply.pop(:timeout => timeout)
        raise answer if answer.is_a?(Exception)
        answer || nil
      end

      # `Router#readvertise`, on the feed's worker, for one address family
      # of one peer's Adj-RIB-Out: a route refresh's answer. nil with no
      # Router or no session.
      def readvertise(address, afi, timeout = PeerFeed::DEFAULT_TIMEOUT)
        return nil unless router
        reply = Queue.new
        feed << [:readvertise, address.to_s, afi, reply]
        answer = reply.pop(:timeout => timeout)
        raise answer if answer.is_a?(Exception)
        answer || nil
      end

      # Put the Loc-RIB in a forwarding table and keep it there. Off until
      # asked for, like router mode, and for the same reason: a table that
      # only decides is the normal use.
      #
      #   rib.install(table: 100)                  # the local routing table
      #   rib.install(table: 100, netns: 'lab')    # one in a namespace
      #   rib.fib                                  # what it believes is in
      #   rib.uninstall                            # and take it out again
      #
      # table: is required and has no default, because a route in the main
      # routing table changes where this machine sends its own traffic.
      # Options go to Fib::IpRoute: proto, netns, dev, bin, runner. Pass
      # backend: instead to install somewhere that is not an iproute2
      # table at all. Returns the FibInstaller, the same one on a second
      # call.
      def install(backend: nil, **options)
        i = sync do
          @fib_installer ||=
            FibInstaller.new(self, feed,
                             :backend => backend || Fib::IpRoute.new(**options))
        end
        i.start
      end

      # The FibInstaller, or nil when nothing was installed.
      def fib_installer ; sync { @fib_installer } ; end

      # What the forwarding table is believed to hold, or nil when nothing
      # was installed.
      def fib ; sync { @fib_installer&.fib } ; end

      # Takes this table's routes back out of the forwarding table. Returns
      # the results of the commands, or nil when nothing was installed.
      def uninstall(timeout = PeerFeed::DEFAULT_TIMEOUT)
        i = sync { @fib_installer }
        i&.stop(timeout)
      end

      private

      # The table's lock, reentrant for the thread that holds it.
      #
      # Mutex is not reentrant, and a plain synchronize here deadlocks at
      # once: announce calls adj_rib_in, which takes the lock again on the
      # same thread. The listeners need it too, since decide runs them while
      # the lock is held and a listener may read or change the table.
      #
      # Mutex#owned? is core Ruby, so this needs no require. The monitor
      # library would do the same thing, but it is one more standard library
      # that could become a bundled gem, which is the trade this file's
      # neighbours make too (see Conventions in CLAUDE.md).
      def sync
        return yield if @lock.owned?
        @lock.synchronize { yield }
      end

      # The Adj-RIBs-In of the peer at address. One, but a peer that came
      # back with another BGP Identifier is a second Peer until the first
      # one's routes are flushed.
      def ribins_of(address)
        @adj_in.select { |peer, _| peer.address.to_s == address.to_s }.values
      end

      # RFC 4271 section 5.1.5: LOCAL_PREF received from an eBGP peer must be
      # ignored. With origin validation on, RFC 8097 section 2: "By
      # default, implementations MUST drop the origin validation state
      # extended community if received from an External BGP (EBGP) peer".
      # Then the import block, if any.
      def import(route)
        if route.peer.ebgp? && route.path_attribute.has?(Local_pref)
          pa = Path_attribute.new(route.path_attribute.encode(true), true)
          pa.delete(Local_pref)
          route = route.with_path_attribute(pa)
        end
        if validator && route.peer.ebgp? && Export.validation_state?(route.path_attribute)
          pa = Path_attribute.new(route.path_attribute.encode(true), true)
          Export.drop_validation_state(pa)
          route = route.with_path_attribute(pa)
        end
        @import ? @import.call(route) : route
      end

      def set_imported(prefix, peer, path_id, route)
        paths = (@imported[prefix] ||= {})
        if route
          paths[[peer, path_id]] = route
        else
          paths.delete([peer, path_id])
          @imported.delete(prefix) if paths.empty?
        end
        imported_changed(prefix, peer, path_id, route)
      end

      def imported_changed(prefix, peer, path_id, route)
        @import_listeners.each { |l| l.call(prefix, peer, path_id, route) }
      end

      def decide(prefix)
        change = @loc_rib.update(prefix, candidates(prefix))
        return [] unless change
        @listeners.each { |l| l.call(change) }
        [change]
      end
    end

    # Shortcut for Table.new.
    def self.new(**options)
      Table.new(**options)
    end

  end
end
