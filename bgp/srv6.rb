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


require 'ipaddr'

module BGP

  # SRv6 facts the BGP codec shares: the Endpoint Behavior registry and
  # the transposition arithmetic of RFC 9252 sections 3.2.1 and 4.
  # docs/design/srv6-services.md is the design.
  module Srv6

    # The "SRv6 Endpoint Behaviors" registry: RFC 8986 section 10.2.2's
    # initial registrations and RFC 9800 section 12.1's, the unassigned
    # and reserved rows left out. Generated from the two RFCs' own
    # tables rather than typed. isis keeps the same registry
    # (ISIS::Srv6::BEHAVIORS); a copy until the two share a gem.
    BEHAVIORS = {
      1     => "End",                                        # RFC 8986
      2     => "End with PSP",                               # RFC 8986
      3     => "End with USP",                               # RFC 8986
      4     => "End with PSP & USP",                         # RFC 8986
      5     => "End.X",                                      # RFC 8986
      6     => "End.X with PSP",                             # RFC 8986
      7     => "End.X with USP",                             # RFC 8986
      8     => "End.X with PSP & USP",                       # RFC 8986
      9     => "End.T",                                      # RFC 8986
      10    => "End.T with PSP",                             # RFC 8986
      11    => "End.T with USP",                             # RFC 8986
      12    => "End.T with PSP & USP",                       # RFC 8986
      14    => "End.B6.Encaps",                              # RFC 8986
      15    => "End.BM",                                     # RFC 8986
      16    => "End.DX6",                                    # RFC 8986
      17    => "End.DX4",                                    # RFC 8986
      18    => "End.DT6",                                    # RFC 8986
      19    => "End.DT4",                                    # RFC 8986
      20    => "End.DT46",                                   # RFC 8986
      21    => "End.DX2",                                    # RFC 8986
      22    => "End.DX2V",                                   # RFC 8986
      23    => "End.DT2U",                                   # RFC 8986
      24    => "End.DT2M",                                   # RFC 8986
      27    => "End.B6.Encaps.Red",                          # RFC 8986
      28    => "End with USD",                               # RFC 8986
      29    => "End with PSP & USD",                         # RFC 8986
      30    => "End with USP & USD",                         # RFC 8986
      31    => "End with PSP, USP & USD",                    # RFC 8986
      32    => "End.X with USD",                             # RFC 8986
      33    => "End.X with PSP & USD",                       # RFC 8986
      34    => "End.X with USP & USD",                       # RFC 8986
      35    => "End.X with PSP, USP & USD",                  # RFC 8986
      36    => "End.T with USD",                             # RFC 8986
      37    => "End.T with PSP & USD",                       # RFC 8986
      38    => "End.T with USP & USD",                       # RFC 8986
      39    => "End.T with PSP, USP & USD",                  # RFC 8986
      43    => "End with NEXT-CSID",                         # RFC 9800
      44    => "End with NEXT-CSID & PSP",                   # RFC 9800
      45    => "End with NEXT-CSID & USP",                   # RFC 9800
      46    => "End with NEXT-CSID, PSP & USP",              # RFC 9800
      47    => "End with NEXT-CSID & USD",                   # RFC 9800
      48    => "End with NEXT-CSID, PSP & USD",              # RFC 9800
      49    => "End with NEXT-CSID, USP & USD",              # RFC 9800
      50    => "End with NEXT-CSID, PSP, USP & USD",         # RFC 9800
      52    => "End.X with NEXT-CSID",                       # RFC 9800
      53    => "End.X with NEXT-CSID & PSP",                 # RFC 9800
      54    => "End.X with NEXT-CSID & USP",                 # RFC 9800
      55    => "End.X with NEXT-CSID, PSP & USP",            # RFC 9800
      56    => "End.X with NEXT-CSID & USD",                 # RFC 9800
      57    => "End.X with NEXT-CSID, PSP & USD",            # RFC 9800
      58    => "End.X with NEXT-CSID, USP & USD",            # RFC 9800
      59    => "End.X with NEXT-CSID, PSP, USP & USD",       # RFC 9800
      85    => "End.T with NEXT-CSID",                       # RFC 9800
      86    => "End.T with NEXT-CSID & PSP",                 # RFC 9800
      87    => "End.T with NEXT-CSID & USP",                 # RFC 9800
      88    => "End.T with NEXT-CSID, PSP & USP",            # RFC 9800
      89    => "End.T with NEXT-CSID & USD",                 # RFC 9800
      90    => "End.T with NEXT-CSID, PSP & USD",            # RFC 9800
      91    => "End.T with NEXT-CSID, USP & USD",            # RFC 9800
      92    => "End.T with NEXT-CSID, PSP, USP & USD",       # RFC 9800
      93    => "End.B6.Encaps with NEXT-CSID",               # RFC 9800
      94    => "End.B6.Encaps.Red with NEXT-CSID",           # RFC 9800
      95    => "End.BM with NEXT-CSID",                      # RFC 9800
      96    => "End.LBS with NEXT-CSID",                     # RFC 9800
      97    => "End.XLBS with NEXT-CSID",                    # RFC 9800
      101   => "End with REPLACE-CSID",                      # RFC 9800
      102   => "End with REPLACE-CSID & PSP",                # RFC 9800
      103   => "End with REPLACE-CSID & USP",                # RFC 9800
      104   => "End with REPLACE-CSID, PSP & USP",           # RFC 9800
      105   => "End.X with REPLACE-CSID",                    # RFC 9800
      106   => "End.X with REPLACE-CSID & PSP",              # RFC 9800
      107   => "End.X with REPLACE-CSID & USP",              # RFC 9800
      108   => "End.X with REPLACE-CSID, PSP & USP",         # RFC 9800
      109   => "End.T with REPLACE-CSID",                    # RFC 9800
      110   => "End.T with REPLACE-CSID & PSP",              # RFC 9800
      111   => "End.T with REPLACE-CSID & USP",              # RFC 9800
      112   => "End.T with REPLACE-CSID, PSP & USP",         # RFC 9800
      114   => "End.B6.Encaps with REPLACE-CSID",            # RFC 9800
      115   => "End.BM with REPLACE-CSID",                   # RFC 9800
      116   => "End.DX6 with REPLACE-CSID",                  # RFC 9800
      117   => "End.DX4 with REPLACE-CSID",                  # RFC 9800
      118   => "End.DT6 with REPLACE-CSID",                  # RFC 9800
      119   => "End.DT4 with REPLACE-CSID",                  # RFC 9800
      120   => "End.DT46 with REPLACE-CSID",                 # RFC 9800
      121   => "End.DX2 with REPLACE-CSID",                  # RFC 9800
      122   => "End.DX2V with REPLACE-CSID",                 # RFC 9800
      123   => "End.DT2U with REPLACE-CSID",                 # RFC 9800
      124   => "End.DT2M with REPLACE-CSID",                 # RFC 9800
      127   => "End.B6.Encaps.Red with REPLACE-CSID",        # RFC 9800
      128   => "End with REPLACE-CSID & USD",                # RFC 9800
      129   => "End with REPLACE-CSID, PSP & USD",           # RFC 9800
      130   => "End with REPLACE-CSID, USP & USD",           # RFC 9800
      131   => "End with REPLACE-CSID, PSP, USP & USD",      # RFC 9800
      132   => "End.X with REPLACE-CSID & USD",              # RFC 9800
      133   => "End.X with REPLACE-CSID, PSP & USD",         # RFC 9800
      134   => "End.X with REPLACE-CSID, USP & USD",         # RFC 9800
      135   => "End.X with REPLACE-CSID, PSP, USP & USD",    # RFC 9800
      136   => "End.T with REPLACE-CSID & USD",              # RFC 9800
      137   => "End.T with REPLACE-CSID, PSP & USD",         # RFC 9800
      138   => "End.T with REPLACE-CSID, USP & USD",         # RFC 9800
      139   => "End.T with REPLACE-CSID, PSP, USP & USD",    # RFC 9800
      140   => "End.LBS with REPLACE-CSID",                  # RFC 9800
      141   => "End.XLBS with REPLACE-CSID",                 # RFC 9800
      32767 => "The SID defined in RFC 8754",                # RFC 8986
      65535 => "Opaque",                                     # RFC 8986
    }.freeze

    # RFC 9252 section 3.1: "The opaque SRv6 Endpoint Behavior (i.e.,
    # value 0xFFFF) MAY be used when the advertising router wishes to
    # abstract the actual behavior of its locally instantiated SRv6 SID."
    OPAQUE = 0xffff

    BY_NAME = BEHAVIORS.invert.freeze

    module_function

    # A behaviour's name, or nil for a number the registry does not name.
    def behavior_name(number)
      BEHAVIORS[number]
    end

    # A behaviour as a number, from its number or its registry name.
    # A name nobody registered cannot be represented, so it is refused;
    # any number builds, since nothing is validated.
    def behavior(v)
      return v if v.is_a?(Integer)
      BY_NAME.fetch(v.to_s) do
        raise ArgumentError, "no SRv6 Endpoint Behavior is named #{v.inspect}"
      end
    end

    # A behaviour for a hash: the name when the registry has one, else
    # the number.
    def behavior_key(number)
      BEHAVIORS[number] || number
    end

    # RFC 9252 section 3.2.1: "Transposition Offset indicates the bit
    # position, and Transposition Length indicates the number of bits
    # that are being taken out of the SRv6 SID value and encoded in the
    # MPLS Label field. The bits that have been shifted out MUST be set
    # to 0 in the SID value."
    #
    # Answers the SID with those bits zeroed, and the label value that
    # carries them. The bits go at the top of the label field: FRR
    # 10.7.1 sends function 1 with a 16-bit transposition as Label Value
    # 16, and reads Label Value 16 back as function 1 (measured,
    # docs/design/srv6-services.md). +width+ is the field: 20 for the
    # Label Value of RFC 8277, 24 for EVPN's 24-bit fields.
    #
    # Nothing is checked: a length wider than the field or an offset
    # past the SID still answers, with the bits that fit.
    def transpose(sid, offset, length, width: 20)
      addr = IPAddr.new(sid.to_s).to_i
      mask = (1 << length) - 1
      pos = 128 - offset - length
      bits = shift(addr, -pos) & mask
      zeroed = addr & ~shift(mask, pos) & ((1 << 128) - 1)
      [IPAddr.new(zeroed, Socket::AF_INET6).to_s, shift(bits, width - length)]
    end

    # The whole SID back from the SID as sent and the label value: the
    # inverse of transpose.
    def compose(sid, offset, length, value, width: 20)
      addr = IPAddr.new(sid.to_s).to_i
      mask = (1 << length) - 1
      pos = 128 - offset - length
      bits = shift(value, length - width) & mask
      whole = (addr & ~shift(mask, pos)) | shift(bits, pos)
      IPAddr.new(whole & ((1 << 128) - 1), Socket::AF_INET6).to_s
    end

    # x << n, or x >> -n for a negative n.
    def shift(x, n)
      n >= 0 ? x << n : x >> -n
    end
    private_class_method :shift

  end

end
