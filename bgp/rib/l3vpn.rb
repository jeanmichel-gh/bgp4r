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

require 'bgp/rib/decision'
require 'bgp/rib/vrf'
require 'bgp/rib/vpn_table'
require 'bgp/rib/vpn_transport'
require 'bgp/rib/vrf_fib'

module BGP
  module Rib

    # A PE's VRFs, filled from the VPN table and put in the kernel:
    # docs/design/l3vpn-pe.md, pull request 2.
    #
    # **Import.** RFC 4364 section 4.3.1: a VPN route "is only eligible for
    # installation in a particular VRF if there is some Route Target that
    # is both one of the route's Route Targets and one of the VRF's Import
    # Targets". Each VRF takes the winner of every [RD, prefix] it imports;
    # where two RDs bring one prefix, the decision process picks one of
    # them, with a resolver that makes a next hop with no transport
    # unreachable (`next_hop_unreachable`), the spec's decision 3.
    #
    # **The kernel.** The chosen route is installed in the VRF's table,
    # pushing the transport's labels and the VPN label (VrfFib). What is
    # installed is compared with what is wanted after every change, and
    # only the difference is sent. **What is installed is read from the
    # kernel at each sync**, its proto bgp routes in the VRF and its bgp
    # label routes, not taken from what this sent before: a route removed
    # or changed by hand, or by another program, is put back by the sync
    # its removal starts (`ip monitor route` reports it). Before, one
    # `ip route flush vrf A proto bgp` left VRF A empty until bgp4rd
    # restarted (found on l3vpn-lab, 2026-11-17). A VRF whose device is missing, or is
    # not a VRF on the configured table, gets nothing, and show.vrfs says
    # why: the lab makes the device (open question 2).
    #
    # **Export** (pull request 3). A VRF with an RD and Export Targets
    # sends its routes: its connected prefixes, read from its table, and
    # its configured `prefixes`. It gets one label, from the l3vpn:
    # labels block in VRF order, and a label route popping it into the
    # VRF, for a lookup there: section 4.3.2, "One may choose to have a
    # single label for an entire VRF". `exports` lists the VPN routes a
    # Daemon::VpnExporter sends.
    #
    # sync! does all of it, and is what a change to the VPN table, a
    # change to the kernel's routes, or a test calls.
    class L3vpn

      Want = Struct.new(:vpn_route, :hop, :stack, :argv)

      # How a route to an SRv6 SID is encapsulated: H.Encaps, an SRH
      # holding the one SID (RFC 8986 section 5.1), FRR's default
      # (docs/design/srv6-services.md, question 5). `srv6: encap` choosing
      # H.Encaps.Red is `srv6: encap: encap.red`, pull request 4.
      SRV6_MODE = 'encap'

      # One VPN route this PE sends: section 4.3.2, its own address as
      # next hop (added by the exporter), the VRF's RD, label and Export
      # Targets.
      #
      # as_path and origin are a CE route's (pull request 7): the AS
      # numbers, first is nearest, and its ORIGIN; nil for a connected or
      # configured prefix, which is ours. soo is the CE neighbor's Site of
      # Origin, "65000:11", or nil (RFC 4364 section 7).
      #
      # srv6 is the VRF's SRv6 SID for the route's family, as
      # Daemon::Srv6#sid_for gives it, or nil: what a neighbor with `srv6`
      # is sent (docs/design/srv6-services.md, pull request 4).
      Export = Struct.new(:vrf, :rd, :prefix, :label, :route_targets, :as_path, :origin, :soo, :srv6) do
        def key ; [rd, prefix] ; end
      end

      # One route a VRF has installed, for what is sent back to its CEs
      # (Daemon::VrfCeExporter, pull request 7). route is the Rib::Route;
      # ce the CE it came from, or nil for a VPN route; soo its Site of
      # Origin, from the CE neighbor or the VPN route's Route Origin.
      Installed = Struct.new(:prefix, :route, :ce, :soo)

      attr_reader :vrfs, :transport, :labels

      # labels: the l3vpn: labels block, { 'start' =>, 'size' => }, or nil
      # when no VRF exports.
      def self.labels(vrfs, block)
        exporting = vrfs.select(&:exports?)
        return {} if exporting.empty?
        unless block.is_a?(Hash) && block['start'] && block['size']
          raise ArgumentError, "l3vpn: labels: { start:, size: } is required: VRF #{exporting.first.name} exports"
        end
        start, size = Integer(block['start']), Integer(block['size'])
        unless start >= 16 && start + size - 1 <= 0xfffff
          raise ArgumentError, "l3vpn: labels: #{start} to #{start + size - 1} is not 16 to 1048575 (RFC 3032)"
        end
        if exporting.size > size
          raise ArgumentError, "l3vpn: labels: #{size} label(s) for #{exporting.size} exporting VRFs"
        end
        exporting.each_with_index.to_h { |v, i| [v.name, start + i] }
      end

      # ce_table: the CEs' routes, a VrfCeTable, or nil with no CE
      # neighbor (pull request 7).
      # srv6: a Daemon::Srv6, the SIDs this PE gives out, or nil (pull
      # request 4 of docs/design/srv6-services.md).
      def initialize(vpn_table:, vrfs:, transport:, local_as:, router_id:, labels: nil, fib: VrfFib.new, logger: nil,
                     ce_table: nil, srv6: nil)
        @srv6 = srv6
        @srv6_mode = srv6 ? srv6.encap : SRV6_MODE
        @vpn_table = vpn_table
        @ce_table = ce_table
        @chosen = {}                                # vrf name => { prefix => Installed }
        @vrfs = vrfs
        @transport = transport
        @fib = fib
        @local_as = local_as
        @router_id = router_id
        @logger = logger
        @lock = Mutex.new
        @installed = Hash.new { |h, k| h[k] = {} } # vrf name => { prefix => argv }
        @rows = {}                                  # vrf name => [row]
        @devices = {}                               # vrf name => nil, or why it is unusable
        @labels = L3vpn.labels(vrfs, labels)        # vrf name => its label
        @label_installed = {}                       # label => true when the kernel has it
        @label_errors = {}                          # label => why not
        @exports = {}                               # vrf name => [Export]
        @syncs = 0
        @hops = {}                                  # [next hop, ipv6] => Hop, the last sync's
        @undeleted = {}                             # vrf name => [prefix] the kernel would not delete
      end

      # Removes what an earlier bgp4rd left in each VRF, then fills them.
      def start
        @vrfs.each { |v| flush(v) if device_error(v).nil? }
        @fib.run(@fib.label_flush_argv) unless @labels.empty?
        sync!
        self
      end

      # Removes every route this put in the VRFs (proto bgp only).
      def stop
        @lock.synchronize do
          @vrfs.each { |v| flush(v) if @devices[v.name].nil? }
          @fib.run(@fib.label_flush_argv) unless @labels.empty?
          @installed.clear
          @label_installed.clear
        end
        self
      end

      # Works out every VRF's routes and sends the kernel the difference.
      def sync!
        # The SIDs first, outside this lock: an export names one only
        # once the kernel holds it.
        @srv6&.sync!
        # Every path, not only each [RD, prefix]'s winner: the winner's
        # transport may be gone where a backup's is not.
        paths = @vpn_table.candidates
        llgr = @vpn_table.llgr
        @lock.synchronize do
          @syncs += 1
          hops = {}
          hop = ->(nh, v6) { hops[[nh.to_s, v6]] ||= @transport.resolve(nh, ipv6: v6) }
          forget_missing_labels unless @labels.empty?
          @vrfs.each do |v|
            @devices[v.name] = device_error(v)
            want, rows = wanted(v, paths, hop, llgr)
            if @devices[v.name]
              @installed.delete(v.name)
              @undeleted.delete(v.name)
              # The device first: it is why nothing in this VRF installs,
              # whatever each next hop's transport.
              rows.each { |r| r['error'] = @devices[v.name] }
            else
              apply(v, want, rows)
            end
            @rows[v.name] = rows
            export(v)
          end
          @hops = hops
        end
        self
      end

      # show.vpn's rows, each received route whose next hop the last sync
      # resolved for a VRF with `resolved`, and `unresolved` saying why
      # when it did not: no route to it, or no transport label through a
      # router that is not the BGP next hop (VpnTransport::UNRESOLVED,
      # RFC 4364 section 5). A route whose next hop no VRF needed, one
      # over SRv6 (its SID resolves it, not its next hop) and one this PE
      # sends are left as they are.
      def annotate(rows)
        hops = @lock.synchronize { @hops }
        rows.collect do |r|
          next r if r['peer'].nil? || r['srv6']
          h = hops[[r['next_hop'].to_s, r['prefix'].to_s.include?(':')]] or next r
          h.ok? ? r.merge('resolved' => true) : r.merge('resolved' => false, 'unresolved' => h.error)
        end
      end

      # show.vrf's rows: every route each VRF imported, installed or not,
      # sorted by VRF then prefix.
      def rows(vrf = nil)
        @lock.synchronize do
          names = vrf ? [vrf.to_s] : @vrfs.collect(&:name)
          names.flat_map { |n| @rows.fetch(n, []) }
        end
      end

      # show.vrfs's rows, one per VRF.
      def vrf_rows
        @lock.synchronize do
          @vrfs.collect do |v|
            list = @rows.fetch(v.name, [])
            { 'name' => v.name, 'table' => v.table, 'rd' => v.rd, 'import' => v.import, 'export' => v.export,
              'device' => @devices[v.name] ? 'unusable' : 'ok', 'error' => @devices[v.name],
              'routes' => list.size, 'installed' => list.count { |r| r['installed'] } }
          end
        end
      end

      def syncs ; @lock.synchronize { @syncs } ; end

      # The routes vrf has in the kernel, CE and VPN, as Installed: what
      # its CEs are sent (pull request 7).
      def installed(vrf)
        @lock.synchronize { installed_unlocked(vrf.to_s) }
      end

      # True when a route is not installed only because its gateway's MAC
      # is not known yet (VpnTransport::NO_ARP), or when the kernel
      # refused to delete one no longer wanted: VrfSync tries again soon.
      def waiting?
        @lock.synchronize do
          @undeleted.values.any?(&:any?) ||
            @rows.values.flatten.any? { |r| r['error'].to_s.start_with?(VpnTransport::NO_ARP) }
        end
      end

      # The VPN routes this PE sends, every exporting VRF's, as Export.
      # A VRF whose device is unusable, or whose label route the kernel
      # refused, sends nothing: a label nothing pops would drop traffic.
      def exports
        @lock.synchronize { @exports.values.flatten.sort_by { |e| [e.rd, prefix_order(e.prefix)] } }
      end

      # show.vpn_labels: one row per VRF label.
      def label_rows
        @lock.synchronize do
          @labels.collect do |vrf, label|
            { 'label' => label, 'vrf' => vrf, 'action' => 'pop, then look up in the VRF',
              'installed' => @label_installed.key?(label), 'error' => @label_errors[label] }
          end
        end
      end

      private

      # The VRF device as the configuration says: a VRF, on its table.
      def device_error(v)
        require 'json' # here, as View#json does: see vpn_transport.rb
        r = @fib.run(@fib.link_argv(v.name))
        return "no VRF device #{v.name}: #{r.output.strip}" unless r.ok?
        info = (JSON.parse(r.output).first || {})['linkinfo'] || {}
        return "#{v.name} is not a VRF device" unless info['info_kind'] == 'vrf'
        table = (info['info_data'] || {})['table']
        return "VRF #{v.name} is on table #{table}, not #{v.table}" unless table == v.table
        nil
      rescue JSON::ParserError => e
        "ip link show #{v.name}: #{e.message}"
      end

      # [{ prefix => Want }, rows] for one VRF.
      #
      # A route carrying a valid SRv6 L3 Service TLV goes over SRv6, to
      # its SID, whatever its next hop is configured for: RFC 9252 section
      # 5 has the ingress PE "use the SRv6 Service SID" and check that it
      # resolves, and docs/design/srv6-services.md, Receiving 4, makes the
      # transport per route. Its next hop is not resolved: the SID is
      # what the packet goes to. A route without one is as before.
      def wanted(v, paths, hop, llgr = nil)
        sid_hops = {}
        sid_hop = ->(s) { s.ok? ? (sid_hops[s.sid] ||= @transport.resolve_sid(s.sid)) : VpnTransport::Hop.new('srv6', nil, nil, nil, s.invalid) }
        by_route = {}.compare_by_identity
        srv6_out = lambda do |r|
          s = (vr = by_route[r]) && vr.srv6
          next nil unless s
          next :srv6_sid_invalid unless s.ok?
          sid_hop.call(s).ok? ? nil : :srv6_sid_unreachable
        end
        decisions = [false, true].to_h do |v6|
          [v6, Decision.new(local_as: @local_as, router_id: @router_id, ineligible: srv6_out, llgr: llgr,
                            resolver: ->(nh, r) { ((vr = by_route[r]) && vr.srv6) || hop.call(nh, v6).ok? ? 0 : nil })]
        end
        want = {}
        rows = []
        chosen_routes = {}
        paths.select { |w| v.imports?(w.route_targets) }.group_by(&:prefix).each do |prefix, list|
          v6 = prefix.include?(':')
          list.each { |w| by_route[w.route] = w }
          result = decisions[v6].best(list.collect(&:route))
          chosen = result.best && list.find { |w| w.route.equal?(result.best) }
          w = chosen || list.first
          s = w.srv6
          h = s ? sid_hop.call(s) : hop.call(w.route.next_hop, v6)
          row = { 'vrf' => v.name, 'prefix' => prefix, 'rd' => w.rd, 'peer' => w.peer.address,
                  'next_hop' => w.route.next_hop, 'vpn_labels' => w.labels, 'transport' => h.transport,
                  'transport_labels' => h.labels, 'gateway' => h.gateway, 'dev' => h.dev,
                  'gateway_from' => h.gateway_from,
                  'candidates' => list.size, 'installed' => false, 'error' => nil }
          row.merge!('sid' => s.sid, 'mode' => @srv6_mode) if s
          if chosen && s
            want[prefix] = Want.new(w, h, [], @fib.seg6_install_argv(v.name, prefix, s.sid, h, @srv6_mode))
            chosen_routes[prefix] = Installed.new(prefix, w.route, nil, VrfCeTable.soo_of(w.route))
          elsif chosen
            stack = Array(h.labels) + w.labels
            want[prefix] = Want.new(w, h, stack, @fib.install_argv(v.name, prefix, stack, h))
            chosen_routes[prefix] = Installed.new(prefix, w.route, nil, VrfCeTable.soo_of(w.route))
          else
            row['error'] = h.error || result.reason.to_s
          end
          rows << row
        end
        ce_wanted(v, want, rows, chosen_routes)
        @chosen[v.name] = chosen_routes
        [want, rows.sort_by { |r| prefix_order(r['prefix']) }]
      end

      # Pull request 7: the VRF's CE routes, which win over a VPN route for
      # the same prefix, as an eBGP route over an iBGP one. Lock held.
      def ce_wanted(v, want, rows, chosen_routes)
        return unless @ce_table
        @ce_table.best(v.name).each do |b|
          rows.reject! { |r| r['prefix'] == b.prefix }
          gw = b.route.next_hop.to_s
          want[b.prefix] = Want.new(nil, nil, [], @fib.ce_install_argv(v.name, b.prefix, gw))
          chosen_routes[b.prefix] = Installed.new(b.prefix, b.route, b.peer, b.soo)
          rows << { 'vrf' => v.name, 'prefix' => b.prefix, 'rd' => nil, 'peer' => b.peer, 'next_hop' => gw,
                    'vpn_labels' => [], 'transport' => 'ce', 'transport_labels' => [], 'gateway' => gw, 'dev' => nil,
                    'gateway_from' => nil, 'candidates' => 1, 'installed' => false, 'error' => nil }
        end
      end

      # The VRF's label route, and the VPN routes it sends. Lock held.
      def export(v)
        label = @labels[v.name]
        return @exports.delete(v.name) unless label
        if @devices[v.name]
          @fib.run(@fib.label_remove_argv(label)) if @label_installed.delete(label)
          @label_errors[label] = @devices[v.name]
          return @exports.delete(v.name)
        end
        unless @label_installed[label]
          r = @fib.run(@fib.label_argv(label, v.name))
          if r.ok?
            @label_installed[label] = true
            @label_errors.delete(label)
          else
            @label_errors[label] = "the kernel refused it: #{r.output.strip}"
            log(:warn, "vrf #{v.name}: #{r}")
            return @exports.delete(v.name)
          end
        end
        prefixes = (connected(v) + v.prefixes).uniq
        sid = ->(p) { @srv6&.sid_for(v.name, p.include?(':') ? 2 : 1) }
        own = prefixes.collect { |p| Export.new(v.name, v.rd, p, label, v.export, nil, nil, nil, sid.call(p)) }
        ces = installed_unlocked(v.name).select(&:ce).reject { |i| prefixes.include?(i.prefix) }.collect do |i|
          Export.new(v.name, v.rd, i.prefix, label, v.export, VrfCeTable.as_numbers(i.route), i.route.origin, i.soo,
                     sid.call(i.prefix))
        end
        @exports[v.name] = own + ces
      end

      # What vrf has installed, CE and VPN routes, as Installed. Lock held.
      def installed_unlocked(vrf)
        ok = @rows.fetch(vrf, []).select { |r| r['installed'] }.collect { |r| r['prefix'] }
        (@chosen[vrf] || {}).values_at(*ok).compact
      end

      # The VRF's connected prefixes, from its table, IPv4 then IPv6. The
      # IPv6 answer lists link-local, anycast and multicast routes too
      # (VrfFib#connected6_argv); only unicast ones outside fe80::/10 are
      # the VRF's own.
      def connected(v)
        require 'json' # here, as View#json does: see vpn_transport.rb
        v4 = read_routes(@fib.connected_argv(v.name))
        v6 = read_routes(@fib.connected6_argv(v.name)).reject do |r|
          r['type'] || LINK_LOCAL.include?(IPAddr.new(r['dst'].to_s.split('/').first))
        end
        (v4 + v6).filter_map { |route| route['dst'] && normalize(route['dst']) }
      rescue IPAddr::Error
        []
      end

      LINK_LOCAL = IPAddr.new('fe80::/10')

      def read_routes(argv)
        r = @fib.run(argv)
        r.ok? ? Array(JSON.parse(r.output)) : []
      rescue JSON::ParserError
        []
      end

      # What this put in a VRF, both families (proto bgp only).
      def flush(v)
        @fib.run(@fib.flush_argv(v.name))
        @fib.run(@fib.flush6_argv(v.name))
      end

      def normalize(dst)
        ip = IPAddr.new(dst)
        "#{ip}/#{ip.prefix}"
      end

      # Sends the kernel what differs, and marks each row.
      def apply(v, want, rows)
        have = @installed[v.name]
        kernel = kernel_routes(v)
        # A failed read says nothing about what the kernel holds: have
        # stays as it was, so a refused delete stays pending (review of
        # #465 after merge) and an install is not sent twice for nothing.
        have.delete_if { |prefix, argv| !VrfFib.same?(argv, kernel[prefix]) } if kernel
        # A refused delete stays in have, so the next sync asks again, and
        # waiting? makes VrfSync run one; the read above drops it once the
        # kernel no longer holds it.
        @undeleted[v.name] = (have.keys - want.keys).reject do |prefix|
          r = @fib.run(@fib.remove_argv(v.name, prefix))
          log(:warn, "vrf #{v.name}: #{r}") unless r.ok?
          have.delete(prefix) if r.ok?
          r.ok?
        end
        by_prefix = rows.to_h { |r| [r['prefix'], r] }
        want.each do |prefix, w|
          unless have[prefix] == w.argv
            r = @fib.run(w.argv)
            if r.ok?
              have[prefix] = w.argv
            else
              have.delete(prefix)
              by_prefix[prefix]['error'] = "the kernel refused it: #{r.output.strip}"
              log(:warn, "vrf #{v.name}: #{r}")
            end
          end
          by_prefix[prefix]['installed'] = have[prefix] == w.argv
        end
      end

      # The VRF's proto bgp routes as the kernel has them, both families:
      # prefix => [labels, gateway, dev], as VrfFib.signature gives them;
      # or nil when either read failed, which is not an empty table.
      def kernel_routes(v)
        require 'json' # here, as View#json does: see vpn_transport.rb
        rows = [@fib.installed_argv(v.name), @fib.installed6_argv(v.name)].collect do |argv|
          r = @fib.run(argv)
          return nil unless r.ok?
          Array(JSON.parse(r.output))
        end
        rows.flatten.to_h { |r| [normalize(r['dst'].to_s), VrfFib.kernel_signature(r)] }
      rescue IPAddr::Error, JSON::ParserError
        nil
      end

      # Forgets each label route the kernel no longer has, or has toward
      # another device, so export puts it back. Lock held.
      def forget_missing_labels
        require 'json'
        present = read_routes(@fib.labels_argv).to_h { |r| [r['dst'].to_i, r['dev']] }
        @labels.each { |vrf, label| @label_installed.delete(label) unless present[label] == vrf }
      end

      def prefix_order(prefix)
        ip = IPAddr.new(prefix)
        [ip.ipv4? ? 4 : 6, ip.to_i, ip.prefix]
      end

      def log(level, msg)
        @logger&.call(level, msg)
      end
    end

  end
end
