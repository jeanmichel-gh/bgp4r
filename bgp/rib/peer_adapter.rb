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

require 'bgp/rib/route'
require 'bgp/rib/llgr'
require 'bgp/rib/vpn_route'
require 'bgp/rib/evpn_path'

module BGP
  module Rib

    # Turns what one BGP::Neighbor receives into table operations.
    #
    # The adapter is a translator and nothing else: it holds no table and
    # touches no RIB. operations takes an Update and returns what to do with
    # it, so the whole translation can be tested without a session, a table
    # or a thread. PeerFeed is what applies the result.
    #
    #   adapter = PeerAdapter.new(neighbor, feed)
    #   adapter.operations(update)
    #   # => [[:withdraw, peer, '10.0.0.0/8', nil],
    #   #     [:announce, #<Route 192.168.1.0/24 ...>]]
    #
    # Four fields carry reachability and all four are read: the NLRI and
    # Withdrawn Routes fields of RFC 4271 section 4.3, which are IPv4
    # unicast, and the MP_REACH_NLRI and MP_UNREACH_NLRI attributes of RFC
    # 4760 sections 3 and 4, which name their own address family.
    #
    # Of the families bgp4r can parse, two go in a table: see MP_SAFIS.
    # An UPDATE carrying one of the others yields no operations and is
    # reported by unreachable?, so the gap says so rather than looking like
    # an UPDATE that carried nothing.
    class PeerAdapter

      # The SAFIs read out of MP_REACH_NLRI and MP_UNREACH_NLRI: the ones
      # whose NLRI is a bare prefix, IANA SAFI 1 unicast and 2 multicast.
      #
      # The other three bgp4r parses are left out because the prefix is not
      # the whole key. SAFI 4 carries a label with it (RFC 8277 section 2),
      # and SAFI 128 and 129 a Route Distinguisher (RFC 4364 section 4.2),
      # so two routes that differ only in their label or RD would collide:
      # BGP::Rib::Route keys on the prefix and the add-path Path Identifier
      # and has nowhere to put either. Carrying them needs a Route that
      # does, which is a change to the decision process and to every show
      # command, not a change here.
      MP_SAFIS = [IANA::SAFI::UNICAST, IANA::SAFI::MULTICAST].freeze

      # BGP-LS, RFC 9552 section 5.2: "All non-VPN link, node, and prefix
      # information SHALL be encoded using AFI 16388 / SAFI 71."
      #
      # **It does not go in the table, and that is
      # docs/design/bgp-ls-producer.md's option A.** A BGP-LS NLRI is not
      # a prefix, so `Route` has no key for it, for the reason MP_SAFIS
      # gives for a label or an RD. `BGP::Daemon::LinkStateTable` keeps
      # these routes instead, keyed by the NLRI's octets, with no
      # decision process. The translation lives here, beside the one for
      # the families that do go in the table, so one file says what an
      # UPDATE carries.
      LINK_STATE = [IANA::AFI::BGP_LS, IANA::SAFI::BGP_LS].freeze

      # What one UPDATE asks a BGP-LS table to do, withdrawals first, as
      # `operations` orders them:
      #
      #   [[:withdraw, link_state], [:announce, link_state, attribute]]
      #
      # attribute is the UPDATE's BGP-LS Attribute (RFC 9552 section
      # 5.3), or nil when it carried none; then Llgr.flags of the UPDATE. Any other family gives nothing.
      def self.link_state_operations(update)
        pa = update.path_attribute
        return [] unless pa
        ops = []
        each_link_state(pa, BGP::Mp_unreach) { |ls| ops << [:withdraw, ls] }
        attr = pa.has?(BGP::Link_state_attribute) ? pa[BGP::Link_state_attribute] : nil
        flags = Llgr.flags(pa)
        each_link_state(pa, BGP::Mp_reach) { |ls| ops << [:announce, ls, attr, flags] }
        ops
      end

      def self.each_link_state(pa, klass)
        return unless pa.has?(klass)
        mp = pa[klass]
        return unless [mp.afi, mp.safi] == LINK_STATE
        Array(mp.nlris).each { |ls| yield ls if ls.is_a?(BGP::Link_state) }
      end
      private_class_method :each_link_state

      # VPN-IPv4, RFC 4364 section 4.3.4: "If the Address Family Identifier
      # (AFI) field is set to 1, and the Subsequent Address Family
      # Identifier (SAFI) field is set to 128, the NLRI is an MPLS-labeled
      # VPN-IPv4 address."
      #
      # **It does not go in the table either**, for the reason MP_SAFIS
      # gives: the key is an RD and a prefix. `BGP::Rib::VpnTable` keeps
      # these routes, docs/design/l3vpn-pe.md's decision 1, option A.
      VPN = [IANA::AFI::IPv4, IANA::SAFI::MPLS_VPN_UNICAST].freeze

      # VPN-IPv6, RFC 4659 section 3.2: "AFI: 2; for IPv6", "SAFI: 128;
      # for MPLS labeled VPN-IPv6". The same table keeps both: an RD and a
      # prefix, which says its family. The spec's pull request 5.
      VPN6 = [IANA::AFI::IPv6, IANA::SAFI::MPLS_VPN_UNICAST].freeze

      VPN_FAMILIES = [VPN, VPN6].freeze

      # What one UPDATE asks a VPN table to do, withdrawals first, as
      # `operations` orders them:
      #
      #   [[:withdraw, rd, prefix, path_id],
      #    [:announce, VpnRoute]]
      #
      # rd is the Route Distinguisher as text, "65000:1". A withdrawal's
      # label field is RFC 8277 section 2.4's Compatibility field, which
      # "MUST be ignored" on receipt, so it is. peer is the Rib::Peer the
      # session's OPEN names. families: the VPN families to read, of
      # VPN_FAMILIES; the session's negotiated ones. Any other family
      # gives nothing.
      def self.vpn_operations(update, peer, families: VPN_FAMILIES)
        pa = update.path_attribute
        return [] unless pa
        ops = []
        each_vpn(pa, BGP::Mp_unreach, families) { |h| ops << [:withdraw, rd_text(h[:rd]), h[:prefix], h[:path_id]] }
        # RFC 7606 section 2, treat-as-withdraw: the routes are withdrawn
        # as though the UPDATE had listed them in MP_UNREACH_NLRI. RFC 9252
        # section 7 sends a malformed SRv6 Service TLV here.
        taw = pa.action == :treat_as_withdraw
        each_vpn(pa, BGP::Mp_reach, families) do |h|
          next ops << [:withdraw, rd_text(h[:rd]), h[:prefix], h[:path_id]] if taw
          labels = h.key?(:labels) ? Array(h[:labels]) : Array(h[:label])
          route = Route.new(h[:prefix], pa, peer, :path_id => h[:path_id])
          ops << [:announce, VpnRoute.new(rd_text(h[:rd]), labels, route)]
        end
        ops
      end

      # L2VPN EVPN, RFC 7432 section 7: "AFI of 25 (L2VPN) and SAFI of 70
      # (EVPN)". **Not in the table either**: an EVPN route has no prefix.
      # `BGP::Rib::EvpnTable` keeps types 2 and 3, docs/design/evpn.md's
      # decision 1.
      EVPN = [IANA::AFI::L2VPN, IANA::SAFI::EVPN].freeze

      # The route types the EVPN table keeps: MAC/IP Advertisement and
      # Inclusive Multicast Ethernet Tag, the two RFC 8365 section 7.1
      # needs for an NVE whose hosts are single-homed.
      EVPN_KEPT = [2, 3].freeze

      # What one UPDATE asks the EVPN table to do, withdrawals first:
      #
      #   [[:withdraw, key],
      #    [:announce, EvpnRoute],
      #    [:other, route_type]]
      #
      # key is EvpnRoute#key, RD and the RFC 7432 key fields and the Path
      # Identifier. :other is a route of a type the table does not keep,
      # announced, so it can be counted. Type 254, the Unreachability
      # route, is UnreachTable's and gives nothing here.
      def self.evpn_operations(update, peer)
        pa = update.path_attribute
        return [] unless pa
        ops = []
        each_evpn(pa, BGP::Mp_unreach) do |n, type|
          ops << [:withdraw, [*EvpnRoute.key_of(n), n.path_id]] if EVPN_KEPT.include?(type)
        end
        each_evpn(pa, BGP::Mp_reach) do |n, type|
          if EVPN_KEPT.include?(type)
            key = EvpnRoute.key_of(n)
            ops << [:announce, EvpnRoute.new(n, EvpnPath.new(key.join(' '), pa, peer, :path_id => n.path_id))]
          else
            ops << [:other, type]
          end
        end
        ops
      end

      def self.each_evpn(pa, klass)
        return unless pa.has?(klass)
        mp = pa[klass]
        return unless [mp.afi, mp.safi] == EVPN
        Array(mp.nlris).each do |n|
          next unless n.is_a?(BGP::Evpn)
          next if n.route.is_a?(BGP::Evpn::Ip_prefix_unreachability)
          yield n, n.route.type
        end
      end
      private_class_method :each_evpn

      # [65000, 1] or ["10.255.0.3", 7], RFC 4364 section 4.2's
      # Administrator and Assigned Number, as "65000:1".
      def self.rd_text(rd)
        Array(rd).join(':')
      end

      def self.each_vpn(pa, klass, families)
        return unless pa.has?(klass)
        mp = pa[klass]
        return unless families.include?([mp.afi, mp.safi])
        Array(mp.nlris).each do |n|
          h = n.to_hash
          yield h if h[:rd] && h[:prefix]
        end
      end
      private_class_method :each_vpn

      attr_reader :neighbor, :sink

      # neighbor: a BGP::Neighbor.
      # sink: anything answering << with one work item, normally a PeerFeed.
      # retain, when given, answers the families to keep when the session
      # ends, which go with :peer_down (Table#peer_down's keep).
      def initialize(neighbor, sink, retain: nil)
        @neighbor = neighbor
        @sink = sink
        @retain = retain
        @kept = []
        @downed = false
        @peer = nil
        @lock = Mutex.new
        neighbor.add_observer(self)
        neighbor.on_state_change { |now, was| state_change(now, was) }
      end

      # The observer callback BGP::Neighbor calls for every message it
      # receives. Anything that is not an UPDATE is ignored here: the peer's
      # OPEN is read through the neighbor's own readers instead, because
      # notify_observers is not the only path an OPEN takes.
      #
      # This runs on the neighbor's event dispatch thread, which also runs
      # the session, so it does the least it can: translate, hand the result
      # to the sink, return. The decision process runs on the sink's thread.
      def update(msg)
        return unless msg.is_a?(BGP::Update)
        ops = operations(msg)
        # The peer rides along so the feed can say per peer how much of
        # what that session sent is still waiting (PeerFeed#unapplied).
        # It is the Neighbor's own, which is what a console names a
        # session by; apply reads only the first two elements.
        @sink << [:ops, ops, @neighbor] unless ops.empty?
      end

      # The Peer this session learned from its peer's OPEN, or nil before one
      # arrived. Built once per session and dropped when the session goes
      # down, since the peer may come back with another BGP Identifier.
      def peer
        @lock.synchronize { @peer ||= build_peer }
      end

      # What one UPDATE asks the table to do, in the order to apply it.
      #
      # Withdrawals come before announcements. Nothing in RFC 4271 that I
      # could check says a receiver must take them in that order, so this is
      # bgp4r's choice, and it is the safe one: a prefix in both fields ends
      # up announced rather than withdrawn, which matches what the sender of
      # such an UPDATE can only have meant. Two announcements of one prefix
      # need no ordering rule, because the second implicitly withdraws the
      # first (RFC 4271 section 3.1) and AdjRibIn#announce already does that.
      # Both withdrawal fields come before both announcement fields, for the
      # reason above. An UPDATE may carry the section 4.3 fields and the MP
      # attributes at once, and they are different address families, so the
      # order between the two withdrawal fields cannot matter.
      def operations(update, peer = self.peer)
        return [] unless peer
        ops = []
        each_prefix(update.withdrawn) do |prefix, path_id|
          ops << [:withdraw, peer, prefix, path_id]
        end
        each_mp_prefix(update, BGP::Mp_unreach) do |prefix, path_id|
          ops << [:withdraw, peer, prefix, path_id]
        end
        each_prefix(update.nlri) do |prefix, path_id|
          ops << announce(prefix, path_id, update, peer)
        end
        each_mp_prefix(update, BGP::Mp_reach) do |prefix, path_id|
          ops << announce(prefix, path_id, update, peer)
        end
        ops
      end

      # True when this UPDATE carries reachability in an address family that
      # does not go in a table, which means an MP_REACH_NLRI or
      # MP_UNREACH_NLRI whose SAFI is not in MP_SAFIS. operations returns
      # nothing for it; this is how a caller can tell that apart from an
      # UPDATE that genuinely carried nothing, such as the End-of-RIB marker
      # of RFC 4724 section 2.
      def unreachable?(update)
        [BGP::Mp_reach, BGP::Mp_unreach].any? do |klass|
          mp = mp_attribute(update, klass)
          mp and !MP_SAFIS.include?(mp.safi)
        end
      end

      # The AFI and SAFI pairs this UPDATE carried that are not read, as
      # [afi, safi], for a caller that wants to log what it is missing.
      def unread_families(update)
        [BGP::Mp_reach, BGP::Mp_unreach].filter_map do |klass|
          mp = mp_attribute(update, klass)
          [mp.afi, mp.safi] if mp and !MP_SAFIS.include?(mp.safi)
        end.uniq
      end

      # RFC 4271 section 6: closing a BGP connection means "the associated
      # Adj-RIB-In has been cleared", and section 8.2.2 "deletes all routes
      # associated with this connection", so the routes a peer sent are no
      # longer available once the session is not Established. Asks the sink to
      # remove them and forgets the Peer, so the next session builds a new
      # one from the next OPEN.
      def state_change(now, was)
        return if now == was
        return unless was == :Established
        gone = @lock.synchronize do
          p = @peer
          @peer = nil
          p
        end
        return unless gone
        @kept = @retain ? @retain.call : []
        @downed = true
        @sink << (@kept.empty? ? [:peer_down, gone] : [:peer_down, gone, @kept])
      end

      # True once state_change has sent this session's :peer_down. A
      # second one would find what the first kept, now stale, and delete
      # it as a consecutive restart.
      def downed? ; @downed ; end

      # Stops feeding: the neighbor no longer reports to this adapter.
      def detach
        @neighbor.delete_observer(self)
        self
      end

      def to_s ; "feed from #{@peer || @neighbor.remote_addr}" ; end

      private

      # The peer's OPEN names it (RFC 4271 section 4.2). Before one arrives
      # there is no remote AS and no BGP Identifier, so there is no Peer to
      # build: an UPDATE cannot precede the OPEN on a real session, and on a
      # hand fed one the caller gets nothing rather than a made up peer.
      def build_peer
        as, id = @neighbor.rmt_as, @neighbor.rmt_bgp_id
        return nil unless as and id
        Peer.new(:address => @neighbor.remote_addr, :remote_as => as,
                 :router_id => id, :local_as => @neighbor.my_as)
      end

      def present?(field)
        field && !field.nlris.nil? && !field.nlris.empty?
      end

      # Yields each prefix of an Nlri or Withdrawn field as a String and its
      # add-path Path Identifier (RFC 7911 section 3), which is nil unless
      # the session negotiated add-path and the field carried one.
      def each_prefix(field)
        return unless present?(field)
        field.nlris.each { |p| yield p.to_hash[:prefix], p.path_id }
      end

      def announce(prefix, path_id, update, peer)
        [:announce, Route.new(prefix, update.path_attribute, peer, :path_id => path_id)]
      end

      # The MP_REACH_NLRI or MP_UNREACH_NLRI attribute of this UPDATE, or nil.
      def mp_attribute(update, klass)
        pa = update.path_attribute
        return nil unless pa and pa.has?(klass)
        pa[klass]
      end

      # Yields each prefix of one MP attribute, when its SAFI is one that
      # goes in a table. The Path Identifier is in the hash rather than on
      # the object for a prefix built from a hash, so read it from there,
      # the way each_prefix reads the prefix itself.
      def each_mp_prefix(update, klass)
        mp = mp_attribute(update, klass)
        return unless mp and MP_SAFIS.include?(mp.safi)
        nlris = mp.nlris
        return unless nlris
        Array(nlris).each do |p|
          h = p.to_hash
          yield h[:prefix], h[:path_id]
        end
      end
    end

  end
end
