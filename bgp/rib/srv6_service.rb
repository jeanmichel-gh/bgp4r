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

require 'bgp4r'
require 'bgp/srv6'

module BGP
  module Rib

    # The SRv6 service a received VPN route asks for: RFC 9252, as
    # docs/design/srv6-services.md "Receiving" reads it.
    #
    # sid is the whole SID, put back together when part of it travelled
    # in the label field (section 4); behavior the Endpoint Behavior's
    # number; structure the SID Structure as a Hash of its six lengths,
    # or nil; transposed whether the label field carried bits of the SID.
    # invalid says why the path may not be used, or is nil.
    #
    # **Invalid is not malformed.** Section 7 sends a malformed Service
    # TLV to treat-as-withdraw, which validation.rb reports; what is here
    # is the other half of that section, a TLV that is well formed and
    # cannot be used, which makes the path ineligible for best path
    # selection and is not an RFC 7606 action at all.
    # A class over a Struct and not Struct.new with a block: a constant
    # in that block would land in Rib, the block's lexical scope.
    class Srv6Service < Struct.new(:sid, :behavior, :structure, :transposed, :invalid)

      # Section 3.2.1: a Transposition Length "MUST be less than or equal
      # to 20" for a label field of RFC 8277, whose Label Value is 20 bits.
      LABEL_BITS = 20
      # Section 6: EVPN's label fields are 24 bits, and "the Transposition
      # Length MUST be less than or equal to 24 and less than or equal to
      # the FL".
      EVPN_LABEL_BITS = 24

      # Behaviours that take no argument, so a SID of theirs with an
      # Argument length is one this cannot be sure how to use. RFC 8986
      # section 4: End.DX6, End.DX4, End.DT6, End.DT4 and End.DT46 each
      # read no Arg. These are the five an L3 service names (sections 5.1
      # to 5.4); a known behaviour outside them is left alone rather than
      # judged from a reading of every behaviour's text.
      NO_ARGUMENT = [16, 17, 18, 19, 20].freeze

      def ok? ; invalid.nil? ; end

      def behavior_name
        Srv6.behavior_name(behavior)
      end

      # show.vpn's srv6: { sid, behavior, structure, transposed }, and
      # invalid only when there is something to say.
      def to_h
        h = { 'sid' => sid, 'behavior' => Srv6.behavior_key(behavior), 'structure' => structure,
              'transposed' => transposed }
        h['invalid'] = invalid if invalid
        h
      end

      # The service pa asks for, or nil when pa has no SRv6 L3 Service
      # TLV: such a route goes over MPLS or GRE as before. labels the
      # route's label values, top first, of which the first is the one a
      # transposition fills (section 4: "the MPLS Label field").
      #
      # Sections 3.1 and 7: only the first L3 Service TLV counts, and
      # only its first SID Information sub-TLV is read here.
      #
      # With l2, the SRv6 L2 Service TLV an EVPN route carries instead
      # (section 6), and labels the route's 24-bit field: Label1 for type
      # 2, the PMSI Tunnel's label for type 3. The same rules, the same
      # first-instance-only reading (section 7), and 24 bits for 20.
      def self.of(pa, labels, l2: false)
        return nil unless pa && pa.has?(BGP::Prefix_sid)
        psid = pa[BGP::Prefix_sid]
        tlv = (l2 ? psid.srv6_l2_service : psid.srv6_l3_service) or return nil
        info = tlv.sid_information
        return new(nil, nil, nil, false, "an SRv6 #{l2 ? 'L2' : 'L3'} Service TLV with no SID Information") unless info
        st = info.structure
        h = st && structure_hash(st)
        transposed = !!(st && st.transposed?)
        width = l2 ? EVPN_LABEL_BITS : LABEL_BITS
        why = invalid(info, st, labels, width)
        sid = !why && transposed ? info.sid_with(Array(labels).first, width: width) : info.sid
        new(sid, info.behavior, h, transposed, why)
      end

      # Why info, with its structure st, cannot be used, or nil. Section
      # 7's conditions, and section 3.2.1's for the Argument. width is
      # the label field's, 20 or EVPN's 24.
      def self.invalid(info, st, labels, width = LABEL_BITS)
        if st
          sum = st.block + st.node + st.function + st.argument
          return "the SID Structure's lengths add up to #{sum} bits, more than 128 (section 7)" if sum > 128
          if st.transposed?
            if st.transposition_length > width
              return "a Transposition Length of #{st.transposition_length}, more than #{width} (section 7)"
            end
            if st.transposition_offset + st.transposition_length > sum
              return "Transposition Offset #{st.transposition_offset} and Length #{st.transposition_length} " \
                     "go past the SID's #{sum} bits (section 7)"
            end
            return 'a transposed SID on a route with no label field (section 7)' if Array(labels).empty?
          end
          if st.argument != 0
            name = Srv6.behavior_name(info.behavior)
            return "an Argument of #{st.argument} bits with behaviour #{info.behavior}, which is not known (section 3.2.1)" unless name
            return "an Argument of #{st.argument} bits with #{name}, which takes none (section 3.2.1)" if NO_ARGUMENT.include?(info.behavior)
          end
        end
        nil
      end

      def self.structure_hash(st)
        { 'block' => st.block, 'node' => st.node, 'function' => st.function, 'argument' => st.argument,
          'transposition_length' => st.transposition_length, 'transposition_offset' => st.transposition_offset }
      end
      private_class_method :structure_hash
    end

  end
end
