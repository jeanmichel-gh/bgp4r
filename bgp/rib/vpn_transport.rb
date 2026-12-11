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
require 'bgp/rib/ip_route'

module BGP
  module Rib

    # How a VPN packet reaches a remote PE: docs/design/l3vpn-pe.md,
    # decision 3. bgp4rd runs no IGP and no LDP; RFC 4364 section 4.3.2
    # asks only "that a label switched path exist between those two
    # routers or else that some other tunneling technology (e.g.,
    # [MPLS-in-IP-GRE]) can be used between them". Two transports, chosen
    # per remote PE:
    #
    # * **mpls**, the default: the labels the IGP put on the kernel's route
    #   to the BGP next hop, read with `ip -j route get NH`. isisd and FRR
    #   both put their SR label there:
    #
    #     [{"dst":"10.255.0.3","encap":{"encap_type":"mpls","dst":"17003"},
    #       "gateway":"10.0.12.2","dev":"eth2",...}]
    #
    #   A next hop on a connected subnet has no gateway: the next hop is
    #   the via.
    #
    #   **No label is not implicit null.** RFC 4364 section 5 sends the
    #   VPN label alone only "If the BGP Next Hop and the IGP Next Hop are
    #   the same, and if penultimate hop popping is used"; otherwise "the
    #   IGP Next Hop will have assigned a label [...] The tunnel label
    #   gets pushed on as the packet's top label". The kernel's route
    #   cannot say which: a loopback reached by PHP and a loopback whose
    #   transport label went (ldp4rd's overlay gone, routescope
    #   docs/design/ldp.md amendment 1) are both the IGP's route, via a
    #   neighbor's interface address, no encap; and the kernel refuses
    #   label 3 in an encap ("Implicit NULL Label (3) can not be used in
    #   encapsulation", measured, kernel 7.0). So a member with no label
    #   is usable only when its gateway is the BGP next hop, or there is
    #   none, or it is the adjacency the l3vpn: block names for that next
    #   hop, `php: { via:, dev: }`, gateway and device both. Any other is
    #   unresolved (UNRESOLVED), and the VPN route goes out of the VRF:
    #   the VPN label alone through a P router is dropped there (ldp4r's
    #   PE-P-PE test, 2026-12-10). The adjacency is bound to its gateway
    #   and device and not to the next hop alone, so an IGP reroute of
    #   that PE through a P router is unresolved again (the owner's
    #   decision, 2026-12-10).
    #
    #   Per ECMP member: `route get` answers the one member the kernel
    #   picks; when it is not usable, `route get fibmatch` answers every
    #   member (measured, iproute2 6.19, kernel 7.0):
    #
    #     [{"dst":"10.255.0.4","metric":20,"nexthops":[{"encap":{"encap_type":
    #       "mpls","dst":"25001"},"gateway":"10.0.11.2","dev":"ea",...},
    #       {"gateway":"10.0.12.2","dev":"eb",...}]}]
    #
    #   and the first with a label is taken, else the first usable one
    #   with none.
    #
    # * **gre**: the VPN label alone, into a GRE tunnel toward that PE
    #   (section 5, RFC 4023). The lab makes the tunnel; this checks it
    #   exists and is up. A tunnel that is up says so in its flags, UP and
    #   LOWER_UP; its operstate is UNKNOWN (measured, iproute2 6.19).
    #
    # **IPv6 VPN routes, pull request 5** (decision 6). RFC 4659 section
    # 3.2.1.2 puts the PE's IPv4 address in the next hop, IPv4-mapped, and
    # section 4 says "the ingress PE MUST use IPv4 tunneling": so the
    # mapped address is resolved as the IPv4 one. The kernel will not
    # install an IPv6 route with an IPv4 gateway ("IPv6 does not support
    # RTA_VIA attribute", kernel 7.0), so an IPv6 route's gateway is the
    # same neighbor's IPv6 link-local: the neighbor entry with the IPv4
    # gateway's MAC, else the modified EUI-64 address made from that MAC.
    # A next hop that is a real IPv6 address needs an IPv6 transport
    # (section 3.2.1.1), which this does not have.
    #
    # Every `ip` here goes through a runner, as IpRoute's do, so the unit
    # tests run with no kernel.
    class VpnTransport

      # What reaches one next hop. transport is 'mpls' or 'gre'; labels
      # the transport's labels, top first, pushed above the VPN label;
      # gateway and dev where the packet goes. error says why the next hop
      # cannot be reached, and then the rest is nil. gateway_from says how
      # an IPv6 route's link-local gateway was found: 'neighbor' or
      # 'eui-64'; nil for an IPv4 route.
      Hop = Struct.new(:transport, :labels, :gateway, :dev, :error, :gateway_from) do
        def ok? ; error.nil? ; end
      end

      # Configured per next hop. A third, 'srv6', is per route: a route
      # carrying a valid SRv6 L3 Service TLV goes over SRv6 whatever its
      # next hop is configured for (docs/design/srv6-services.md,
      # Receiving 4), so it is not one of these.
      TRANSPORTS = %w[mpls gre].freeze

      # How a Hop's error starts when an IPv6 route waits for its
      # gateway's MAC address. L3vpn#waiting? looks for it.
      NO_ARP = 'no ARP entry for'

      # How a Hop's error starts when the next hop is unresolved for
      # forwarding: no transport label and not the egress PE next door.
      UNRESOLVED = 'unresolved:'

      # The next hop flags of a member that forwards nothing.
      DOWN = %w[dead linkdown].freeze
      # The kernel refusing a lookup: exit 2 and its own words. No route,
      # a throw route: Network is unreachable; an unreachable route: No
      # route to host; blackhole: Invalid argument; prohibit: Permission
      # denied (kernel 7.0, iproute2 6.19, measured on ospflab). iproute2
      # failing to ask at all is exit 1 and an `Error:` line of its own.
      NO_ROUTE = /\ARTNETLINK answers: /

      attr_reader :default, :tunnels, :php

      # default: 'mpls' or 'gre', for a next hop with no tunnel named.
      # tunnels: next hop => GRE device, the PEs reached over GRE.
      # php: next hop => [{ 'via' =>, 'dev' => }], the adjacencies over
      # which that PE is next door, with penultimate hop popping.
      def initialize(default: 'mpls', tunnels: {}, php: {}, bin: 'ip', runner: nil)
        unless TRANSPORTS.include?(default.to_s)
          raise ArgumentError, "l3vpn: transport is #{TRANSPORTS.join(' or ')}, not #{default.inspect}"
        end
        @default = default.to_s
        @tunnels = tunnels.to_h { |nh, dev| [nh.to_s, dev.to_s] }
        @php = php.to_h { |nh, list| [nh.to_s, Array(list).collect { |a| { 'via' => a['via'].to_s, 'dev' => a['dev'].to_s } }] }
        @bin = bin
        @runner = runner
      end

      # The l3vpn: block's transport keys:
      #
      #   l3vpn:
      #     transport: mpls                  # the default
      #     tunnels:
      #       10.255.0.9: { gre: gre-pe9 }   # next hop => its GRE device
      #       10.255.0.2:                    # or the adjacency over which
      #         php: { via: 10.0.12.2, dev: eth2 }   # that PE is next door
      #
      # php takes one adjacency or a list of them.
      def self.from_config(c, **opts)
        c ||= {}
        tunnels = {}
        php = {}
        (c['tunnels'] || {}).each do |nh, t|
          at = "l3vpn: tunnels: #{nh}"
          (IPAddr.new(nh.to_s) rescue raise(ArgumentError, "l3vpn: tunnels: #{nh.inspect} is not an address"))
          t = {} unless t.is_a?(Hash)
          raise ArgumentError, "#{at}: gre or php, not both" if t.key?('gre') && t.key?('php')
          if t.key?('php')
            php[nh.to_s] = php_adjacencies(at, t['php'])
          elsif !t['gre'].to_s.empty?
            tunnels[nh.to_s] = t['gre']
          else
            raise ArgumentError, "#{at}: name the device, { gre: DEVICE }, or the adjacency, { php: { via:, dev: } }"
          end
        end
        new(default: c.fetch('transport', 'mpls'), tunnels: tunnels, php: php, **opts)
      end

      def self.php_adjacencies(at, value)
        list = value.is_a?(Array) ? value : [value]
        list.collect do |a|
          unless a.is_a?(Hash) && !a['via'].to_s.empty? && !a['dev'].to_s.empty?
            raise ArgumentError, "#{at}: php: name the adjacency, { via: ADDRESS, dev: DEVICE }"
          end
          (IPAddr.new(a['via'].to_s) rescue raise(ArgumentError, "#{at}: php: via #{a['via'].inspect} is not an address"))
          { 'via' => a['via'].to_s, 'dev' => a['dev'].to_s }
        end
      end

      # The Hop toward next_hop, for a route of IPv4 (ipv6 false) or IPv6.
      def resolve(next_hop, ipv6: false)
        nh = VpnTransport.unmap(next_hop.to_s)
        unless nh
          return Hop.new(@default, nil, nil, nil,
                         "#{next_hop} is an IPv6 next hop: it needs an IPv6 transport (RFC 4659 section 3.2.1.1)")
        end
        hop = if (dev = @tunnels[nh]) then gre(dev)
              elsif @default == 'gre' then Hop.new('gre', nil, nil, nil, "no GRE tunnel is configured toward #{nh}")
              else mpls(nh)
              end
        ipv6 && hop.ok? && hop.gateway ? link_local(hop) : hop
      end

      # An IPv4 next hop as it is; an IPv4-mapped IPv6 one, ::ffff:a.b.c.d,
      # as its IPv4 address; any other IPv6 address nil.
      def self.unmap(nh)
        ip = IPAddr.new(nh)
        return nh if ip.ipv4?
        ip.ipv4_mapped? ? ip.native.to_s : nil
      rescue IPAddr::Error
        nh
      end

      # The modified EUI-64 link-local Linux makes from a MAC address when
      # addr_gen_mode is 0: the universal/local bit flipped, ff:fe in the
      # middle. aa:c1:ab:f2:d6:83 is fe80::a8c1:abff:fef2:d683 (measured).
      def self.eui64(mac)
        o = mac.split(':').collect { |x| x.to_i(16) }
        raise ArgumentError, "#{mac} is not a MAC address" unless o.size == 6
        id = [o[0] ^ 0x02, o[1], o[2], 0xff, 0xfe, o[3], o[4], o[5]]
        IPAddr.new('fe80::' + id.each_slice(2).collect { |a, b| format('%x', (a << 8) | b) }.join(':')).to_s
      end

      # hop with its IPv4 gateway replaced by that neighbor's IPv6
      # link-local, or an error Hop when the gateway's MAC is not known.
      def link_local(hop)
        require 'json'
        r = execute([@bin, '-j', 'neigh', 'show', hop.gateway, 'dev', hop.dev])
        mac = r.ok? ? (JSON.parse(r.output).first || {})['lladdr'] : nil
        unless mac
          return Hop.new(hop.transport, nil, nil, nil,
                         "#{NO_ARP} #{hop.gateway} on #{hop.dev}: an IPv6 route needs its MAC")
        end
        r6 = execute([@bin, '-6', '-j', 'neigh', 'show', 'dev', hop.dev])
        found = r6.ok? && JSON.parse(r6.output).find { |n| n['lladdr'] == mac && n['dst'].to_s.start_with?('fe80:') }
        ll, from = found ? [found['dst'], 'neighbor'] : [VpnTransport.eui64(mac), 'eui-64']
        Hop.new(hop.transport, hop.labels, ll, hop.dev, nil, from)
      rescue JSON::ParserError, ArgumentError => e
        Hop.new(hop.transport, nil, nil, nil, "the link-local of #{hop.gateway}: #{e.message}")
      end

      # The Hop toward an SRv6 SID (RFC 9252 section 5: "The ingress PE
      # MUST perform resolvability check for the SRv6 Service SID before
      # considering the received prefix for the BGP best path
      # computation"). transport 'srv6', no labels, and the gateway and
      # device of the kernel's route to the SID.
      #
      # `ip -j -6 route get fibmatch SID` answers the route that matched,
      # its dst a prefix, where a plain `route get` answers the SID itself
      # (measured, iproute2 6.19, kernel 7.0):
      #
      #   [{"dst":"fc00:0:2::/48","gateway":"fc00:12::2","dev":"ab",...}]
      #
      # A SID matched only by the default route, dst "default", does not
      # resolve: a default route would make every SID resolvable, which
      # is what the check is for (docs/design/srv6-services.md, question
      # 3). No route at all is "Network is unreachable", exit 2.
      def resolve_sid(sid)
        require 'json'
        r = execute([@bin, '-j', '-6', 'route', 'get', 'fibmatch', sid.to_s])
        return Hop.new('srv6', nil, nil, nil, "no route to SID #{sid}: #{r.output.strip}") unless r.ok?
        route = JSON.parse(r.output).first or return Hop.new('srv6', nil, nil, nil, "no route to SID #{sid}")
        if route['dst'] == 'default'
          return Hop.new('srv6', nil, nil, nil, "SID #{sid} is reached only by the default route")
        end
        unless route['dev']
          return Hop.new('srv6', nil, nil, nil, "the route to SID #{sid}, #{route['dst']}, has no device")
        end
        Hop.new('srv6', [], route['gateway'], route['dev'], nil)
      rescue JSON::ParserError => e
        Hop.new('srv6', nil, nil, nil, "ip route get #{sid}: #{e.message}")
      end

      # json is required here and not at the top of the file, as
      # View#json does: a Ruby where it is a bundled gem must not stop the
      # library from loading (view_test.rb).
      def mpls(nh)
        require 'json'
        r = execute([@bin, '-j', 'route', 'get', nh])
        return Hop.new('mpls', nil, nil, nil, "no route to #{nh}: #{r.output.strip}") unless r.ok?
        route = JSON.parse(r.output).first or return Hop.new('mpls', nil, nil, nil, "no route to #{nh}")
        picked = member(nh, route)
        # route get answers a hop on a down link with empty flags (kernel
        # 7.0, ignore_routes_with_linkdown 0, measured); only fibmatch
        # flags it. So the hop it picks is used only when fibmatch has it
        # live, or cannot say.
        all = all_members(nh)
        # The route gone or made a discard route between the two reads:
        # the kernel refusing fibmatch is an answer, and the hop route get
        # gave is stale (review of #467).
        return Hop.new('mpls', nil, nil, nil, "no route to #{nh}: #{all}") if all.is_a?(String)
        live = all && all.reject { |_, down| down.any? }.collect(&:first)
        if all && !all.empty? && live.empty?
          hops = all.collect { |m, _| "#{m.gateway} dev #{m.dev}" }.uniq
          flags = all.flat_map(&:last).uniq
          return Hop.new('mpls', nil, nil, nil,
                         "#{UNRESOLVED} #{nh}: its IGP next hop#{hops.size > 1 ? 's' : ''} #{hops.join(', ')} " \
                         "#{hops.size > 1 ? 'are' : 'is'} down (#{flags.join(', ')})")
        end
        members = live.nil? || live.empty? ? [picked] : live
        # fibmatch is the later read, so the live member on route get's
        # gateway and device is taken with its own labels: a label gone
        # between the two reads is gone (review of #467).
        same = members.find { |m| [m.gateway, m.dev] == [picked.gateway, picked.dev] }
        return same if same && usable?(nh, same)
        found = members.find { |m| m.labels.any? } || members.find { |m| usable?(nh, m) }
        return found if found
        hops = members.collect { |m| "#{m.gateway} dev #{m.dev}" }.uniq
        Hop.new('mpls', nil, nil, nil,
                "#{UNRESOLVED} #{nh}: no transport label, and its IGP next hop#{hops.size > 1 ? 's' : ''} " \
                "#{hops.join(', ')} #{hops.size > 1 ? 'are' : 'is'} not the BGP next hop nor a php adjacency " \
                '(RFC 4364 section 5)')
      rescue JSON::ParserError => e
        Hop.new('mpls', nil, nil, nil, "ip route get #{nh}: #{e.message}")
      end

      # One route, or one member of a multipath route, as a Hop: its
      # labels top first, and its gateway, the next hop itself when it
      # has none (a connected subnet).
      def member(nh, m)
        encap = m['encap']
        labels = encap && encap['encap_type'] == 'mpls' ? encap['dst'].to_s.split('/').collect(&:to_i) : []
        Hop.new('mpls', labels, m['gateway'] || nh, m['dev'], nil)
      end

      # A label, or none where the VPN label alone is right: the gateway
      # is the BGP next hop (or there is none), or it and the device are
      # an adjacency php names for that next hop.
      def usable?(nh, hop)
        return true if hop.labels.any? || hop.gateway == nh
        @php.fetch(nh, []).any? { |a| a['via'] == hop.gateway && a['dev'] == hop.dev }
      end

      # Every member of the route the kernel matches for nh, each as
      # [Hop, the DOWN flags it carries], the kernel's own words when it
      # refuses the lookup (NO_ROUTE: the route gone, or replaced by a
      # discard route), or nil when it cannot say. A
      # member flagged dead or linkdown forwards nothing, so it is neither
      # a transport nor an adjacency. With its link down fibmatch still
      # lists it: `["linkdown"]` with ignore_routes_with_linkdown 0, the
      # default, `["dead","linkdown"]` with 1 (measured on ospflab).
      def all_members(nh)
        r = execute([@bin, '-j', 'route', 'get', 'fibmatch', nh])
        return r.output.strip if r.status == 2 && NO_ROUTE.match?(r.output)
        return nil unless r.ok?
        route = JSON.parse(r.output).first or return nil
        Array(route['nexthops'] || [route]).collect { |m| [member(nh, m), Array(m['flags']) & DOWN] }
      rescue JSON::ParserError
        nil
      end

      def gre(dev)
        require 'json'
        r = execute([@bin, '-j', 'link', 'show', 'dev', dev])
        return Hop.new('gre', nil, nil, dev, "GRE tunnel #{dev}: #{r.output.strip}") unless r.ok?
        flags = Array((JSON.parse(r.output).first || {})['flags'])
        return Hop.new('gre', nil, nil, dev, "GRE tunnel #{dev} is down") unless (%w[UP LOWER_UP] - flags).empty?
        Hop.new('gre', [], nil, dev, nil)
      rescue JSON::ParserError => e
        Hop.new('gre', nil, nil, dev, "ip link show #{dev}: #{e.message}")
      end

      private

      def execute(argv)
        return @runner.call(argv) if @runner
        output = ::IO.popen(argv, :err => [:child, :out]) { |io| io.read }
        Fib::IpRoute::Result.new(argv, $?.exitstatus, output.to_s)
      rescue SystemCallError => e
        Fib::IpRoute::Result.new(argv, -1, e.message)
      end
    end

  end
end
