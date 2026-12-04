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


require 'bgp/srv6'
require 'ipaddr'

module BGP

  # The SRv6 Service TLVs of the Prefix-SID attribute, RFC 9252:
  #
  #   Prefix_sid.new(
  #     Prefix_sid::Srv6_l3_service.new(
  #       Prefix_sid::Srv6_sid_information.new('fc00:0:1::', 'End.DT4',
  #         Prefix_sid::Srv6_sid_structure.new(32, 16, 16, 0, 16, 48))))
  #   Prefix_sid.new(:srv6_l3_service => {:sub_tlvs => [{:sid_information =>
  #     {:sid => 'fc00:0:1::', :behavior => 'End.DT4',
  #      :structure => {:block => 32, :node => 16, :function => 16}}}]})
  #
  # The three levels share Prefix_sid::Tlv's framing, a 1 octet type and
  # a 2 octet length counting the value (sections 2, 3 and 3.2), so a
  # type no class reads is a plain Tlv at every level, kept and written
  # back as it came. Section 2 asks for that: unrecognized sub-TLVs and
  # sub-sub-TLVs "SHOULD be propagated further", and "all Reserved fields
  # in the TLV, Sub-TLV, or Sub-Sub-TLV MUST be propagated unchanged",
  # so every RESERVED octet and the Flags octet are kept and echoed.
  # Nothing is checked when building; the findings of section 7 are
  # validation.rb's.
  class Prefix_sid < Attr

    # RFC 9252 section 8.1. Type 4 "previously corresponded to the
    # SRv6-VPN SID TLV ... It was deprecated", so it has no class.
    SRV6_VPN_DEPRECATED = 4
    SRV6_L3_SERVICE     = 5
    SRV6_L2_SERVICE     = 6

    # One TLV of a list at any of the three levels: the registered class
    # when it reads the octets and writes back exactly them, a plain Tlv
    # otherwise. The same rule Flow_spec applies to its components, so a
    # Length that is short for its class cannot invent fields. Today no
    # class here reaches the comparison with octets it cannot write
    # back: a SID Structure refuses any size but 6, a SID Information
    # under 21 and a Service TLV with no RESERVED octet raise, and both
    # keep what follows their fields as a tail. A sabotage that drops
    # the comparison moves no test, measured; it stays for the next
    # class, as Fib's :no_next_hop branch stays.
    def self.read_tlv(type, body, registry)
      klass = registry[type]
      if klass
        obj = begin
          klass.new(body.dup.is_packed)
        rescue ArgumentError, TypeError, NoMethodError
          nil
        end
        return obj if obj && obj.encode == [type, body.size].pack('Cn') + body
      end
      Tlv.new(type, body)
    end

    # The TLVs of a list: [tlvs, tail], the tail the octets after the
    # last whole one, nil when there are none.
    def self.read_tlv_list(s, registry)
      tlvs, i = [], 0
      while i < s.size
        return [tlvs, s.byteslice(i, s.size - i).b] if s.size - i < 3
        type = s.getbyte(i)
        len = s.byteslice(i + 1, 2).unpack1('n')
        return [tlvs, s.byteslice(i, s.size - i).b] if i + 3 + len > s.size
        tlvs << read_tlv(type, s.byteslice(i + 3, len), registry)
        i += 3 + len
      end
      [tlvs, nil]
    end

    # A list entry from a hash: a registered class's own key, or the
    # {:type, :value} of a plain Tlv.
    def self.tlv_from_hash(h, registry)
      klass = registry.values.find { |k| h.key?(k::KEY) }
      klass ? klass.new(h) : Tlv.new(h)
    end

    # RFC 9252 section 3.2.1, the SRv6 SID Structure Sub-Sub-TLV: six
    # one-octet lengths in bits, "a total length of 6 octets".
    #
    #   Srv6_sid_structure.new(32, 16, 16, 0, 16, 48)
    #   Srv6_sid_structure.new(:block => 32, :node => 16, :function => 16)
    class Srv6_sid_structure < Tlv
      TYPE = 1
      KEY = :structure
      FIELDS = %i[block node function argument transposition_length transposition_offset].freeze

      attr_reader(*FIELDS)

      def initialize(*args)
        if args.size == 1 and args[0].is_a?(Hash)
          h = args[0].key?(KEY) ? args[0][KEY] : args[0]
          args = FIELDS.collect { |f| h[f].to_i }
        elsif args.size == 1 and args[0].is_a?(self.class)
          args = [args[0].value]
        end
        if args.size == 1 and args[0].is_a?(String)
          # Exactly six: more would ride in the value with no field to show
          # them, so such octets stay a plain Tlv.
          raise ArgumentError, "a SID Structure is 6 octets, not #{args[0].size}" if args[0].size != 6
          vals = args[0].unpack('C6')
          super(TYPE, args[0])
        else
          vals = FIELDS.each_index.collect { |i| args[i].to_i }
          super(TYPE, vals.pack('C6'))
        end
        FIELDS.zip(vals) { |f, v| instance_variable_set("@#{f}", v) }
      end

      # A Transposition Length of 0 "indicates nothing is transposed".
      def transposed?
        @transposition_length != 0
      end

      def to_s
        s = "structure #{@block}/#{@node}/#{@function}/#{@argument}"
        transposed? ? s + ", transposition #{@transposition_length} at #{@transposition_offset}" : s
      end

      def to_hash
        { KEY => FIELDS.collect { |f| [f, send(f)] }.to_h }
      end
    end

    # RFC 9252 section 3.1, the SRv6 SID Information Sub-TLV: RESERVED1,
    # the SID, the Service SID Flags, the Endpoint Behavior, RESERVED2,
    # then Sub-Sub-TLVs.
    #
    #   Srv6_sid_information.new('fc00:0:1:1::', 'End.DT46')
    #   Srv6_sid_information.new('fc00:0:1::', 19, [32, 16, 16, 0, 16, 48])
    #
    # A String argument first is the SID as text; the value octets read
    # off the wire are recognised by their is_packed? mark, which
    # docs/building-objects.md explains.
    class Srv6_sid_information < Tlv
      TYPE = 1
      KEY = :sid_information
      # Section 7: "The Sub-TLV Length is less than 21" is malformed.
      FIXED = 21
      SUB_SUB_TLVS = { Srv6_sid_structure::TYPE => Srv6_sid_structure }.freeze

      attr_reader :sid, :behavior, :flags, :reserved1, :reserved2, :sub_sub_tlvs, :tail

      OPTIONS = %i[flags reserved1 reserved2].freeze

      # The options are keywords, so its own hash given as a bare
      # literal, new(:sid_information => {...}), arrives as keywords too;
      # a keyword that is not an option means the hash form.
      def initialize(*args, **kw)
        if args.empty? and !(kw.keys - OPTIONS).empty?
          args, kw = [kw], {}
        end
        flags, reserved1, reserved2 = kw[:flags] || 0, kw[:reserved1] || 0, kw[:reserved2] || 0
        args = [args[0].value.dup.is_packed] if args.size == 1 and args[0].is_a?(self.class)
        if args.size == 1 and args[0].is_a?(String) and args[0].is_packed?
          parse(args[0])
        elsif args.size == 1 and args[0].is_a?(Hash)
          from_hash(args[0].key?(KEY) ? args[0][KEY] : args[0])
        else
          sid, behavior, *rest = args
          @sid = IPAddr.new(sid.to_s).to_s
          @behavior = Srv6.behavior(behavior || 0)
          @flags, @reserved1, @reserved2 = flags, reserved1, reserved2
          @sub_sub_tlvs = rest.collect do |r|
            case r
            when Tlv   then r
            when Array then Srv6_sid_structure.new(*r)
            when Hash  then Prefix_sid.tlv_from_hash(r, SUB_SUB_TLVS)
            else raise ArgumentError, "not a Sub-Sub-TLV: #{r.inspect}"
            end
          end
        end
        super(TYPE, build_value)
      end

      def behavior_name
        Srv6.behavior_name(@behavior)
      end

      # The first SID Structure, or nil.
      def structure
        @sub_sub_tlvs.find { |t| t.is_a?(Srv6_sid_structure) }
      end

      def transposed?
        st = structure
        st ? st.transposed? : false
      end

      # The whole SID, with the bits section 4 moved into the label field
      # put back from +label+: the 20-bit Label Value, or with width 24
      # an EVPN route's whole 24-bit field (section 6: "This 24-bit field
      # carries the whole or a portion of the Function part"). The SID as
      # sent when nothing is transposed.
      def sid_with(label, width: 20)
        st = structure
        return @sid unless st && st.transposed?
        Srv6.compose(@sid, st.transposition_offset, st.transposition_length, label.to_i, width: width)
      end

      def to_s
        s = "SID #{@sid} #{behavior_name || "behavior #{@behavior}"}"
        s += " flags 0x%02x" % @flags unless @flags.zero?
        @sub_sub_tlvs.each { |t| s += ", #{t}" }
        s
      end

      # The SID, the behaviour by name, and the structure. The rest only
      # when it is unusual: a Flags or RESERVED octet that arrived set, a
      # list that is not one SID Structure alone, a tail. Same rule as
      # :bits and :tail elsewhere.
      def to_hash
        h = { :sid => @sid, :behavior => Srv6.behavior_key(@behavior) }
        h[:flags] = @flags unless @flags.zero?
        h[:reserved1] = @reserved1 unless @reserved1.zero?
        h[:reserved2] = @reserved2 unless @reserved2.zero?
        if @sub_sub_tlvs.size == 1 and @sub_sub_tlvs[0].is_a?(Srv6_sid_structure)
          h = h.merge(@sub_sub_tlvs[0].to_hash)
        elsif !@sub_sub_tlvs.empty?
          h[:sub_sub_tlvs] = @sub_sub_tlvs.collect(&:to_hash)
        end
        h[:tail] = @tail.unpack1('H*') if @tail
        { KEY => h }
      end

      private

      def build_value
        [@reserved1].pack('C') + IPAddr.new(@sid).hton + [@flags, @behavior, @reserved2].pack('CnC') +
          @sub_sub_tlvs.collect(&:encode).join + (@tail || '')
      end

      def parse(s)
        raise ArgumentError, "a SID Information Sub-TLV needs #{FIXED} octets, not #{s.size}" if s.size < FIXED
        @reserved1 = s.getbyte(0)
        @sid = IPAddr.new_ntoh(s.byteslice(1, 16)).to_s
        @flags, @behavior, @reserved2 = s.byteslice(17, 4).unpack('CnC')
        @sub_sub_tlvs, @tail = Prefix_sid.read_tlv_list(s.byteslice(FIXED, s.size - FIXED), SUB_SUB_TLVS)
      end

      def from_hash(h)
        @sid = IPAddr.new(h[:sid].to_s).to_s
        @behavior = Srv6.behavior(h[:behavior] || 0)
        @flags, @reserved1, @reserved2 = h[:flags].to_i, h[:reserved1].to_i, h[:reserved2].to_i
        @sub_sub_tlvs = if h[:sub_sub_tlvs]
                          h[:sub_sub_tlvs].collect { |t| Prefix_sid.tlv_from_hash(t, SUB_SUB_TLVS) }
                        elsif h[:structure]
                          [Srv6_sid_structure.new(h[:structure])]
                        else
                          []
                        end
        @tail = h[:tail] ? [h[:tail]].pack('H*') : nil
      end
    end

    # RFC 9252 section 2, figure 1: the SRv6 Service TLVs, a RESERVED
    # octet then an unordered list of SRv6 Service Sub-TLVs. Type 5 and
    # type 6 are one layout, so one class with a TYPE each.
    class Srv6_service < Tlv
      SUB_TLVS = { Srv6_sid_information::TYPE => Srv6_sid_information }.freeze

      attr_reader :reserved, :sub_tlvs, :tail

      #   new(sub_tlv, ...), new(sub_tlv, ..., reserved: n), the value
      #   octets, its own hash or the value under its key, or another
      #   instance.
      # reserved: is a keyword, so its own hash as a bare literal arrives
      # as keywords; any other keyword means the hash form.
      def initialize(*args, **kw)
        if args.empty? and !(kw.keys - [:reserved]).empty?
          args, kw = [kw], {}
        end
        reserved = kw[:reserved] || 0
        args = [args[0].value] if args.size == 1 and args[0].is_a?(self.class)
        if args.size == 1 and args[0].is_a?(String)
          s = args[0]
          raise ArgumentError, 'an SRv6 Service TLV needs its RESERVED octet' if s.empty?
          @reserved = s.getbyte(0)
          @sub_tlvs, @tail = Prefix_sid.read_tlv_list(s.byteslice(1, s.size - 1), SUB_TLVS)
        elsif args.size == 1 and args[0].is_a?(Hash)
          h = args[0].key?(self.class::KEY) ? args[0][self.class::KEY] : args[0]
          @reserved = h[:reserved].to_i
          @sub_tlvs = [h[:sub_tlvs]].flatten.compact.collect { |t| Prefix_sid.tlv_from_hash(t, SUB_TLVS) }
          @tail = h[:tail] ? [h[:tail]].pack('H*') : nil
        else
          @reserved = reserved
          @sub_tlvs = args.each do |a|
            raise ArgumentError, "not a Sub-TLV: #{a.inspect}" unless a.is_a?(Tlv)
          end
          @tail = nil
        end
        super(self.class::TYPE, [@reserved].pack('C') + @sub_tlvs.collect(&:encode).join + (@tail || ''))
      end

      # The first SID Information Sub-TLV, or nil. Section 3.1: "When
      # multiple SRv6 SID Information Sub-TLVs are present, the ingress
      # PE SHOULD use the SRv6 SID from the first instance".
      def sid_information
        @sub_tlvs.find { |t| t.is_a?(Srv6_sid_information) }
      end

      def to_s
        "#{self.class::NAME}: " + @sub_tlvs.collect(&:to_s).join(', ')
      end

      def to_hash
        h = { :sub_tlvs => @sub_tlvs.collect(&:to_hash) }
        h[:reserved] = @reserved unless @reserved.zero?
        h[:tail] = @tail.unpack1('H*') if @tail
        { self.class::KEY => h }
      end
    end

    class Srv6_l3_service < Srv6_service
      TYPE = SRV6_L3_SERVICE
      KEY = :srv6_l3_service
      NAME = 'SRv6 L3 Service'
    end

    class Srv6_l2_service < Srv6_service
      TYPE = SRV6_L2_SERVICE
      KEY = :srv6_l2_service
      NAME = 'SRv6 L2 Service'
    end

    TLVS = { SRV6_L3_SERVICE => Srv6_l3_service, SRV6_L2_SERVICE => Srv6_l2_service }.freeze

    # The first SRv6 L3 Service TLV, or nil. RFC 9252 section 7: "If
    # multiple instances of the SRv6 L3 Service TLV are encountered, all
    # but the first instance MUST be ignored."
    def srv6_l3_service
      @tlvs.find { |t| t.is_a?(Srv6_l3_service) }
    end

    # The first SRv6 L2 Service TLV, or nil, by the same rule.
    def srv6_l2_service
      @tlvs.find { |t| t.is_a?(Srv6_l2_service) }
    end

  end

end
