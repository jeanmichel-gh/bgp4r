#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'bgp4r'
require 'bgp/rib/route'
require 'bgp/rib/srv6_service'

module BGP
  module Rib

    # One received VPN route. rd is the RD as text, "65000:1" or
    # "10.255.0.3:7"; labels the label stack, top first; route the
    # Rib::Route for the IPv4 prefix, its path attributes and its peer.
    VpnRoute = Struct.new(:rd, :labels, :route) do
      def prefix ; route.prefix ; end
      def path_id ; route.path_id ; end
      def peer ; route.peer ; end
      def key ; [rd, route.prefix, route.path_id] ; end

      # The SRv6 service the route asks for, a Srv6Service, or nil when
      # it carries no SRv6 L3 Service TLV (RFC 9252). Worked out once: a
      # VpnRoute is not changed after it is made.
      def srv6
        return @srv6 if defined?(@srv6)
        @srv6 = Srv6Service.of(route.path_attribute, labels)
      end

      # The Route Targets the route carries (RFC 4360 section 4), as
      # text, "65000:100", in the order received.
      def route_targets
        pa = route.path_attribute
        return [] unless pa.has?(BGP::Extended_communities)
        pa[BGP::Extended_communities].find_all(BGP::Route_target).collect { |rt|
          Array(rt.to_hash[:route_target]).join(':')
        }
      end

      # The Site of Origin, the first Route Origin extended community (RFC
      # 4364 section 7, RFC 4360 section 5), as "65000:11", or nil.
      def soo
        pa = route.path_attribute
        return nil unless pa.has?(BGP::Extended_communities)
        ro = pa[BGP::Extended_communities].find_all(BGP::Route_origin).first or return nil
        Array(ro.to_hash[:route_origin]).join(':')
      end
    end

  end
end
