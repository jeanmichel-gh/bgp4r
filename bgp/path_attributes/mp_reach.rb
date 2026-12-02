 #--
# Copyright 2008-2009, 2011, 2026 Jean-Michel Esnault.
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

require 'bgp/path_attributes/attribute'
require 'bgp/nlris/nlris'

module BGP

  module MpReachCommon

    def self.included(obj)
      obj.extend ClassMethods
    end

    def set(h)
      @safi = h[:safi]
      @path_id = h[:path_id]
      @afi = h[:afi]
      # Every prefix family carries an address in its NLRI, so the
      # family can be read off one. Three families do not. A flow spec
      # rule carries components instead, and which family it is shows in
      # their keys. An EVPN NLRI carries a route type whose fields are
      # an RD, an ESI and the rest, and its family is not a question at
      # all: RFC 7432 section 7 fixes it at AFI 25. An RT-constrain
      # prefix holds an origin AS and a route target, and RFC 4684
      # section 4 fixes its family at AFI 1. All three arms below answer
      # for themselves, so afi_from_nlris is not asked a question it
      # would answer by handing nil to IPAddr.
      # An MCAST-VPN NLRI carries a route type too, and its family is a
      # question with two answers rather than none: RFC 6514 section 4
      # takes "an Address Family Identifier (AFI) of 1 or 2". Nothing in
      # the NLRI is an address afi_from_nlris could read, since the
      # Multicast Source and Group are length prefixed and everything
      # else is an RD, an AS or a trailing address, so this arm defaults
      # rather than infers and an explicit :afi still wins.
      # A Link-State NLRI holds a Protocol-ID, an Identifier and a list
      # of TLVs, so there is no address in it either, and RFC 9552
      # section 5.2 fixes AFI 16388 for both its SAFIs.
      @afi ||= self.class.afi_from_nlris(h[:nlris]) unless
        [IANA::SAFI::FLOW_SPEC_RULES_1, IANA::SAFI::FLOW_SPEC_RULES_2,
         IANA::SAFI::EVPN,
         IANA::SAFI::ROUTE_TARGET_CONSTRAINTS,
         IANA::SAFI::MCAST_VPN,
         IANA::SAFI::BGP_LS, IANA::SAFI::BGP_LS_VPN,
         IANA::SAFI::UNREACHABILITY_INFORMATION].include?(safi)
      case safi
      when 1,2
        pfx_klass = prefix_klass(afi, safi)
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          case n
          when String
            path_id ? pfx_klass.new(path_id, n) : pfx_klass.new(n)
          when Hash
            # A path ID in the NLRI hash wins over the top level :path_id.
            pid = n[:path_id] || @path_id
            pfx = n[:prefix]
            pid ? pfx_klass.new(pid, pfx) : pfx_klass.new(pfx)
          else
            raise ArgumentError, "Invalid: #{n.inspect}"
          end
        end
      when 4
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          path_id = n[:path_id] || @path_id
          prefix = n[:prefix].is_a?(String) ? Prefix.new(n[:prefix]) : n[:prefix]
          Labeled.new_with_path_id(path_id, prefix, *labels_from(n))
        end
      when 128,129
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          path_id = n[:path_id] || @path_id
          prefix = n[:prefix].is_a?(Prefix) ? n[:prefix] :  Prefix.new(n[:prefix])
          rd = n[:rd].is_a?(Rd) ?  n[:rd] : Rd.new(*n[:rd])
          Labeled.new_with_path_id(path_id, Vpn.new(prefix,rd), *labels_from(n))
        end
      when IANA::SAFI::FLOW_SPEC_RULES_1, IANA::SAFI::FLOW_SPEC_RULES_2
        # RFC 8955 section 4. A rule is given either as a Flow_spec,
        # which is used as it stands, or as the hash Flow_spec reads,
        # one key per component. The component keys say which family a
        # rule is, so nothing here passes the AFI down.
        #
        # **No next hop is written for this family and none has to be
        # taken out.** Section 4: "When advertising Flow Specifications,
        # the Length of the Next-Hop Network Address MUST be set to 0."
        # Mp_reach#encode writes @nexthops.size, which is 0 when the
        # caller passes no :nexthop, so the rule holds by itself.
        # Passing one anyway still puts it on the wire, because building
        # never validates and that is a negative test.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Flow_spec)
          fs = Flow_spec.new(n)
          fs.path_id ||= @path_id
          fs
        end
        @afi ||= @nlris.empty? ? IANA::AFI::IPv4 : @nlris.first.afi
      when IANA::SAFI::EVPN
        # RFC 7432 section 7. A route is given either as an Evpn, which
        # is used as it stands, or as the hash Evpn reads, one key for
        # the route type. Unlike flow spec there is no family to infer:
        # section 7 fixes AFI 25, so the arm sets it rather than asking
        # the NLRIs.
        #
        # **A next hop is written here, where flow spec writes none.**
        # Section 14: "The Next Hop field of the MP_REACH_NLRI attribute
        # of the route MUST be set to the IPv4 or IPv6 address of the
        # advertising PE." So the caller passes :nexthop as for SAFI 1
        # and 2, and the line below this case builds it.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Evpn)
          # Evpn.new takes a Route, a hash or wire bytes, so one call
          # covers every form a caller can pass.
          e = Evpn.new(n)
          e.path_id ||= @path_id
          e
        end
        @afi ||= IANA::AFI::L2VPN
      when IANA::SAFI::ROUTE_TARGET_CONSTRAINTS
        # RFC 4684 section 4. A membership prefix is given either as an
        # Rt_constrain, used as it stands, or as the hash Rt_constrain
        # reads. Like EVPN there is no family to infer: section 4 says
        # the pair is "(AFI=1, SAFI=132)", so the arm sets it rather
        # than asking the NLRIs, which hold an origin AS and a route
        # target rather than an address.
        #
        # **A next hop is written here, as for EVPN.** Section 4: "The
        # Next Hop field of MP_REACH_NLRI attribute shall be
        # interpreted as an IPv4 address whenever the length of NextHop
        # address is 4 octets, and as a IPv6 address whenever the length
        # of the NextHop address is 16 octets." So the caller passes
        # :nexthop and the line below this case builds it.
        #
        # **An Array of field values cannot be passed here, and that is
        # the flatten below rather than a decision.** `[h[:nlris]]
        # .flatten` is a deep flatten, so `[[65000, [65000, 100]]]`
        # arrives as `[65000, 65000, 100]` and builds three 32-bit
        # prefixes where the caller asked for one of 96 bits. Measured on
        # 2026-10-31, by probing it. A Hash survives flatten untouched,
        # which is why every family here takes one, so this arm takes an
        # Rt_constrain or the hash Rt_constrain reads and nothing else.
        # Rt_constrain.new(65000, [65000, 100]) is still how a caller
        # builds one from field values; it just cannot travel inside
        # :nlris as a bare Array.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Rt_constrain)
          rtc = Rt_constrain.new(n)
          rtc.path_id ||= @path_id
          rtc
        end
        @afi ||= IANA::AFI::IPv4
      when IANA::SAFI::MCAST_VPN
        # RFC 6514 section 4. A route is given either as an Mcast_vpn,
        # used as it stands, or as the hash Mcast_vpn reads, one key for
        # the route type.
        #
        # **The AFI is defaulted and not inferred, which is this
        # family's own case.** Section 4 allows 1 or 2, and what the
        # choice decides is the family of the **customer** addresses the
        # Multicast Source and Group fields carry: RFC 6515 section 1.1
        # says AFI 1 means those are IPv4 and AFI 2 means IPv6. Those
        # fields are length prefixed and say their own width, so the
        # parse never needs the AFI, but a **sender** still has to pick
        # one, and bgp4r cannot read it off an NLRI the way
        # afi_from_nlris reads a prefix. So AFI 1 is the default and a
        # caller sending IPv6 customer addresses passes :afi => 2. That
        # is a default rather than a derivation, said plainly, because a
        # guess dressed as an inference is the worse of the two.
        #
        # **A next hop is written here, as for EVPN and RT-constrain**,
        # and RFC 6515 is why: see parse_next_hops and nexthop_klass.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Mcast_vpn)
          # Mcast_vpn.new takes a Route, a hash or wire bytes, so one
          # call covers every form a caller can pass. An Array of field
          # values cannot travel inside :nlris, for the reason the
          # RT-constrain arm above records: the flatten is deep.
          m = Mcast_vpn.new(n)
          m.path_id ||= @path_id
          m
        end
        @afi ||= IANA::AFI::IPv4
      when IANA::SAFI::BGP_LS, IANA::SAFI::BGP_LS_VPN
        # RFC 9552 section 5.2. An NLRI is given either as a
        # Link_state, used as it stands, or as the hash Link_state
        # reads, one key for the NLRI type. Section 5.2 fixes AFI 16388
        # for both SAFIs, so the arm sets it rather than asking the
        # NLRIs, as the EVPN and RT-constrain arms do.
        #
        # **A hash says VPN by carrying an :rd and not by the SAFI
        # here**, which is Flow_spec's answer to the same question for
        # SAFI 134 and is Link_state#from_hash's rule. So a caller
        # writing :rd gets an NLRI that encodes the section 5.2 Route
        # Distinguisher whatever :safi says, and the two can disagree:
        # :safi => 71 with an :rd writes the RD inside an attribute
        # whose header says non-VPN, and :safi => 72 without one writes
        # no RD. Both build, because building never validates, and both
        # are negative tests a conformance script wants.
        #
        # **A next hop is written here, and its rule is three-way where
        # EVPN's and RT-constrain's are two-way**: see parse_next_hops
        # and nexthop_klass for section 5.5.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Link_state)
          # Link_state.new takes a Type, a hash or wire bytes, so one
          # call covers every form a caller can pass. An Array of field
          # values cannot travel inside :nlris, for the reason the
          # RT-constrain arm above records: the flatten is deep.
          ls = Link_state.new(n)
          ls.path_id ||= @path_id
          ls
        end
        @afi ||= IANA::AFI::BGP_LS
      when IANA::SAFI::UNREACHABILITY_INFORMATION
        # draft-tantsura-idr-unreachability-safi-06. The AFI is the
        # prefix's, 1 or 2, unless the caller gave one.
        @nlris = [h[:nlris]].flatten.compact.collect do |n|
          next n if n.is_a?(Unreachability)
          u = Unreachability.new(n)
          u.path_id ||= @path_id
          u
        end
        @afi ||= @nlris.empty? ? IANA::AFI::IPv4 : @nlris.first.afi
      else
        raise "SAFI #{safi} not implemented!"
      end
      # The index is passed because one family's next hop class depends
      # on the position: RFC 9552 section 5.5 prepends one Route
      # Distinguisher to a VPN next hop rather than one per address, so
      # only the first of a two-address SAFI 72 next hop is a Vpn. Every
      # other family ignores it.
      @nexthops = [h[:nexthop]].flatten.each_with_index.collect { |nh, i|
        nexthop_klass(afi,safi,nh,i).new(nh) } if h[:nexthop]
      self
    end

    # What goes where a labeled NLRI's labels go, from its hash.
    #
    # A withdrawal hashes a :compatibility key instead of :label, because
    # RFC 8277 section 2.4 puts its Compatibility field where the label
    # would be and its value is not a label. Passing *n[:label] for one of
    # those splats nil, which built an empty Label_stack and then raised
    # NoMethodError in encode: the hash of a parsed withdrawal could not
    # be built back, which is the round trip Conventions asks every class
    # to keep.
    def labels_from(n)
      return [{ :compatibility => n[:compatibility] }] if n[:compatibility]
      [n[:label]].flatten.compact
    end
    
    def to_hash
      h_afi_safi = {:safi=> @safi, :afi=>@afi}
      # One NLRI as itself, else a list: an empty one is a family's
      # End-of-RIB (RFC 4724 section 2), which nlri_to_hash(nil) raised on.
      h_nlris = @nlris.size == 1 ? nlri_to_hash(@nlris[0]) : @nlris.collect { |n| nlri_to_hash(n) }
      h = if @nexthops.empty?
        h_afi_safi.merge(:nlris=>h_nlris)
      else
        h_afi_safi.merge(:nlris=>h_nlris).merge({:nexthop=>@nexthops.collect { |n| n.nexthop.to_s }} )
      end      
      h
    end
    
    def nlri_to_hash(nlri)
      if nlri.is_a?(Prefix) and ! nlri.extended?
        nlri.to_s
      else
        nlri.to_hash
      end  
    end
    private :nlri_to_hash
    
    module ClassMethods

      # How many octets the next NLRI occupies, including whatever
      # length field it carries. The Path Identifier of RFC 7911 section
      # 3 is already off the octets by the time this is asked.
      #
      # **This is a per family question and not arithmetic one loop can
      # do for every family**, which is why it is a method rather than
      # the expression it replaced. The prefix families give a length in
      # **bits**, in one octet, RFC 4271 section 4.3, so the NLRI is
      # 1+(length+7)/8 octets and both parse loops worked that out
      # themselves. Flow spec gives a length in **octets**, in one or
      # two, RFC 8955 section 4.1, so neither half of that arithmetic
      # holds and the family answers instead.
      #
      # nil when the octets cannot hold a length field at all, so a
      # caller stops rather than looping. The loops then leave the
      # octets, and Mp_reach#parse and Mp_unreach#parse raise on the
      # leftover, which is how an attribute bgp4r cannot read becomes an
      # Attr::Raw with an Attr::Gap and keeps its bytes. See #116.
      def nlri_size(s, afi, safi)
        return nil if s.nil? || s.empty?
        case safi
        when IANA::SAFI::FLOW_SPEC_RULES_1, IANA::SAFI::FLOW_SPEC_RULES_2
          Flow_spec.nlri_size(s)
        when IANA::SAFI::EVPN
          # RFC 7432 section 7: Route Type (1 octet), Length (1 octet),
          # Route Type specific. The Length counts the body alone, so an
          # NLRI is 2 + Length octets, and the family owns that
          # arithmetic the way Flow_spec owns section 4.1's.
          Evpn.nlri_size(s)
        when IANA::SAFI::MCAST_VPN
          # RFC 6514 section 4 is the EVPN shape exactly: "The Length
          # field indicates the length in octets of the Route Type
          # specific field of the MCAST-VPN NLRI", behind a Route Type
          # octet. So Mcast_vpn.nlri_size is Evpn.nlri_size again, and
          # it lives with the family for the same reason.
          Mcast_vpn.nlri_size(s)
        when IANA::SAFI::BGP_LS, IANA::SAFI::BGP_LS_VPN
          # RFC 9552 section 5.2: an NLRI Type of 2 octets, a Total NLRI
          # Length of 2, and "the cumulative length, in octets, of the
          # rest of the NLRI, not including the NLRI Type field or
          # itself". So an NLRI is 4 + Total NLRI Length octets.
          #
          # **One arm covers both SAFIs, which is not true of the parse
          # gate below.** The same section says that "For VPN
          # applications, it also includes the length of the Route
          # Distinguisher", so the 8 RD octets of SAFI 72 are already
          # inside the count and the arithmetic does not change. The
          # SAFI still has to reach Link_state.new_ntop, because
          # nothing in the octets says whether those 8 octets are
          # there; it just does not have to reach this method.
          Link_state.nlri_size(s)
        when IANA::SAFI::UNREACHABILITY_INFORMATION
          # draft-tantsura-idr-unreachability-safi-06 section 3.2: a
          # 2-octet NLRI Length that "excludes the NLRI Length field
          # itself". So an NLRI is 2 + NLRI Length octets.
          Unreachability.nlri_size(s)
        else
          (s.getbyte(0) + 7) / 8 + 1
        end
      end

      # One NLRI of an MP_REACH or MP_UNREACH attribute. RFC 4760 sections 3
      # and 4: for SAFI 1 and 2 each NLRI is a single <length, prefix>, with
      # the Path Identifier already read when add-path is on (RFC 7911
      # section 3). Nlri.factory treats AFI 1 SAFI 1 as a whole plain NLRI
      # field and would read the Path Identifier a second time.
      # withdrawn is true only from Mp_unreach#parse: RFC 8277 section 2.4
      # replaces a withdrawn route's label with a Compatibility field, and
      # nothing in the octets says which it is. See Labeled.new_ntop.
      def nlri_ntop(s, afi, safi, path_id=nil, withdrawn=false)
        if (afi == 1 || afi == 2) && (safi == 1 || safi == 2)
          Prefix.new_ntop(s.is_packed, afi, path_id)
        else
          Nlri.factory(s, afi, safi, path_id, withdrawn)
        end
      end

      def afi_from_nlris(arg)
        case arg
        when String
          _arg = arg
        when Hash,Array
          case [arg].flatten[0]
          when Hash
            _arg = [arg].flatten[0][:prefix]
          when String
            _arg = [arg].flatten[0]
          else
            raise ArgumentError, "invalid NLRI: #{[arg].flatten[0].inspect}, expected a String or a Hash"
          end
        when Hash
          _arg = arg[:prefix]
        else
          raise ArgumentError, "invalid argument: #{arg.inspect}"
        end

        if _arg.respond_to?(:afi)
          _arg.afi
        elsif _arg =~ /^49\./
          3
        else
          IPAddr.new(_arg).ipv4? ? 1 : 2
        end
      end
    end
    
    private 
    
    def prefix_klass(afi, safi)
      case afi
      when 1,2
        _afi='Inet'
      when 3
        return ::BGP.const_get('Prefix')
      else
        raise ArgumentError, "AFI #{afi.inspect} is not supported, expected 1 (IPv4), 2 (IPv6) or 3 (NSAP)"
      end
      _safi = case safi
      when 1 ; 'unicast'
      when 2 ; 'multicast'
      else
        raise ArgumentError, "SAFI #{safi.inspect} has no prefix class, expected 1 (unicast) or 2 (multicast)"
      end
      ::BGP.const_get([_afi,_safi].join('_'))
    end
    
  end


  class Mp_reach < Attr
    
    include MpReachCommon

    attr_reader :safi, :nlris, :path_id, :afi

    # The families `Mp_reach.new` builds from a Hash, one entry per AFI
    # and SAFI: a short name, a description, the RFC section that gives
    # the pair, and one example.
    #
    # **The example is the JSON form, with String keys**, because that
    # is what a person writes: bgp4r-sim's `announce` takes it under
    # `mp_reach`, and a routescope scenario passes it on unchanged. The
    # injector turns the keys into Symbols (`Sim::Injector.symbolize`)
    # and hands the Hash to `Mp_reach.new`. Values stay as written, so
    # a flow spec operator is the String "eq" and not :eq.
    #
    # test/unit/path_attributes/mp_reach_families_test.rb builds every
    # example that way and checks that encode, parse and encode give the
    # same octets. So an example here is one that was run, not one that
    # was recalled. bgp4r-sim sends this table in `GET /api/topology`,
    # where routescope's scenario reference reads it.
    #
    # Left out: AFI 3 with SAFI 128 or 129. The constructor builds them,
    # but no RFC gives an NSAP VPN family to cite.
    FAMILIES = [
      { :afi => 1, :safi => 1, :name => 'ipv4_unicast',
        :description => 'IPv4 unicast prefixes',
        :rfc => 'RFC 4760 section 6',
        :example => { 'afi' => 1, 'safi' => 1, 'nexthop' => ['10.0.0.1'],
                      'nlris' => ['203.0.113.0/24', '198.51.100.0/24'] } },
      { :afi => 1, :safi => 2, :name => 'ipv4_multicast',
        :description => 'IPv4 prefixes for multicast forwarding (RPF)',
        :rfc => 'RFC 4760 section 6',
        :example => { 'afi' => 1, 'safi' => 2, 'nexthop' => ['10.0.0.1'],
                      'nlris' => ['203.0.113.0/24'] } },
      { :afi => 2, :safi => 1, :name => 'ipv6_unicast',
        :description => 'IPv6 unicast prefixes; a second next hop is the link-local one',
        :rfc => 'RFC 2545 section 3',
        :example => { 'afi' => 2, 'safi' => 1, 'nexthop' => ['2001:db8::1'],
                      'nlris' => ['2001:db8:1::/48', '2001:db8:2::/48'] } },
      { :afi => 2, :safi => 2, :name => 'ipv6_multicast',
        :description => 'IPv6 prefixes for multicast forwarding (RPF)',
        :rfc => 'RFC 2545 section 3',
        :example => { 'afi' => 2, 'safi' => 2, 'nexthop' => ['2001:db8::1'],
                      'nlris' => ['2001:db8:1::/48'] } },
      { :afi => 3, :safi => 1, :name => 'nsap_unicast',
        :description => 'NSAP prefixes, as in IS-IS; the next hop is an IP address mapped into an NSAP',
        :rfc => 'RFC 4760 section 6',
        :example => { 'afi' => 3, 'safi' => 1, 'nexthop' => ['10.0.0.1'],
                      'nlris' => ['49.0001.0002.0003.0004.0005.0006/64'] } },
      { :afi => 3, :safi => 2, :name => 'nsap_multicast',
        :description => 'NSAP prefixes for multicast forwarding',
        :rfc => 'RFC 4760 section 6',
        :example => { 'afi' => 3, 'safi' => 2, 'nexthop' => ['10.0.0.1'],
                      'nlris' => ['49.0001.0002.0003.0004.0005.0006/64'] } },
      { :afi => 1, :safi => 4, :name => 'ipv4_labeled_unicast',
        :description => 'IPv4 prefixes, each with an MPLS label',
        :rfc => 'RFC 8277 section 2',
        :example => { 'afi' => 1, 'safi' => 4, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'prefix' => '203.0.113.0/24', 'label' => 100 }] } },
      { :afi => 2, :safi => 4, :name => 'ipv6_labeled_unicast',
        :description => 'IPv6 prefixes, each with an MPLS label',
        :rfc => 'RFC 8277 section 2',
        :example => { 'afi' => 2, 'safi' => 4, 'nexthop' => ['2001:db8::1'],
                      'nlris' => [{ 'prefix' => '2001:db8:1::/48', 'label' => 100 }] } },
      { :afi => 1, :safi => 128, :name => 'vpn_ipv4_unicast',
        :description => 'VPN-IPv4: a route distinguisher, a label and an IPv4 prefix',
        :rfc => 'RFC 4364 section 4.3.4',
        :example => { 'afi' => 1, 'safi' => 128, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'rd' => [65000, 1], 'prefix' => '10.1.0.0/24', 'label' => 100 }] } },
      { :afi => 2, :safi => 128, :name => 'vpn_ipv6_unicast',
        :description => 'VPN-IPv6: a route distinguisher, a label and an IPv6 prefix',
        :rfc => 'RFC 4659 section 3.2',
        :example => { 'afi' => 2, 'safi' => 128, 'nexthop' => ['2001:db8::1'],
                      'nlris' => [{ 'rd' => [65000, 1], 'prefix' => '2001:db8:1::/48', 'label' => 100 }] } },
      { :afi => 1, :safi => 129, :name => 'vpn_ipv4_multicast',
        :description => 'VPN-IPv4 routes toward a multicast source, kept apart from unicast',
        :rfc => 'RFC 6514 section 10',
        :example => { 'afi' => 1, 'safi' => 129, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'rd' => [65000, 1], 'prefix' => '10.1.0.0/24', 'label' => 100 }] } },
      { :afi => 2, :safi => 129, :name => 'vpn_ipv6_multicast',
        :description => 'VPN-IPv6 routes toward a multicast source, kept apart from unicast',
        :rfc => 'RFC 6514 section 10',
        :example => { 'afi' => 2, 'safi' => 129, 'nexthop' => ['2001:db8::1'],
                      'nlris' => [{ 'rd' => [65000, 1], 'prefix' => '2001:db8:1::/48', 'label' => 100 }] } },
      { :afi => 1, :safi => 5, :name => 'mcast_vpn_ipv4',
        :description => 'MCAST-VPN routes for IPv4 customer multicast; one key names the route type',
        :rfc => 'RFC 6514 section 4',
        :example => { 'afi' => 1, 'safi' => 5, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'intra_as_i_pmsi' => { 'rd' => [65000, 1], 'originator' => '10.0.0.1' } }] } },
      { :afi => 2, :safi => 5, :name => 'mcast_vpn_ipv6',
        :description => 'MCAST-VPN routes for IPv6 customer multicast; the PE addresses may still be IPv4',
        :rfc => 'RFC 6515 section 1.1',
        :example => { 'afi' => 2, 'safi' => 5, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'intra_as_i_pmsi' => { 'rd' => [65000, 1], 'originator' => '10.0.0.1' } }] } },
      { :afi => 25, :safi => 70, :name => 'evpn',
        :description => 'EVPN routes; one key names the route type',
        :rfc => 'RFC 7432 section 7',
        :example => { 'afi' => 25, 'safi' => 70, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'inclusive_multicast' => { 'rd' => [65000, 1], 'tag' => 0,
                                                               'originator' => '10.0.0.1' } }] } },
      { :afi => 1, :safi => 132, :name => 'rt_constraint',
        :description => 'route target membership: an origin AS and a route target',
        :rfc => 'RFC 4684 section 4',
        :example => { 'afi' => 1, 'safi' => 132, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'origin_as' => 65000,
                                    'route_target' => { 'route_target' => [65000, 100] } }] } },
      { :afi => 1, :safi => 133, :name => 'flow_spec_ipv4',
        :description => 'IPv4 flow spec rules, one key per component; no next hop',
        :rfc => 'RFC 8955 section 4',
        :example => { 'afi' => 1, 'safi' => 133,
                      'nlris' => [{ 'destination_prefix' => '203.0.113.0/24',
                                    'ip_protocol' => [['eq', 6]] }] } },
      { :afi => 2, :safi => 133, :name => 'flow_spec_ipv6',
        :description => 'IPv6 flow spec rules, one key per component; no next hop',
        :rfc => 'RFC 8956 section 2',
        :example => { 'afi' => 2, 'safi' => 133,
                      'nlris' => [{ 'destination_ipv6_prefix' => { 'prefix' => '2001:db8::/32' },
                                    'upper_layer_protocol' => [['eq', 6]] }] } },
      { :afi => 1, :safi => 134, :name => 'flow_spec_vpn_ipv4',
        :description => 'IPv4 flow spec rules in a VPN: a route distinguisher and the components',
        :rfc => 'RFC 8955 section 8',
        :example => { 'afi' => 1, 'safi' => 134,
                      'nlris' => [{ 'rd' => [65000, 1], 'destination_prefix' => '203.0.113.0/24' }] } },
      { :afi => 2, :safi => 134, :name => 'flow_spec_vpn_ipv6',
        :description => 'IPv6 flow spec rules in a VPN: a route distinguisher and the components',
        :rfc => 'RFC 8956 section 2',
        :example => { 'afi' => 2, 'safi' => 134,
                      'nlris' => [{ 'rd' => [65000, 1],
                                    'destination_ipv6_prefix' => { 'prefix' => '2001:db8::/32' } }] } },
      { :afi => 16388, :safi => 71, :name => 'bgp_ls',
        :description => 'BGP-LS node, link and prefix NLRIs; one key names the NLRI type',
        :rfc => 'RFC 9552 section 5.2',
        :example => { 'afi' => 16388, 'safi' => 71, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'node' => { 'protocol_id' => 2, 'identifier' => 0,
                                                'tlvs' => [{ 'local_node_descriptors' =>
                                                             [{ 'autonomous_system' => 65000 }] }] } }] } },
      { :afi => 16388, :safi => 72, :name => 'bgp_ls_vpn',
        :description => 'BGP-LS NLRIs with a route distinguisher',
        :rfc => 'RFC 9552 section 5.2',
        :example => { 'afi' => 16388, 'safi' => 72, 'nexthop' => ['10.0.0.1'],
                      'nlris' => [{ 'node' => { 'protocol_id' => 2, 'identifier' => 0,
                                                'tlvs' => [{ 'local_node_descriptors' =>
                                                             [{ 'autonomous_system' => 65000 }] }] },
                                    'rd' => [65000, 1] }] } },
      { :afi => 1, :safi => 81, :name => 'unreachability_ipv4',
        :description => 'an IPv4 prefix reported unreachable, with its reporters; no next hop',
        :rfc => 'draft-tantsura-idr-unreachability-safi-06 section 3.2',
        :example => { 'afi' => 1, 'safi' => 81,
                      'nlris' => [{ 'prefix' => '192.0.2.0/24',
                                    'reporters' => [{ 'reporter' => { 'identifier' => '198.51.100.1', 'as' => 65001,
                                                                      'sub_tlvs' => [{ 'reason_code' => 3 }] } }] }] } },
      { :afi => 2, :safi => 81, :name => 'unreachability_ipv6',
        :description => 'an IPv6 prefix reported unreachable, with its reporters; no next hop',
        :rfc => 'draft-tantsura-idr-unreachability-safi-06 section 3.3',
        :example => { 'afi' => 2, 'safi' => 81,
                      'nlris' => [{ 'prefix' => '2001:db8::/32',
                                    'reporters' => [{ 'reporter' => { 'identifier' => '198.51.100.1', 'as' => 65001,
                                                                      'sub_tlvs' => [{ 'reason_code' => 3 }] } }] }] } },
    ].freeze

    def initialize(*args)
      @safi, @nexthops, @nlris, @path_id= 1, [], [], nil # default is ipv4/unicast
      @flags, @type = OPTIONAL, MP_REACH
      if args[0].is_a?(String) and args[0].is_packed?
        parse(*args)
      elsif args[0].is_a?(self.class)
        s = args.shift.encode
        parse(s, *args)
      elsif args[0].is_a?(Hash) and args.size==1
        set(*args)
      else
        raise ArgumentError, "invalid argument: #{args.inspect}"
      end
    end

    def nexthops
      @nexthops.collect { |nh| nh.nexthop }.join(", ")
    end

    def mp_reach
      "\n    AFI #{IANA.afi_s(afi)}, SAFI #{IANA.safi_s(safi)}" +
      "\n    nexthop: " + nexthops +
      (['']+ @nlris.collect { |nlri| nlri.to_s }).join("\n      ")
    end

    def to_s(method=:default)
      super(mp_reach, method)
    end
    def to_hash
      {:mp_reach=>super}
    end

    def parse(s,arg=false)

      @flags, @type, _, value = super(s)
      @afi, @safi, nh_len = value.slice!(0,4).unpack('nCC')

      case @afi
      when 3

        parse_iso_mapped_next_hops value.slice!(0,nh_len).is_packed
        value.slice!(0,1)

        if arg.respond_to?(:path_id?)
          path_id_flag = arg.path_id? :recv, @afi, @safi
        else
          path_id_flag = arg
        end

        while value.size>0
          path_id = value.slice!(0,4).unpack('N')[0]  if path_id_flag
          # The same question as the loop below, through the same
          # method. Flow spec never reaches this branch, since it is
          # AFI 1 and 2 and this is AFI 3, so nlri_size answers the
          # prefix arithmetic here exactly as the inline expression did.
          n = self.class.nlri_size(value, @afi, @safi)
          break if n.nil? || n <= 0
          @nlris << Nlri.factory(value.slice!(0,n), @afi, @safi, path_id)
        end

      else

        parse_next_hops value.slice!(0,nh_len).is_packed
        value.slice!(0,1)

        if arg.respond_to?(:path_id?)
          path_id_flag = arg.path_id? :recv, @afi, @safi
        else
          path_id_flag = arg
        end

        while value.size>0
          path_id = path_id_flag ? value.slice!(0,4).unpack('N')[0] : nil
          # The family says how long its NLRI is; see nlri_size. nil is
          # octets too short to hold a length field, so stop and let the
          # leftover below raise rather than loop.
          n = self.class.nlri_size(value, @afi, @safi)
          break if n.nil? || n <= 0
          @nlris << self.class.nlri_ntop(value.slice!(0,n), @afi, @safi, path_id)
        end
      end
      raise RuntimeError, "leftover afer parsing: #{value.unpack('H*')}" if value.size>0
    end
    
    def parse_iso_mapped_next_hops(s)
      raise ArgumentError, "ISO mapped next hops need AFI 3, not AFI #{@afi.inspect}" unless @afi == 3
      while s.size>0
        s.slice!(0,8) if (128..129)===@safi
        case s.slice(0,1).unpack('C')[0]
        when 0x47
          s.slice!(0,4)
          @nexthops << Iso_ip_mapped.new(Prefix.new_ntop([32,s.slice!(0,4)].pack('Ca*'),1).to_s)
        when 0x35
          s.slice!(0,3)
          @nexthops << Iso_ip_mapped.new(Prefix.new_ntop([128,s.slice!(0,16)].pack('Ca*'),2).to_s)
        else
          # RFC 4760 section 3 leaves the next hop format to the AFI. For
          # AFI 3 it is an IP address in an NSAP: IDP 0x47 (ICP 0006) for
          # IPv4 and IDP 0x35 for IPv6.
          raise ArgumentError, "unknown ISO mapped next hop, IDP 0x#{s.slice(0,1).unpack('H2')[0]}, expected 0x47 (IPv4) or 0x35 (IPv6)"
        end
        # skip magic
        s.slice!(0,1)
      end
    end
    
    def parse_next_hops(s)
      # RFC 8950 section 3: for AFI 1 the Length of Next Hop Address tells
      # the next hop type. 16 or 32 octets (SAFI 1, 2, 4), or 24 or 48
      # octets (SAFI 128, 129), is an IPv6 next hop: a global address,
      # then an optional link-local one.
      #
      # **Under AFI 2 a VPN next hop is IPv6 by RFC 4659 and not by RFC
      # 8950.** RFC 4659 section 3.2.1.1 makes it a VPN-IPv6 address with
      # an RD of zero, and section 3.2.1.2 writes an IPv4 next hop the
      # same way as an IPv4-mapped IPv6 address, so both are 24 octets,
      # or 48 with a link-local address. Before this only AFI 1 asked the
      # length, and a 24-octet next hop under AFI 2 SAFI 128 was read as
      # two VPN-IPv4 addresses, 2001:db8::1 coming back as "32.1.13.184,
      # 0.0.0.1". The octets replayed either way, so only the meaning was
      # wrong. A 12-octet field under AFI 2 is still read as one VPN-IPv4
      # address, which is what bgp4r builds when handed an IPv4 address.
      ipv6_nh = (@afi == 1 || [128, 129].include?(@safi)) && ipv6_nexthop_length?(s.size)
      while s.size>0
        case @safi
        # SAFI 133 and 134 are here because RFC 8955 section 4 says "the
        # Length of the Next-Hop Network Address MUST be set to 0. The
        # Network Address of the Next-Hop field MUST be ignored." A sender
        # that writes 0 never reaches this loop, so the only way in is a
        # sender breaking that MUST, and ignoring the field must not mean
        # refusing the attribute: before this bgp4r raised here, so a
        # flowspec UPDATE with any next hop at all came back as an
        # Attr::Raw with a Gap and its components were never read.
        # Reading it as an address rather than discarding it is what keeps
        # encode byte for byte and keeps the hash able to rebuild it, the
        # same reason a reserved field is kept and echoed elsewhere.
        # Nothing here claims RFC 8950 applies to flowspec, so
        # ipv6_nexthop_length? is left alone and a length no address fits
        # behaves as it does for every other SAFI.
        # SAFI 81 has no next hop (draft-tantsura-idr-unreachability-
        # safi-06 Appendix B.1), so one that arrives is read as flow
        # spec's is: AFI 1 or 2, by its length.
        when 1,2,4,133,134,IANA::SAFI::UNREACHABILITY_INFORMATION
          case @afi
          when 1
            if ipv6_nh
              @nexthops << Prefix.new_ntop([128,s.slice!(0,16)].pack('Ca*'),2)
            else
              @nexthops << Prefix.new_ntop([32,s.slice!(0,4)].pack('Ca*'),1)
            end
          when 2
            @nexthops << Prefix.new_ntop([128,s.slice!(0,16)].pack('Ca*'),2)
          when 3
            raise "TBD"
          else 
            raise "SHOULD NOT BE HERE ...."
          end
        when 128,129
          if ipv6_nh
            # RD of 8 zero octets, then the IPv6 address (RFC 8950 section 3).
            @nexthops << Vpn.new([64+128,s.slice!(0,24)].pack('Ca*'), 2)
          else
            @nexthops << Vpn.new([64+32,s.slice!(0,12)].pack('Ca*'))
          end
        when IANA::SAFI::EVPN, IANA::SAFI::ROUTE_TARGET_CONSTRAINTS,
             IANA::SAFI::MCAST_VPN
          # Three families whose next hop is read by its length alone,
          # and they arrive at that from three different directions, so
          # all three sentences are here rather than one standing in for
          # the others.
          #
          # RFC 7432 section 14: "The Next Hop field of the MP_REACH_NLRI
          # attribute of the route MUST be set to the IPv4 or IPv6
          # address of the advertising PE." **For EVPN the length says
          # which because the AFI cannot.** For SAFI 1 and 2 the AFI is 1
          # or 2 and the case above reads it off that; EVPN's AFI is 25
          # for both families, so the only thing telling an IPv4 next hop
          # from an IPv6 one is a field of 4 octets or 16.
          #
          # RFC 4684 section 4: the field "shall be interpreted as an
          # IPv4 address whenever the length of NextHop address is 4
          # octets, and as a IPv6 address whenever the length of the
          # NextHop address is 16 octets." **For RT-constrain the AFI
          # could have said, and the RFC says to use the length anyway.**
          # Its AFI is 1, so the case above would have read every next
          # hop as IPv4 and a 16-octet field as four of them. Do not read
          # the 16-octet half as RFC 8950 arriving at the same answer:
          # ipv6_nexthop_length? answers false for SAFI 132, nothing
          # claims RFC 8950 applies here, and section 4 is first hand.
          #
          # **For MCAST-VPN an RFC says in so many words not to use the
          # AFI**, which is the strongest of the three and comes from a
          # document the plan for this family had missed. RFC 6515,
          # "IPv4 and IPv6 Infrastructure Addresses in BGP Updates for
          # Multicast VPN", February 2012, whose header says
          # `Updates: 6514`. Section 1.1: the PE address family "MUST
          # NOT be inferred from the AFI field", because AFI 1 or 2 says
          # what the **customer** multicast addresses are and nothing
          # about the provider's own. Section 2 item 1, on the next hop:
          # "it is always clear whether the address is an IPv4 address
          # (length is 4) or an IPv6 address (length is 16)." So where
          # RT-constrain's AFI could have answered and the RFC prefers
          # the length, here using the AFI is forbidden outright.
          #
          # Section 2 item 1 also gives this family the one receive side
          # rule either document has: a length that is neither 4 nor 16
          # makes the MP_REACH_NLRI "incorrect", handled per section 7
          # of RFC 4760. That is validation.rb's business and not this
          # method's, which keeps what it is given either way.
          #
          # So ipv6_nexthop_length? is left alone for all three. A field too
          # short for either reads as IPv4 and Prefix pads it out, which
          # is exactly what SAFI 1 already does with a short next hop.
          # Consistent with the library rather than a new rule, and it
          # ends the loop either way.
          if s.size >= 16
            @nexthops << Prefix.new_ntop([128,s.slice!(0,16)].pack('Ca*'),2)
          else
            @nexthops << Prefix.new_ntop([32,s.slice!(0,4)].pack('Ca*'),1)
          end
        when IANA::SAFI::BGP_LS, IANA::SAFI::BGP_LS_VPN
          # RFC 9552 section 5.5, and this is the **three-way** rule
          # where the three families above are two-way: "The Length
          # field of the next-hop address will specify the next-hop
          # address family. If the next-hop length is 4, then the next
          # hop is an IPv4 address; if the next-hop length is 16, then
          # it is a global IPv6 address; and if the next-hop length is
          # 32, then there is one global IPv6 address followed by an
          # IPv6 link-local address."
          #
          # So 32 octets is RFC 2545's two-address form, read by this
          # loop turning twice, which is what it already does for
          # SAFI 1, 2 and 4 under RFC 8950. **This is the first family
          # to ask for it under an AFI other than 1**, and the AFI is
          # 16388 here, so ipv6_nexthop_length? could not have answered:
          # it keys on the SAFI and answers false for these two, and
          # nothing claims RFC 8950 applies to BGP-LS.
          #
          # Which family the session is does not decide it either.
          # Section 5.5: "BGP link-state information for both IPv4 and
          # IPv6 networks can be carried over either an IPv4 BGP
          # session or an IPv6 BGP session", with the next hop a SHOULD
          # on the session's own family rather than on the networks
          # described. So the length is the only discriminator, as for
          # EVPN, RT-constrain and MCAST-VPN, with one more case.
          #
          # **SAFI 72 prepends one Route Distinguisher to the whole
          # next hop, not one per address, and that differs from SAFI
          # 128 and 129.** Section 5.5: "For VPN Subsequent Address
          # Family Identifier (SAFI), as per custom, an 8-byte Route
          # Distinguisher set to all zero is prepended to the next
          # hop." Prepended to the next hop, singular, so the lengths
          # are 12, 24 and 40 and the 40-octet form is 8 + 16 + 16 with
          # one RD. Where RFC 8950 gives SAFI 128 and 129 lengths of 24
          # or 48, repeating the RD per address, which is why
          # ipv6_nexthop_length? lists 48 and this arm does not reuse
          # it. The 12, 24 and 40 arithmetic is this reader's from that
          # one sentence and not a list section 5.5 gives; the sentence
          # itself is verbatim, and RFC 7752 section 3.4, which RFC
          # 9552 obsoletes, carries it word for word.
          #
          # A Vpn writes its own zero RD in encode_next_hop and a
          # Prefix writes none, so one Vpn then one bare Prefix is what
          # replays a 40-octet field byte for byte. nexthop_klass does
          # the same split on the build side.
          if @safi == IANA::SAFI::BGP_LS_VPN && @nexthops.empty?
            # The first address of a VPN next hop carries the RD.
            if s.size >= 24
              @nexthops << Vpn.new([64+128,s.slice!(0,24)].pack('Ca*'), 2)
            else
              @nexthops << Vpn.new([64+32,s.slice!(0,12)].pack('Ca*'))
            end
          elsif s.size >= 16
            @nexthops << Prefix.new_ntop([128,s.slice!(0,16)].pack('Ca*'),2)
          else
            # A field too short for either reads as IPv4 and Prefix pads
            # it out, which is what SAFI 1 already does with a short
            # next hop. Consistent with the library rather than a new
            # rule, and it ends the loop either way.
            @nexthops << Prefix.new_ntop([32,s.slice!(0,4)].pack('Ca*'),1)
          end
        else
          raise RuntimeError, "cannot parse nexthop for safi #{@safi}"
        end
      end
    end

    def ipv6_nexthop_length?(len)
      case @safi
      when 1,2,4     ; len == 16 || len == 32
      when 128,129   ; len == 24 || len == 48
      else
        false
      end
    end
    
    def encode(what=:mp_reach)
      case what
      when :mp_reach
        nexthops = @nexthops.collect { |nh| nh.encode_next_hop(safi) }.join
        nlris =  @nlris.collect { |n| n.encode }.join
        super([afi, @safi, nexthops.size, nexthops, 0, nlris ].pack('nCCa*Ca*'))
      when :mp_unreach
        super([afi, @safi, @nlris.collect { |n| n.encode }.join].pack('nCa*'))
      end
    end
    
    def new_unreach
      s = encode(:mp_unreach)
      s[1]= [MP_UNREACH].pack('C')
      Mp_unreach.new(s)
    end
    
    private
    
    def nexthop_klass(afi, safi, nh, index=0)
      case afi
      when 3
        ::BGP::const_get('Iso_ip_mapped')
      else
        case safi
        when 1,2,4
          if afi==2 &&  IPAddr.new(nh).ipv4?
            ::BGP::const_get('Ipv4_mapped')
          else
            ::BGP::const_get('Prefix')
          end
        when 128,129
          ::BGP::const_get('Vpn')
        when IANA::SAFI::EVPN, IANA::SAFI::ROUTE_TARGET_CONSTRAINTS,
             IANA::SAFI::MCAST_VPN
          # RFC 7432 section 14 wants the advertising PE's own IPv4 or
          # IPv6 address, RFC 4684 section 4 takes either too, and RFC
          # 6515 section 2 item 1 says the same for MCAST-VPN, so this
          # is an ordinary Prefix and the address the caller gave
          # decides the family. No Ipv4_mapped branch as SAFI 1 and 2
          # have: that one exists because an IPv4 next hop under AFI 2
          # is written as an IPv4-mapped IPv6 address, and none of
          # these families writes one. EVPN's AFI is 25 either way, and
          # RT-constrain's is 1 while still taking an IPv6 next hop,
          # which is section 4's own sentence and not AFI 2.
          #
          # **For MCAST-VPN that is not an analogy but a citation.** RFC
          # 6515 section 1.1 names RFC 4659 and RFC 4798, which did
          # require an IPv4 PE address to be written as a mapped address
          # in a route carrying IPv6 customer addresses, and says of
          # that: "This document does not use that approach." So an
          # MCAST-VPN next hop under AFI 2 is still a plain 4-octet IPv4
          # address when that is what the PE has.
          ::BGP::const_get('Prefix')
        when IANA::SAFI::BGP_LS
          # RFC 9552 section 5.5 takes an IPv4 address, a global IPv6
          # one, or a global IPv6 one followed by a link-local IPv6
          # address, so this is an ordinary Prefix and the address the
          # caller gave decides the family. Two addresses give the
          # 32-octet form, which is RFC 2545's and which parse_next_hops
          # reads by turning its loop twice. No Ipv4_mapped branch, for
          # the reason the three families above record: nothing here
          # writes an IPv4 address as a mapped IPv6 one.
          ::BGP::const_get('Prefix')
        when IANA::SAFI::BGP_LS_VPN
          # **Only the first address is a Vpn, and that is section 5.5's
          # sentence rather than a convenience.** "an 8-byte Route
          # Distinguisher set to all zero is prepended to the next hop",
          # prepended to the next hop and not to each address, so a
          # two-address VPN next hop is 8 + 16 + 16 and carries one RD.
          # Vpn#encode_next_hop writes a zero RD and the address;
          # Prefix#encode_next_hop writes the address alone. So Vpn then
          # Prefix gives 40 octets, where Vpn twice would give 48, which
          # is what RFC 8950 asks for under SAFI 128 and 129 and is
          # wrong here.
          index.zero? ? ::BGP::const_get('Vpn') : ::BGP::const_get('Prefix')
        when 133,134,IANA::SAFI::UNREACHABILITY_INFORMATION
          # SAFI 81 is the same case: draft-tantsura-idr-unreachability-
          # safi-06 Appendix B.1 sends Next Hop Length 0.
          #
          # RFC 8955 section 4 wants the length set to 0, so a flowspec
          # MP_REACH is normally built with no :nexthop at all and encode
          # writes 0 on its own. One given anyway is honoured rather than
          # refused: Conventions says building never validates, because
          # putting a field on the wire that the RFC forbids is the
          # negative test the library exists for.
          ::BGP::const_get('Prefix')
        else
          raise ArgumentError, "no next hop class for AFI #{afi.inspect} SAFI #{safi.inspect}"
        end
      end
    end
    
  end

  Attr.register(ATTR::MP_REACH, Mp_reach, :mp_reach, session: :path_id)

end

load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
