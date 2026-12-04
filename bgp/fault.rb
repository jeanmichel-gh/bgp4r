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

require 'bgp/path_attributes/attributes'
require 'bgp/path_attributes/validation'
require 'bgp/messages/route_refresh'
require 'bgp/rtr'
require 'bgp/bmp'

module BGP

  # Helpers that build the attribute shapes covered by RFC 7606, so a
  # conformance test can send each one and check the receiver's reply
  # against the RFC. Each helper takes an attribute and returns an
  # Attr::Raw with the field changed. Encoding is unchanged, so the
  # attribute goes out exactly as built.
  module Fault

    include ATTR

    # The catalog of RFC 7606 cases. Each entry is [name, description,
    # expected RFC 7606 action, UPDATE error subcode (RFC 4271 section
    # 6.3), RFC section, a block that builds the faulty form], and
    # :ibgp after them for a case whose action holds only on an internal
    # session. The block returns one attribute, or a Path_attribute when
    # the fault needs more than one. Fault.wire gives the octets either
    # way. A conformance test sends each and checks the reply.
    CATALOG = [
      [:origin_length,     'ORIGIN length not 1',            :treat_as_withdraw, 5, '7606 7.1',
        -> { Fault.truncate(Origin.new(0)) }],
      [:origin_value,      'ORIGIN value undefined',         :treat_as_withdraw, 6, '7606 7.1',
        -> { Fault.value(Origin.new(0), "\x03") }],
      [:origin_flags,      'ORIGIN flags conflict',          :treat_as_withdraw, 4, '7606 3 (c)',
        -> { Fault.flags(Origin.new(0), ATTR::OPTIONAL_TRANSITIVE) }],
      [:next_hop_length,   'NEXT_HOP length not 4',          :treat_as_withdraw, 5, '7606 7.3',
        -> { Fault.truncate(Next_hop.new('10.0.0.1'), 3) }],
      [:med_length,        'MULTI_EXIT_DISC length not 4',   :treat_as_withdraw, 5, '7606 7.4',
        -> { Fault.pad(Multi_exit_disc.new(10)) }],
      [:as_path_segment,   'AS_PATH segment overruns',       :treat_as_withdraw, 11, '7606 7.2',
        -> { Fault.truncate(As_path.new(100, 200), 3) }],
      [:atomic_length,     'ATOMIC_AGGREGATE length not 0',  :attribute_discard, 5, '7606 7.6',
        -> { Fault.pad(Atomic_aggregate.new) }],
      [:aggregator_length, 'AGGREGATOR length wrong',        :attribute_discard, 5, '7606 7.7',
        -> { Fault.truncate(Aggregator.new('10.0.0.1', 100), 5) }],
      [:community_length,  'COMMUNITIES length not /4',      :treat_as_withdraw, 5, '7606 7.8',
        -> { Fault.pad(Communities.new('100:1')) }],
      # The two route reflection attributes. RFC 7606 sections 7.9 and
      # 7.10 make a wrong length malformed only from an internal peer:
      # "If the ORIGINATOR_ID attribute is received from an external
      # neighbor, it SHALL be discarded using the approach of 'attribute
      # discard'", whatever its length, and the same for CLUSTER_LIST. So
      # these two are sent on an internal session, which the trailing
      # :ibgp says, and their action is the internal one.
      [:originator_id_length, 'ORIGINATOR_ID length not 4', :treat_as_withdraw, 5, '7606 7.9',
        -> { Fault.pad(Originator_id.new('10.0.0.9')) }, :ibgp],
      [:cluster_list_length, 'CLUSTER_LIST length not /4',   :treat_as_withdraw, 5, '7606 7.10',
        -> { Fault.pad(Cluster_list.new('10.0.0.9')) }, :ibgp],
      [:unknown_wellknown, 'unrecognized well-known type',   :session_reset,     2, '4271 6.3',
        -> { Attr::Raw.new(ATTR::WELL_KNOWN_MANDATORY, 240, "\x00".b) }],
      [:attr_overrun,      'length past the attribute list', :treat_as_withdraw, 1, '7606 4',
        -> { Fault.length(Origin.new(0), 20) }],
      [:duplicate_attr,    'attribute sent twice',           :attribute_discard, 1, '7606 3 (g)',
        -> { Fault.duplicate(Origin.new(0)) }],
      [:duplicate_mp_reach, 'MP_REACH_NLRI sent twice',      :session_reset,     1, '7606 3 (g)',
        -> { Fault.duplicate(Mp_reach.new(:afi => 2, :safi => 1,
                                          :nexthop => '2001:db8::1', :nlris => ['2001:db8:1::/48'])) }],
      # Attributes that carry their own TLVs. The framing rules are the
      # part a receiver gets wrong, so each case cuts the nesting at a
      # different level.
      [:prefix_sid_tlv,    'Prefix-SID TLV overruns',        :attribute_discard, 5, '8669 6',
        -> { Fault.value(Prefix_sid.new(Prefix_sid::Label_index.new(100)), '01ffff00') }],
      [:prefix_sid_label_index, 'Label-Index TLV length not 7', :attribute_discard, 5, '8669 3.1',
        -> { Fault.value(Prefix_sid.new(Prefix_sid::Label_index.new(100)),
                         '010006' + '000000000064') }],
      [:pmsi_length,       'PMSI_TUNNEL shorter than 5',     :treat_as_withdraw, 5, '6514 5',
        -> { Fault.truncate(Pmsi_tunnel.new(:ingress_replication, '10.0.0.1'), 4) }],
      [:tunnel_encap_tlv,  'tunnel TLV overruns',            :treat_as_withdraw, 5, '9012 13',
        -> { Fault.value(Tunnel_encap.new(:tunnel_type => :vxlan,
                                          :egress_endpoint => '10.0.0.1'), '0008ffff') }],
      [:tunnel_encap_sub_tlv, 'sub-TLV overruns its TLV',    :treat_as_withdraw, 5, '9012 13',
        -> { Tunnel_encap.new(Tunnel_encap::Tunnel.new(:vxlan,
               Tunnel_encap::Egress_endpoint.new('10.0.0.1')).length!(4)) }],
    ].freeze

    # The Unreachability Information cases of
    # draft-tantsura-idr-unreachability-safi-06 section 5 and
    # draft-tantsura-bess-evpn-unreachability-02 section 4.11, in
    # CATALOG's shape, with the draft and section where CATALOG has its
    # RFC section.
    #
    # **A list of their own, for now.** lab/fault_matrix.rb sends every
    # CATALOG case to FRR and GoBGP and checks each against a measured
    # table. Neither router has been measured on SAFI 81 yet; FRR has it
    # on master only. These join CATALOG once the lab measures them
    # (docs/design/unreachability.md, pull request 5). `build` and `wire`
    # take their names already.
    UNREACHABILITY = [
      [:unreach_nlri_length, 'NLRI Length past the attribute',  :session_reset, 9, 'draft-tantsura-idr-unreachability-safi-06 section 5.1',
        -> { Fault.unreach_reach(Fault.unreach_nlri.tap { |u| u.declared_len = 200 }) }],
      [:unreach_prefix_length, 'IPv4 Prefix Length 33',         :session_reset, 9, 'draft-tantsura-idr-unreachability-safi-06 section 5.1',
        -> { Fault.unreach_reach(Unreachability.new(:afi => 1, :mlen => 33, :value => 'c000020000',
                                   :reporters => [Fault.unreach_reporter])) }],
      [:unreach_no_reporter, 'announcement with no Reporter TLV', :treat_as_withdraw, 9, 'draft-tantsura-idr-unreachability-safi-06 section 5.2',
        -> { Fault.unreach_reach(Unreachability.new('192.0.2.0/24')) }],
      [:unreach_reporter_in_withdrawal, 'withdrawal with a Reporter TLV', :treat_as_withdraw, 9, 'draft-tantsura-idr-unreachability-safi-06 section 5.2',
        -> { Mp_unreach.new(:afi => 1, :safi => IANA::SAFI::UNREACHABILITY_INFORMATION,
                            :nlris => [Fault.unreach_nlri]) }],
      [:unreach_reporter_short, 'the one Reporter TLV is 7 octets', :treat_as_withdraw, 9, 'draft-tantsura-idr-unreachability-safi-06 section 5.3',
        -> { Fault.unreach_reach(Unreachability.new('192.0.2.0/24',
               Unreachability::Tlv::Unknown.new(1, ['c633640100fde9'].pack('H*')))) }],
      # draft-tantsura-bess-evpn-unreachability-02, route type 254
      # (provisional), from its Appendix A Example 1.
      [:evpn_unreach_address_family, 'EVPN Address Family 3', :session_reset, 9,
        'draft-tantsura-bess-evpn-unreachability-02 section 4.11.1',
        -> { Fault.evpn_unreach_reach(Evpn::Unknown.new(254,
               Fault.evpn_unreach_route.encode.tap { |s| s.setbyte(22, 3) })) }],
      [:evpn_unreach_label, 'EVPN MPLS Label not zero', :treat_as_withdraw, 9,
        'draft-tantsura-bess-evpn-unreachability-02 section 4.11.2',
        -> { Fault.evpn_unreach_reach(Evpn::Ip_prefix_unreachability.new(
               Fault.evpn_unreach_route.to_hash.tap { |h|
                 h[:ip_prefix_unreachability][:mpls_label] = 16 })) }],
      [:evpn_unreach_no_reporter, 'EVPN announcement with no Reporter TLV', :treat_as_withdraw, 9,
        'draft-tantsura-bess-evpn-unreachability-02 section 4.11.2',
        -> { Fault.evpn_unreach_reach(Evpn::Ip_prefix_unreachability.new(
               Fault.evpn_unreach_route.to_hash.tap { |h|
                 h[:ip_prefix_unreachability].delete(:reporters) })) }],
    ].freeze

    # The ROUTE-REFRESH cases of RFC 2918 and RFC 7313,
    # docs/design/bgp-operations.md section 2. **Whole messages, not
    # attributes**, so a list of their own: each entry is [name,
    # description, what the RFC expects of the receiver, RFC section, a
    # block taking afi and safi that returns the messages' octets], and
    # :gr after them for a case that holds only once the receiver has
    # the peer's Graceful Restart capability. Expected is :ignore (the
    # RFC's "shall ignore" or "MUST ignore"), :may_ignore (the RFC's
    # "MAY ignore") or :notification (7/1, RFC 7313 section 5).
    # `Fault.refresh` gives the octets.
    REFRESH = [
      # RFC 2918 section 4: a family "that the speaker didn't advertise to
      # the peer [...] the speaker shall ignore". The family is the
      # caller's to pick, one the receiver did not advertise; afi and
      # safi are sent as given.
      [:refresh_unadvertised_family, 'a refresh for a family the receiver did not advertise', :ignore, '2918 4',
        ->(afi, safi) { [Route_refresh.new(afi, safi).encode] }],
      # RFC 7313 section 5: "other than 0, 1, or 2, it MUST ignore the
      # received ROUTE-REFRESH message. It SHOULD log an error". 3 is the
      # first unassigned value and 255 the Reserved one.
      [:refresh_subtype_unknown, 'subtype 3, then 255', :ignore, '7313 5',
        ->(afi, safi) { [Route_refresh.new(afi, safi, 3).encode, Route_refresh.new(afi, safi, 255).encode] }],
      # RFC 7313 section 5: a BoRR or EoRR whose length after the header
      # is not 4 gets NOTIFICATION 7/1, "The Data field [...] MUST
      # contain the complete ROUTE-REFRESH message". It holds only when
      # the receiver has the sender's capability 70.
      [:refresh_borr_length, 'a BoRR one octet long', :notification, '7313 5',
        ->(afi, safi) { [Fault.message_length(Route_refresh.new(afi, safi, :borr).encode, +1)] }],
      [:refresh_eorr_length, 'an EoRR one octet short', :notification, '7313 5',
        ->(afi, safi) { [Fault.message_length(Route_refresh.new(afi, safi, :eorr).encode, -1)] }],
      # RFC 7313 section 4: "A BGP speaker MAY ignore any EoRR message
      # received without a prior receipt of an associated BoRR message."
      [:refresh_eorr_without_borr, 'an EoRR with no BoRR before it', :may_ignore, '7313 4',
        ->(afi, safi) { [Route_refresh.new(afi, safi, :eorr).encode] }],
      # RFC 7313 section 4: "A BGP speaker that has received the Graceful
      # Restart Capability from its neighbor MUST ignore any BoRRs for an
      # <AFI, SAFI> from the neighbor before the speaker receives the EoR
      # for the given <AFI, SAFI>". The sender has to have advertised GR
      # and sent no End-of-RIB yet, which is the caller's to arrange.
      [:refresh_borr_before_eor, 'a BoRR before the End-of-RIB, GR advertised', :ignore, '7313 4',
        ->(afi, safi) { [Route_refresh.new(afi, safi, :borr).encode] }, :gr],
    ].freeze

    # RFC 8538's Hard Reset, a Cease with subcode 9 (section 3.1), sent
    # malformed: [name, what is sent, expected, section, a block that
    # returns the messages' octets, :n]. Expected is :flush, RFC 8538
    # section 3.2: a Hard Reset whose inner code cannot be read still
    # ends the session as RFC 4271 does, routes and all. :n says the
    # case holds once the N bit is exchanged, as REFRESH's :gr; without
    # N any Cease flushes. `Fault.gr` gives the octets.
    GR = [
      # Section 3.1: the data is the inner code and subcode, "followed by
      # the data". With none there is nothing to read.
      [:hard_reset_empty, 'Cease 6/9 with no data', :flush, '8538 3.2',
        -> { [Notification.new(6, 9).encode] }, :n],
      # An inner code RFC 4271 does not define.
      [:hard_reset_unknown_inner, 'Cease 6/9 wrapping 99/99', :flush, '8538 3.2',
        -> { [Notification.new(6, 9, [99, 99].pack('CC')).encode] }, :n],
    ].freeze

    # RTR, RFC 8210: what a cache sends a router that the router has to
    # refuse. [name, what is sent, the Error Code section 12 has the
    # router answer with, RFC section, a block taking the session's
    # Session ID that returns the PDUs' octets]. Every code here is
    # fatal, so the router drops the session too. A case is sent once
    # version 1 is negotiated. `Fault.rtr` gives the octets.
    #
    # Withdrawing what was never announced, and announcing twice, are
    # whole exchanges, a Cache Response to an End of Data, so the router
    # reads them as one answer.
    RTR = [
      # Section 12, code 5: "The PDU Type is not known by the receiver".
      [:rtr_unknown_pdu, 'PDU type 99', 5, '8210 12',
        ->(_sid) { [Rtr::Unknown.new(99).encode] }],
      # Section 7: a version "neither 0 nor 1". Sent after version 1 is
      # agreed, so it is also "a PDU for a different Protocol Version once
      # the above negotiation completes", which section 7 has answered
      # with code 8. FRR 10.7.1 answers 8 (docs/rpki.md).
      [:rtr_bad_version, 'a Cache Response in version 9', 8, '8210 7, 12',
        ->(sid) { [Rtr::Cache_response.new(sid).tap { |p| p.version = 9 }.encode] }],
      # Section 7: "If either party receives a PDU for a different
      # Protocol Version once the above negotiation completes, that party
      # MUST drop the session"; code 8.
      [:rtr_unexpected_version, 'a Cache Response in version 0, after 1 was negotiated', 8, '8210 7, 12',
        ->(sid) { [Rtr::Cache_response.new(sid).tap { |p| p.version = 0 }.encode] }],
      # Section 12, code 6: "Flag=0, but a matching record [...] does not
      # exist in the receiver's database".
      [:rtr_withdraw_unknown, 'a withdrawal of a VRP never announced', 6, '8210 12',
        ->(sid) { Fault.rtr_answer(sid, Rtr::Ipv4_prefix.new('192.0.2.0/24', 24, 64_999, false)) }],
      # Section 5.6: "Should the router client receive an IPvX PDU with a
      # {Prefix, Len, Max-Len, ASN} identical to one it already has
      # active, it SHOULD raise a Duplicate Announcement Received error";
      # code 7.
      [:rtr_duplicate_announce, 'the same VRP announced twice', 7, '8210 5.6, 12',
        ->(sid) { v = Rtr::Ipv4_prefix.new('192.0.2.0/24', 24, 64_999) ; Fault.rtr_answer(sid, v, v) }],
      # Section 12, code 0: "corrupt in a manner not specified by another
      # error code". An IPv4 Prefix whose Length says 24, with 4 octets
      # more than section 5.6's 20.
      [:rtr_corrupt_length, 'an IPv4 Prefix 4 octets longer than its 20', 0, '8210 5.6, 12',
        ->(sid) { Fault.rtr_answer(sid, Fault.rtr_length(Rtr::Ipv4_prefix.new('192.0.2.0/24', 24, 64_999).encode, 4)) }],
    ].freeze

    # What a speaker does over time rather than what one message holds,
    # routescope's protocol-conventions.md part 3: [name, what the sender
    # does, what the RFC expects of the receiver, RFC section], and for
    # a graceful restart one what the sender's own GR capability must
    # hold: :n for the N bit, :no_n for none, :gr for either, :llgr for
    # an LLGR capability as well. bgp4r-sim
    # runs them (`behaviour`).
    #
    # The graceful restart ones are RFC 4724 section 4.2 and RFC 8538
    # from the restarting side. bgp4r-sim drops its own session and comes
    # back with the Restart State bit (R) set, the families' F bits as
    # the case says, its routes sent again and End-of-RIB.
    BEHAVIOURS = [
      # RFC 7313 section 4: "An implementation MAY impose a locally
      # configurable upper bound on how long it would retain any stale
      # routes. Once the upper bound is reached, the implementation MAY
      # remove any routes from the peer that are still marked as stale
      # for that <AFI, SAFI> without waiting for an EoRR message."
      [:borr_without_eorr, 'a BoRR, then no EoRR', 'may remove the stale routes at its own bound', '7313 4'],
      [:gr_restart, 'drops TCP, comes back with R and F set, sends again, End-of-RIB',
        'keep stale, replace, purge the rest at End-of-RIB', '4724 4.2', :gr],
      [:gr_restart_no_f, 'the same with F clear',
        'remove stale routes of that family at once', '4724 4.2', :gr],
      [:gr_restart_family_missing, 'comes back without a family',
        "remove that family's stale routes at once", '4724 4.2', :gr],
      [:gr_never_back, 'drops TCP and stays away',
        'remove stale routes at the Restart Time', '4724 4.2', :gr],
      [:gr_no_eor, 'comes back, never sends End-of-RIB',
        'remove what is stale at the stale timer', '8538 4.1', :gr],
      [:gr_new_connection, 'opens a second connection, old session still up',
        'close the old one, no NOTIFICATION, keep the new', '4724 4.2, 5', :gr],
      [:gr_consecutive, 'restarts twice, no N',
        'routes stale from the first restart are deleted', '4724 4.2', :no_n],
      [:gr_consecutive_n, 'restarts twice, N exchanged',
        'they are kept', '8538 4.1', :n],
      [:gr_graceful_cease, 'N exchanged, sends Cease 6/6',
        'Receiving Speaker rules: keep, stale', '8538 4', :n],
      [:gr_hard_reset, 'N exchanged, sends Cease 6/9 wrapping 6/2',
        'flush, RFC 4271', '8538 3.2', :n],
      [:gr_notification_no_n, 'no N, sends Cease 6/6',
        'flush, RFC 4271', '4724 4', :no_n],
      # RFC 9494 from the restarting side. :llgr says the sender lists an
      # LLGR capability as well as a GR one. `away` is the caller's, so
      # that it falls past the receiver's Restart Time, and before or
      # past the Long-Lived Stale Time, as the case says.
      [:llgr_long_restart, 'away past the Restart Time, back before the Long-Lived Stale Time',
        'LLGR_STALE attached, least preferred, back to normal at End-of-RIB', '9494 4.2 to 4.4', :llgr],
      [:llgr_never_back, 'away past the Restart Time and the Long-Lived Stale Time',
        'routes deleted at the Long-Lived Stale Time', '9494 4.2', :llgr],
      [:llgr_no_llgr_route, 'one route carried NO_LLGR',
        'removed when the LLGR period begins', '9494 4.2', :llgr],
      # RFC 9252, docs/design/srv6-services.md pull request 6. Each takes
      # a VPN `spec` with `srv6` (bgp/gen/vpn.rb) and announces it again,
      # changed: what the receiver does with routes it already holds.
      [:srv6_sid_moves, 're-advertises its routes with another function',
        're-encapsulates to the new SID', '9252 5'],
      [:srv6_sid_unroutable, 'advertises its routes with a SID outside any routed locator',
        'route ineligible until the SID resolves', '9252 5'],
      [:srv6_tlv_dropped, 're-advertises the same routes without the SRv6 L3 Service TLV',
        'moves them to MPLS or GRE, or makes them unusable', '9252 3.2.1'],
    ].freeze

    # RFC 9494's OPEN cases: [name, what is sent, expected, section, a
    # block taking the sender's LLGR tuples, [[afi, safi, flags, llst],
    # ...], that returns [whether the OPEN keeps its GR capability, the
    # LLGR tuples it lists]]. bgp4r-sim brings its session up again
    # with that OPEN (`fault`). Expected is :ignore: the receiver
    # ignores the LLGR capability (section 4.5) or the reserved bits
    # (section 3.1). `Fault.llgr` gives the pair.
    LLGR = [
      # Section 4.5: "the LLGR Capability MUST be ignored" when the GR
      # Capability is not advertised too.
      [:llgr_without_gr, 'an OPEN with LLGR and no GR', :ignore, '9494 4.5',
        ->(tuples) { [false, tuples] }],
      # Section 3.1: the bits after F are reserved, "MUST be set to zero
      # by the sender and ignored by the receiver".
      [:llgr_reserved_flags, 'LLGR flags with the seven reserved bits set', :ignore, '9494 3.1',
        ->(tuples) { [true, tuples.collect { |a, s, f, l| [a, s, f | 0x7f, l] }] }],
    ].freeze

    # What an RTR cache does over time, in BEHAVIOURS' shape: [name, what
    # the cache does, what RFC 8210 expects of the router, section].
    # bgp4r-rtr runs them (`behaviour`), docs/rpki.md.
    RTR_BEHAVIOURS = [
      # Section 8.4: "If no other caches are available, the router MUST
      # issue periodic Reset Queries until it gets a new usable load".
      [:rtr_no_data, 'answers every query with Error Report 2, No Data Available',
        'keep the session, query again at the Retry Interval', '8210 8.4, 12'],
      # Section 6: "The router MUST NOT retain the data past the time
      # indicated by" the Expire Interval.
      [:rtr_silent, 'reads queries and answers none',
        'use the data until the Expire Interval, then drop it', '8210 6'],
      # Section 8.3: "If there are no more-preferred caches, it MUST issue
      # a Reset Query".
      [:rtr_cache_reset, "answers each router's next Serial Query with Cache Reset",
        'send a Reset Query', '8210 5.9, 8.3'],
    ].freeze

    # RFC 9252's SRv6 Service TLVs in the Prefix-SID attribute,
    # docs/design/srv6-services.md pull request 2. Each entry is [name,
    # description, expected, section, a block that returns the
    # Prefix-SID attribute, the route's options]. `Fault.srv6_update`
    # puts the attribute on a route: a VPN-IPv4 one (SAFI 128) by
    # default, its label :label, 16 unless given, which is function 1
    # transposed at the top of the field as FRR 10.7.1 writes it; IPv6
    # unicast with :family => :ipv6_unicast; or an EVPN route of
    # :route_type 2 or 3 with :family => :evpn (docs/design/evpn-srv6.md
    # pull request 2), its 24-bit field 0xe00000 in Label1 or the PMSI
    # Tunnel's label, and a type 3 with the PMSI Tunnel to the next hop.
    #
    # Expected is what section 7 asks of the receiver, and **four of the
    # five are not RFC 7606 actions**: :treat_as_withdraw (a malformed
    # Service TLV), :ineligible (the path "MUST be considered ineligible
    # during the selection of the best path", or a SID that "MUST
    # ignore"), :accept (not malformed: an unknown type, an unknown
    # behaviour, a RESERVED field set), :first_used (a second L3 Service
    # TLV, "all but the first instance MUST be ignored") and :no_srv6
    # (only the deprecated TLV 4, section 8.1: no SRv6 service at all).
    # So validation.rb reports the first and nothing for the rest, which
    # test/unit/fault_test.rb holds both ways.
    #
    # **A list of its own**, as REFRESH and UNREACHABILITY are:
    # lab/fault_matrix.rb sends CATALOG's unicast cases, and these need a
    # VPN route. `Fault.srv6_names` lists them and bgp4r-sim's `fault`
    # sends them.
    SRV6 = [
      # Section 7's malformed cases, one per level of the nesting.
      [:srv6_tlv_empty,           'L3 Service TLV Length 0',                       :treat_as_withdraw, '9252 7',
        -> { Fault.value(Prefix_sid.new, '050000') }],
      [:srv6_tlv_overrun,         'L3 Service TLV Length past the attribute',      :treat_as_withdraw, '9252 7',
        -> { Fault.value(Prefix_sid.new, Fault.srv6_l3.encode.unpack1('H*').sub(/\A050022/, '050040')) }],
      [:srv6_sub_tlv_overrun,     'SID Information Length past its TLV',           :treat_as_withdraw, '9252 7',
        -> { Fault.value(Prefix_sid.new, Fault.srv6_l3.encode.unpack1('H*').sub(/\A0500220001001e/, '050022000100ff')) }],
      [:srv6_sid_info_short,      'SID Information Length 20',                     :treat_as_withdraw, '9252 7',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l3_service.new(
               Prefix_sid::Tlv.new(1, Fault.srv6_info.value.byteslice(0, 20)))) }],
      [:srv6_sub_sub_tlv_overrun, 'SID Structure Length past its Sub-TLV',         :treat_as_withdraw, '9252 7',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l3_service.new(
               Prefix_sid::Tlv.new(1, Fault.srv6_info.value.byteslice(0, 21) + ['0100ff201010'].pack('H*')))) }],
      # Section 7's ineligible SIDs: "not considered malformed because
      # of failing any semantic validation", and still unusable.
      [:srv6_transposition_too_long, 'Transposition Length 24, the label field is 20', :ineligible, '9252 7',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9::', 'End.DT4', [32, 16, 24, 0, 24, 48])) }],
      [:srv6_transposition_past_sid, 'Transposition Offset 120 Length 16, past the 64-bit SID', :ineligible, '9252 3.2.1',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9::', 'End.DT4', [32, 16, 16, 0, 16, 120])) }],
      [:srv6_transposition_global, 'Transposition Length 16 on IPv6 unicast, which has no label field', :ineligible, '9252 7',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9::', 'End.DT6', [32, 16, 16, 0, 16, 48])) },
        { :family => :ipv6_unicast }],
      [:srv6_argument_on_dt,      'End.DT46 with Argument Length 8',               :ineligible, '9252 3.2.1',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9:1::', 'End.DT46', [32, 16, 16, 8, 0, 0])) },
        { :label => 3 }],
      [:srv6_unknown_behavior_argument, 'behavior 0x7777 with Argument Length 8',  :ineligible, '9252 3.2.1',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9:1::', 0x7777, [32, 16, 16, 8, 0, 0])) },
        { :label => 3 }],
      # Not malformed and usable.
      [:srv6_unknown_behavior,    'behavior 0x7777, no argument',                  :accept, '9252 3.1',
        -> { Fault.srv6_psid(Fault.srv6_info('fc00:0:9:1::', 0x7777, [32, 16, 16, 0, 0, 0])) },
        { :label => 3 }],
      [:srv6_two_l3_tlvs,         'a second L3 Service TLV with another SID',      :first_used, '9252 7',
        -> { Prefix_sid.new(Fault.srv6_l3,
                            Prefix_sid::Srv6_l3_service.new(Fault.srv6_info('fc00:0:8::', 'End.DT4'))) }],
      [:srv6_unknown_sub_tlv,     'Sub-TLV 200 before the SID Information',        :accept, '9252 7',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l3_service.new(Prefix_sid::Tlv.new(200, "\xff".b), Fault.srv6_info)) }],
      [:srv6_reserved_set,        'every RESERVED and Flags octet 0xff',           :accept, '9252 2',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l3_service.new(
               Fault.srv6_info('fc00:0:9::', 'End.DT4', [32, 16, 16, 0, 16, 48],
                               :flags => 0xff, :reserved1 => 0xff, :reserved2 => 0xff),
               :reserved => 0xff)) }],
      [:srv6_deprecated_tlv4,     'the deprecated TLV 4 alone',                    :no_srv6, '9252 8.1',
        -> { Prefix_sid.new(Prefix_sid::Tlv.new(Prefix_sid::SRV6_VPN_DEPRECATED, Fault.srv6_info.value)) }],
      # EVPN, docs/design/evpn-srv6.md pull request 2: a route type 2 or
      # 3 (RFC 9252 sections 6.2 and 6.3), whose label field is 24 bits,
      # so a Transposition Length of 24 is fine here and 25 is not.
      [:srv6_evpn_transposition_too_long, 'type 2, Transposition Length 25, the label field is 24', :ineligible, '9252 7',
        -> { Fault.srv6_l2_psid(Fault.srv6_info('fc00:0:9::', 'End.DT2U', [32, 16, 25, 0, 25, 48])) },
        { :family => :evpn, :route_type => 2 }],
      [:srv6_evpn_sid_info_short, 'type 2, the L2 Service TLV\'s SID Information Length 20', :treat_as_withdraw, '9252 7',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l2_service.new(
               Prefix_sid::Tlv.new(1, Fault.srv6_evpn_info.value.byteslice(0, 20)))) },
        { :family => :evpn, :route_type => 2 }],
      # Section 6.2 puts the L2 Service TLV on a type 2 route; with the L3
      # one alone the route has no L2 service, which nothing makes
      # malformed.
      [:srv6_evpn_l3_tlv,         'type 2 with an L3 Service TLV where the L2 one belongs', :no_srv6, '9252 6.2',
        -> { Prefix_sid.new(Prefix_sid::Srv6_l3_service.new(Fault.srv6_evpn_info)) },
        { :family => :evpn, :route_type => 2 }],
      # Section 6.3: a type 3 route carries the L2 Service TLV beside the
      # PMSI Tunnel. Without it the route is an MPLS or VXLAN one.
      [:srv6_evpn_type3_no_tlv,   'type 3 with a PMSI Tunnel label and no Prefix-SID', :no_srv6, '9252 6.3',
        -> { nil },
        { :family => :evpn, :route_type => 3 }],
    ].freeze

    # BMP, RFC 7854: what a router could send a station that the station
    # has to cope with. [name, what is sent, what is expected of the
    # station (:ignore it and keep the session, or :record what it
    # does), RFC section, a block returning the messages' octets, in
    # order]. Only bmp_unknown_type has a rule for the station; the other
    # two are MUSTs on the router, so a matrix records what each station
    # does. `Fault.bmp` gives the octets.
    BMP = [
      # Section 4.1: "A BMP implementation MUST ignore unrecognized
      # message types upon receipt."
      [:bmp_unknown_type, 'message type 99, after the Initiation', :ignore, '7854 4.1',
        -> { [Fault.bmp_initiation, Bmp::Unknown.new(99, "\0\0\0\0".b).encode] }],
      # Section 4.1: "Version 0 is reserved and MUST NOT be sent."
      [:bmp_version_0, 'an Initiation in version 0', :record, '7854 4.1',
        -> { [Fault.bmp_initiation.dup.tap { |o| o.setbyte(0, 0) }] }],
      # Section 4.3: "An initiation message MUST be sent as the first
      # message after the TCP session comes up."
      [:bmp_no_initiation, 'a Peer Up before any Initiation', :record, '7854 3.3, 4.3',
        -> { [Fault.bmp_peer_up] }],
    ].freeze

    class << self

      # REFRESH as Hashes, in `catalog`'s shape, with `gr` where
      # `catalog` has `ibgp`.
      def refresh_catalog
        REFRESH.collect { |name, desc, expected, section, build, need|
          { :name => name, :description => desc, :expected => expected,
            :rfc => "RFC #{section}", :build => build, :gr => need == :gr }
        }
      end

      def refresh_names
        REFRESH.collect(&:first)
      end

      # One REFRESH case as the octets of each message, in order.
      #
      #   Fault.refresh(:refresh_borr_length, 1, 1)   # => [24 octets]
      def refresh(name, afi = 1, safi = 1)
        entry = REFRESH.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown refresh fault #{name.inspect}, see Fault::REFRESH" unless entry
        entry[4].call(afi, safi)
      end

      # SRV6 as Hashes: name, description, expected, rfc, build and the
      # route's options.
      def srv6_catalog
        SRV6.collect { |name, desc, expected, section, build, opts|
          { :name => name, :description => desc, :expected => expected,
            :rfc => "RFC #{section}", :build => build, :route => opts || {} }
        }
      end

      def srv6_names
        SRV6.collect(&:first)
      end

      # The SID Information the SRV6 cases start from: what FRR 10.7.1
      # sends for a VPN-IPv4 route, End.DT4, its function transposed 16
      # at 48.
      def srv6_info(sid = 'fc00:0:9::', behavior = 'End.DT4', structure = [32, 16, 16, 0, 16, 48], **kw)
        Prefix_sid::Srv6_sid_information.new(sid, behavior, structure, **kw)
      end

      def srv6_l3(info = srv6_info)
        Prefix_sid::Srv6_l3_service.new(info)
      end

      def srv6_psid(info = srv6_info)
        Prefix_sid.new(srv6_l3(info))
      end

      # The EVPN cases' SID Information: End.DT2U, function transposed 16
      # at 48 into the 24-bit field, as bgp4rd sends it.
      def srv6_evpn_info(sid = 'fc00:0:9::', behavior = 'End.DT2U')
        srv6_info(sid, behavior)
      end

      def srv6_l2_psid(info = srv6_evpn_info)
        Prefix_sid.new(Prefix_sid::Srv6_l2_service.new(info))
      end

      # The 24-bit field of the EVPN cases, function 0xe000 at its top,
      # and what it is as Label1's fields.
      SRV6_EVPN_FIELD = 0xe00000

      def srv6_evpn_reach(route_type, nh, arg)
        rd = arg[:rd] || [65000, 9]
        nlri = if route_type == 3
                 { :inclusive_multicast => { :rd => rd, :ethernet_tag_id => 0, :ip => nh } }
               else
                 f = SRV6_EVPN_FIELD
                 { :mac_ip_advertisement => { :rd => rd, :ethernet_tag_id => 0, :mac => arg[:mac] || '00:00:5e:00:53:09',
                                              :label1 => { :label => f >> 4, :exp => (f >> 1) & 7, :bottom => f & 1 } } }
               end
        Mp_reach.new(:afi => 25, :safi => 70, :nexthop => [nh], :nlris => [nlri])
      end
      private :srv6_evpn_reach

      # One SRV6 case as a whole UPDATE: the faulty Prefix-SID on a route
      # in the family the case says. A VPN-IPv4 route carries rd, a Route
      # Target rt and the case's label; next_hop is the session's own
      # address, so an IPv6 session sends RFC 9252 section 5.1's IPv6
      # next hop and an IPv4 one an IPv4 next hop, which is what a
      # standalone FRR bgpd can be sent (docs/design/srv6-services.md).
      # An EVPN route carries rd, rt and, on type 2, mac, and no prefix.
      # my_as and local_pref as `update` takes them.
      #
      #   Fault.srv6_update(:srv6_tlv_empty, :next_hop => '2001:db8::1')
      def srv6_update(name, arg = {})
        entry = SRV6.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown SRv6 fault #{name.inspect}, see Fault::SRV6" unless entry
        opts = entry[5] || {}
        nh = arg.fetch(:next_hop) { raise ArgumentError, 'srv6_update needs :next_hop' }
        mp = if opts[:family] == :evpn
               srv6_evpn_reach(opts[:route_type], nh, arg)
             elsif opts[:family] == :ipv6_unicast
               Mp_reach.new(:afi => 2, :safi => 1, :nexthop => [nh],
                            :nlris => [arg[:prefix] || '2001:db8:9::/64'])
             else
               Mp_reach.new(:afi => 1, :safi => 128, :nexthop => [nh],
                            :nlris => [{ :prefix => arg[:prefix] || '192.0.2.0/24',
                                         :rd => arg[:rd] || [65000, 9],
                                         :label => opts.fetch(:label, 16) }])
             end
        pa = Path_attribute.new(Origin.new(0), As_path.new(*Array(arg[:my_as])), mp, *[entry[4].call].compact)
        pa.append Local_pref.new(arg[:local_pref]) if arg[:local_pref]
        if opts[:family] == :evpn && opts[:route_type] == 3
          pa.append Pmsi_tunnel.new(:tunnel_type => :ingress_replication, :identifier => nh,
                                    :label_bits => SRV6_EVPN_FIELD)
        end
        unless opts[:family] == :ipv6_unicast
          pa.append Extended_communities.new(Route_target.new(*(arg[:rt] || [65000, 100])))
        end
        Update.new(pa)
      end

      def behaviour_names
        BEHAVIOURS.collect(&:first)
      end

      # BEHAVIOURS as Hashes: name, description, expected, rfc, and
      # `needs`, nil or what the sender's GR capability must hold, or
      # :llgr for an LLGR capability beside it.
      def behaviour_catalog
        BEHAVIOURS.collect { |name, desc, expected, section, needs|
          { :name => name, :description => desc, :expected => expected,
            :rfc => "RFC #{section}", :needs => needs }
        }
      end

      # GR as Hashes, in `refresh_catalog`'s shape, with `n` for the N
      # bit.
      def gr_catalog
        GR.collect { |name, desc, expected, section, build, need|
          { :name => name, :description => desc, :expected => expected,
            :rfc => "RFC #{section}", :build => build, :n => need == :n }
        }
      end

      def gr_names
        GR.collect(&:first)
      end

      # One GR case as the octets of each message, in order.
      #
      #   Fault.gr(:hard_reset_empty)   # => [21 octets]
      def gr(name)
        entry = GR.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown graceful restart fault #{name.inspect}, see Fault::GR" unless entry
        entry[4].call
      end

      # LLGR as Hashes, in `gr_catalog`'s shape, without `n`.
      def llgr_catalog
        LLGR.collect { |name, desc, expected, section, build|
          { :name => name, :description => desc, :expected => expected,
            :rfc => "RFC #{section}", :build => build }
        }
      end

      def llgr_names
        LLGR.collect(&:first)
      end

      # One LLGR case: [keep the GR capability, the LLGR tuples].
      #
      #   Fault.llgr(:llgr_reserved_flags, [[1, 1, 0x80, 60]])   # => [true, [[1, 1, 255, 60]]]
      def llgr(name, tuples)
        entry = LLGR.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown long-lived graceful restart fault #{name.inspect}, see Fault::LLGR" unless entry
        entry[4].call(tuples)
      end

      # RTR as Hashes: name, description, the Error Code expected, rfc
      # and build.
      def rtr_catalog
        RTR.collect { |name, desc, code, section, build|
          { :name => name, :description => desc, :expected => code, :rfc => "RFC #{section}", :build => build }
        }
      end

      def rtr_names
        RTR.collect(&:first)
      end

      # RTR_BEHAVIOURS as Hashes: name, description, expected and rfc.
      def rtr_behaviour_catalog
        RTR_BEHAVIOURS.collect { |name, desc, expected, section|
          { :name => name, :description => desc, :expected => expected, :rfc => "RFC #{section}" }
        }
      end

      def rtr_behaviour_names
        RTR_BEHAVIOURS.collect(&:first)
      end

      # One RTR case as the octets of each PDU, in order, for a session
      # whose Session ID is session_id.
      #
      #   Fault.rtr(:rtr_unknown_pdu)   # => ["\x01c\x00\x00\x00\x00\x00\b"]
      def rtr(name, session_id = 0)
        entry = RTR.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown RTR fault #{name.inspect}, see Fault::RTR" unless entry
        entry[4].call(session_id)
      end

      # BMP as Hashes: name, description, expected, rfc and build.
      def bmp_catalog
        BMP.collect { |name, desc, expected, section, build|
          { :name => name, :description => desc, :expected => expected, :rfc => "RFC #{section}", :build => build }
        }
      end

      def bmp_names
        BMP.collect(&:first)
      end

      # One BMP case as the octets of each message, in order.
      #
      #   Fault.bmp(:bmp_unknown_type)   # => [Initiation, type 99]
      def bmp(name)
        entry = BMP.find { |e| e[0] == name.to_sym }
        raise ArgumentError, "unknown BMP fault #{name.inspect}, see Fault::BMP" unless entry
        entry[4].call
      end

      # An Initiation with the sysDescr and sysName section 4.3 asks for.
      def bmp_initiation
        Bmp::Initiation.new({ :type => 1, :string => "bgp4r" }, { :type => 2, :string => 'bgp4r-fault' }).encode
      end

      # A Peer Up for 192.0.2.2, AS 65002, with two plain OPENs.
      def bmp_peer_up
        open = ->(as, id) { Open.new(4, as, 180, id, OPT_PARM::CAP::As4.new(as)) }
        Bmp::Peer_up.new(Bmp::Per_peer.new('192.0.2.2', 65_002, '192.0.2.2'), '192.0.2.1', 179, 50_000,
                         open.(65_001, '192.0.2.1'), open.(65_002, '192.0.2.2')).encode
      end

      # A Cache Response, the PDUs given (Pdu or octets) and an End of
      # Data with Serial Number 1: one whole answer.
      def rtr_answer(session_id, *pdus)
        [Rtr::Cache_response.new(session_id).encode, *pdus.collect { |p| p.is_a?(Rtr::Pdu) ? p.encode : p },
         Rtr::End_of_data.new(session_id, 1).encode]
      end

      # A PDU with delta zero octets more, its Length in step.
      def rtr_length(octets, delta)
        body = octets.byteslice(8..) + ("\0".b * delta)
        octets.byteslice(0, 4) + [8 + body.bytesize].pack('N') + body
      end

      # A whole message whose header Length says delta octets more or
      # fewer, and whose body has them: a zero octet added at the end, or
      # the last octet taken off. RFC 4271 section 4.1's Length is the
      # whole message's, header included.
      def message_length(octets, delta)
        body = octets.byteslice(19..).b
        body = delta >= 0 ? body + ("\0".b * delta) : body.byteslice(0, body.bytesize + delta)
        octets.byteslice(0, 16).b + [19 + body.bytesize].pack('n') + octets.byteslice(18, 1) + body
      end

      # UNREACHABILITY as Hashes, in `catalog`'s shape.
      def unreachability_catalog
        UNREACHABILITY.collect { |name, desc, action, subcode, section, build|
          { :name => name, :description => desc, :action => action,
            :subcode => subcode,
            :rfc => section,
            :build => build, :ibgp => false }
        }
      end

      # Section 3.6.1's example reporter: 198.51.100.1, AS 65001, RPKI
      # Invalid, 1733789400.
      def unreach_reporter
        Unreachability::Reporter.new('198.51.100.1', 65001,
          Unreachability::Reason_code.new(3), Unreachability::Timestamp.new(1733789400))
      end

      # Section 3.6.1's example NLRI.
      def unreach_nlri
        Unreachability.new('192.0.2.0/24', unreach_reporter)
      end

      # The EVPN draft's Appendix A Example 1: 192.0.2.0/24, RD
      # 198.51.100.1:100, one reporter with reason 4.
      def evpn_unreach_route
        Evpn::Ip_prefix_unreachability.new(:rd => ['198.51.100.1', 100],
          :ip_prefix => '192.0.2.0/24',
          :reporters => [{ :reporter => { :identifier => '198.51.100.1', :as => 65001,
                                          :reason => 4 } }])
      end

      # One EVPN route in an MP_REACH_NLRI, AFI 25 SAFI 70, with the
      # 4-octet next hop of the EVPN draft's Example 4.
      def evpn_unreach_reach(route)
        Mp_reach.new(:afi => IANA::AFI::L2VPN, :safi => IANA::SAFI::EVPN,
                     :nexthop => '198.51.100.1', :nlris => [Evpn.new(route)])
      end

      # One NLRI in an MP_REACH_NLRI with no next hop, as Appendix B.1.
      def unreach_reach(nlri)
        Mp_reach.new(:afi => nlri.afi, :safi => IANA::SAFI::UNREACHABILITY_INFORMATION,
                     :nlris => [nlri])
      end

      # The attribute's flags, type code and value octets, as encoded.
      def parts(attr)
        bytes = attr.encode
        flags = bytes.getbyte(0) >> 4
        hdr = (flags & ATTR::EXTENDED_LENGTH) > 0 ? 4 : 3
        [flags, bytes.getbyte(1), bytes.byteslice(hdr, bytes.size - hdr).to_s.b]
      end

      # An Attr::Raw with the same flags, type and value octets as attr.
      def raw(attr)
        Attr::Raw.new(*parts(attr))
      end

      # Keep the first n value octets. Default 0, an empty value.
      # RFC 7606 section 7: a short value is malformed for most types.
      def truncate(attr, n = 0)
        flags, type, value = parts(attr)
        Attr::Raw.new(flags, type, value.byteslice(0, n).to_s.b)
      end

      # Add n octets to the value (zero, or the given byte).
      def pad(attr, n = 1, byte = 0)
        flags, type, value = parts(attr)
        Attr::Raw.new(flags, type, value + ([byte].pack('C') * n))
      end

      # Set the length field to len without changing the value octets, so
      # the length and the value disagree (RFC 7606 section 4).
      def length(attr, len)
        raw(attr).override(length: len)
      end

      # Set the Attribute Flags high nibble to flags (the ATTR bit
      # constants). RFC 7606 section 3 (c).
      def flags(attr, flags)
        raw(attr).override(flags: flags)
      end

      # Set the attribute type code to type (RFC 4271 section 4.3).
      def retype(attr, type)
        raw(attr).override(type: type)
      end

      # Replace the value with bytes. A String of hex digits is taken as
      # hex ('dead' is two octets); pass binary octets for anything else.
      def value(attr, bytes)
        bytes = [bytes].pack('H*') if bytes.is_a?(String) and bytes =~ /\A(\h\h)+\z/
        flags, type, _ = parts(attr)
        Attr::Raw.new(flags, type, bytes.to_s.b)
      end

      # The attribute n times in one list. RFC 7606 section 3 (g): a
      # receiver keeps the first and discards the rest, except MP_REACH
      # and MP_UNREACH, which reset the session. Returns a Path_attribute.
      def duplicate(attr, n = 2)
        Path_attribute.new(*Array.new(n) { attr })
      end

      # The faulty form as wire octets, whether the entry builds one
      # attribute or a whole attribute list.
      def wire(name, as4byte = true)
        built = build(name)
        built.is_a?(Path_attribute) ? built.encode(as4byte) : built.encode
      end

      # The CATALOG entries, as Hashes.
      def catalog
        CATALOG.collect { |name, desc, action, subcode, rfc, build, peer|
          { :name => name, :description => desc, :action => action,
            :subcode => subcode, :rfc => "RFC #{rfc}", :build => build,
            :ibgp => peer == :ibgp }
        }
      end

      # The faulty attribute named in the catalog.
      def build(name)
        entry = (CATALOG + UNREACHABILITY).find { |e| e[0] == name }
        raise ArgumentError, "unknown fault #{name.inspect}, see Fault::CATALOG" unless entry
        entry[5].call
      end

      # The catalog names, which is what a control plane lists and what
      # a caller of build or update may pass.
      def names
        CATALOG.collect(&:first)
      end

      # One catalog case as a whole UPDATE, with the attributes a plain
      # UPDATE needs added unless the fault is one of them.
      #
      #   Fault.update(:origin_length, :my_as => 65001,
      #                :next_hop => '10.0.0.1',
      #                :prefixes => ['203.0.113.0/24'])
      #
      # `local_pref` adds a LOCAL_PREF, which an internal peer is sent
      # (RFC 4271 section 5.1.5) and an :ibgp case wants.
      #
      # **Two programs want exactly this and it is here so that there is
      # one answer.** lab/fault_matrix.rb sends every case to a router on
      # a session of its own, and `bgp4r-sim` injects one case on a
      # session that is already up. Two copies of "which attributes does
      # a plain UPDATE need" is how two programs come to put different
      # octets on the wire for one catalog name, which would make the
      # matrix's verdicts and a scenario's disagree with no way to tell
      # which was right.
      #
      # Nothing here validates, per Conventions: the whole point is an
      # UPDATE no RFC allows. `my_as` left out gives an empty AS_PATH and
      # `next_hop` left out gives an UPDATE with no NEXT_HOP, both of
      # which are tests somebody will want; `prefixes` left out gives an
      # UPDATE with no NLRI, which is how a case that carries its own
      # NLRI inside MP_REACH_NLRI is sent on its own.
      def update(name, arg = {})
        wrap(build(name), arg)
      end

      # The same four lines for any attribute or attribute list, which
      # is how they are shared: `Specimen.update` calls this with a
      # specimen where `update` calls it with a fault case, so the
      # catalog of what is wrong and the catalog of what is right put a
      # case on the wire in one envelope. `bgp4r-sim`'s `specimen`,
      # `fault` and `mp_reach` keys all come through here.
      def wrap(built, arg = {})
        pa = built.is_a?(Path_attribute) ? built : Path_attribute.new(built)
        have = pa.attributes.collect { |a| a.type }
        pa.append Origin.new(0)                    unless have.include?(ATTR::ORIGIN)
        pa.append As_path.new(*Array(arg[:my_as])) unless have.include?(ATTR::AS_PATH)
        unless have.include?(ATTR::NEXT_HOP) || arg[:next_hop].nil?
          pa.append Next_hop.new(arg[:next_hop])
        end
        unless have.include?(ATTR::LOCAL_PREF) || arg[:local_pref].nil?
          pa.append Local_pref.new(arg[:local_pref])
        end
        prefixes = Array(arg[:prefixes])
        prefixes.empty? ? Update.new(pa) : Update.new(pa, Nlri.new(*prefixes))
      end

    end
  end

end

load "../../test/unit/fault_test.rb" if __FILE__ == $0
