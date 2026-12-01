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

require 'bgp/rib/loc_rib'
require 'bgp/rib/srv6_service'

module BGP
  module Rib

    # The FIB side of the table: the Loc-RIB's best route per prefix, as a
    # forwarding table holds it.
    #
    # Pure, like Export, UpdateBuilder and Mrai. It reads Loc-RIB changes
    # and returns operations, and it records what it believes is installed
    # the way AdjRibOut records what was sent. Nothing in this class
    # touches a kernel. Fib::IpRoute turns one operation into an iproute2
    # command, and running it is the only impure part of the FIB side.
    #
    # Two things it deliberately does not do.
    #
    # It does not resolve a next hop. A real router resolves the BGP next
    # hop recursively against its IGP, and bgp4r has no IGP, so the next
    # hop goes to the kernel as it arrived and the kernel decides whether
    # it can reach it. A reader who expects recursive resolution will not
    # find it here, which is why this says so rather than leaving it to be
    # discovered.
    #
    # It holds one route per prefix and no multipath. The Loc-RIB has one
    # best route per prefix (RFC 4271 section 9.1.2), so that is what
    # there is to install; ECMP would mean reading the whole candidate set
    # and is its own piece of work.
    class Fib

      # What to do about one prefix. :install covers both a prefix the FIB
      # does not have and one whose next hop changed, because the command
      # for either is the same and is idempotent.
      #
      # sid, for a route carrying a usable SRv6 L3 Service TLV (RFC 9252
      # sections 5.3 and 5.4): the packet goes to that SID, encapsulated,
      # and not to the next hop. docs/design/srv6-services.md, pull
      # request 5.
      Op = Struct.new(:action, :prefix, :next_hop, :sid) do
        def install? ; action == :install ; end
        def remove? ; action == :remove ; end
        def to_s
          return "remove #{prefix}" unless install?
          sid ? "install #{prefix} to SID #{sid}" : "install #{prefix} via #{next_hop}"
        end
      end

      def initialize
        @installed = {}
        @sids = {}     # prefix => the SRv6 SID it was installed toward
        @skipped = {}
      end

      # The operation one Loc-RIB change calls for, or nil when the FIB
      # already agrees with it.
      #
      # This records nothing. The installed table is written by commit,
      # once the command has actually run, because a planner that recorded
      # its own intent would claim a route the kernel refused. That is the
      # bug part 8 of RIB phase 3 nearly shipped in Mrai, and the fix
      # there was the same: one place that writes, reached after the work.
      def plan(change)
        prefix = change.prefix
        route = change.new
        return removal(prefix) if route.nil?
        if route.local?
          # A route we originated is not ours to install. Its NEXT_HOP is
          # the router ID, a placeholder the export step replaces on each
          # session (RFC 4271 section 5.1.3), so "via" it is either refused
          # by the kernel or points nowhere useful. What forwards to a
          # prefix we originate is the kernel's own route for it: the
          # connected route of an interface address, or a static one. So
          # it is skipped, and a learned route installed before it came out.
          note_skip(prefix, :originated)
          return removal(prefix)
        end
        next_hop = route.next_hop
        if next_hop.nil? or next_hop.to_s.empty?
          # A route the Loc-RIB can no longer describe is not a route to
          # keep forwarding on, so an installed one comes out.
          #
          # A live table never gets here. Decision#eligible answers
          # :next_hop_unreachable for a route whose next hop is nil, and
          # that is in Decision::INELIGIBLE, so such a route never becomes
          # a best route and there is no change to plan. This stays because
          # plan is public and pure: anyone may hand it a change, and the
          # alternative is writing "via" with nothing after it.
          note_skip(prefix, :no_next_hop)
          return removal(prefix)
        end
        # A prefix that can be installed is no longer skipped, or a route
        # we stopped originating would go on reading :originated beside
        # the learned route that replaced it.
        @skipped.delete(prefix)
        # A global route over SRv6: its SID, when the L3 Service TLV is
        # usable. No label field, so a transposed SID is not (section 7),
        # and the decision has set such a route aside already.
        s = Srv6Service.of(route.path_attribute, [])
        sid = s && s.ok? ? s.sid : nil
        return nil if current?(prefix, next_hop) && @sids[prefix] == sid
        Op.new(:install, prefix, next_hop.to_s, sid)
      end

      # Records what an operation did, after it did it. Answers what
      # changed, the way AdjRibOut#advertise does: :new, :changed, :same
      # for an install, and the next hop removed or nil for a removal.
      def commit(op)
        return nil if op.nil?
        if op.remove?
          @sids.delete(op.prefix)
          @installed.delete(op.prefix)
        else
          was = @installed[op.prefix]
          op.sid ? @sids[op.prefix] = op.sid : @sids.delete(op.prefix)
          @installed[op.prefix] = op.next_hop
          was.nil? ? :new : (was == op.next_hop ? :same : :changed)
        end
      end

      # The next hop installed for a prefix, or nil.
      def [](prefix) ; @installed[prefix] ; end

      # The SRv6 SID prefix was installed toward, or nil.
      def sid(prefix) ; @sids[prefix] ; end

      def current?(prefix, next_hop)
        @installed.key?(prefix) && @installed[prefix] == next_hop.to_s
      end

      def prefixes ; @installed.keys ; end
      def size ; @installed.size ; end
      def empty? ; @installed.empty? ; end

      def each
        return enum_for(:each) unless block_given?
        @installed.each { |prefix, next_hop| yield prefix, next_hop }
      end

      # Forgets everything, for a FIB whose table was emptied underneath
      # it. It removes nothing by itself.
      def flush ; @installed.clear ; @sids.clear ; self ; end

      # Why a prefix was not installed, keyed by prefix. A route that
      # silently never reached the forwarding table is the hardest kind of
      # bug to see from outside, which is why Router#skipped exists too.
      def skipped ; @skipped.dup ; end

      # Records that prefix was not installed, and why: a route another
      # program holds (FibInstaller#apply). What was installed for it is
      # not ours any more, since the kernel holds the other one.
      def skip(prefix, reason)
        @installed.delete(prefix)
        @sids.delete(prefix)
        note_skip(prefix, reason)
        self
      end
      def clear_skipped ; @skipped.clear ; self ; end

      def to_s
        "FIB: #{size} route#{'s' unless size == 1}"
      end

      private

      def removal(prefix)
        return nil unless @installed.key?(prefix)
        Op.new(:remove, prefix, nil)
      end

      def note_skip(prefix, reason)
        @skipped[prefix] = reason
      end

    end
  end
end

require 'bgp/rib/ip_route'
