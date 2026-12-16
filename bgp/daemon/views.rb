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

require 'bgp/daemon/speaker'
require 'bgp/daemon/log_ring'

module BGP
  module Daemon

    # What `bgp4rd` answers, as plain data with Symbol keys, ready for
    # JSON. One method per `show.` method of docs/daemon.md's control API.
    #
    # **It merges two halves and that split is the whole of this file.**
    # `bgp/rib/view.rb` answers everything a Rib::Table knows: the
    # Loc-RIB, the candidate paths and the decision, and the four peer
    # keys a Table has. Everything else about a peer is a **session**
    # fact, which a Table has none of: its state, its uptime, its flap
    # count, its last error, its negotiated capabilities and what the
    # node file calls it. Those come from the Speaker's own Peers. The
    # view's keys are docs/daemon.md's keys, so nothing is renamed on the
    # way through.
    #
    # Two consequences a reader will meet:
    #
    # * **The peer list is configuration driven here and table driven
    #   there.** A neighbor configured but never up has no Adj-RIB-In and
    #   no Adj-RIB-Out, so `rib.view` does not list it at all, while a
    #   daemon must list every neighbor it is configured to have or its
    #   peer table hides the ones that are down, which are the
    #   interesting ones. So this walks `speaker.peers` and merges the
    #   view's row where there is one.
    # * **`summary.peers` is the configured count** for the same reason,
    #   where the view's is the number of peers the table has seen.
    #
    # Nothing here validates and nothing here decides: every number is
    # read from the Table under its own lock or from a Recorder under
    # its own.
    class Views

      # One page of an unbounded view, and the cap on one.
      #
      # **`show.routes` and `show.rib` are paged and `show.peers` is
      # not**, which is a scale decision rather than a style: a full
      # table is about a million prefixes and the recorded requirement
      # is that no endpoint builds a million element array, while a peer
      # list is bounded by the configuration file and is tens of rows.
      # docs/daemon.md has the envelope.
      PAGE_LIMIT = 500
      MAX_LIMIT  = 10_000

      attr_reader :speaker, :log_ring

      # :log is the LogRing `show.log` answers from, which only the
      # program that set up logging can have: see `Server#setup_log`.
      # With none, `show.log` answers no lines and says it keeps none.
      def initialize(speaker, arg = {})
        @speaker  = speaker
        @log_ring = arg[:log]
      end

      # The router, its peers and a summary, which is the shape
      # routescope's `#bgp(container)` wants.
      def status
        # One read of the table's status, shared with the peer rows, so
        # the summary and the rows under it are the same snapshot.
        base = rib_view && rib_view.status
        rows = peer_rows(base)
        { :router_id => @speaker.router_id,
          :as        => @speaker.my_as,
          :route_reflector => !reflector.nil?,
          :cluster_id      => reflector && reflector.cluster_id,
          :uptime    => uptime(@speaker.started_at),
          :peers     => rows,
          :summary   => ((base && base[:summary]) || {}).merge(
                          :peers       => rows.size,
                          :established => rows.count { |r| r[:state] == 'established' }) }.merge(evpn_status)
                                                                                   .merge(rpki_status)
                                                                                   .merge(srv6_status)
      end

      # With an srv6: block only: the locator, its prefix and structure,
      # where it came from (isisd or static), and why no SID is given out
      # when one is not (bgp/daemon/srv6.rb, docs/design/srv6-services.md).
      def srv6_status
        s = @speaker.respond_to?(:srv6) && @speaker.srv6
        return {} unless s
        { :srv6 => s.status || { 'locator' => nil, 'error' => s.rows.first&.fetch('error', nil) } }
      end

      # With an rpki: key only: the caches, how many are synchronised, and
      # the VRPs used (bgp/daemon/rpki.rb).
      def rpki_status
        @speaker.rpki ? { :rpki => @speaker.rpki.summary } : {}
      end

      # The RTR caches, one row each: address, port, preference, state,
      # Session ID, serial, the VRPs of each family, the three intervals,
      # and since when the state holds. Empty without an rpki: key.
      def rpki(params = {})
        rows_page(@speaker.rpki ? @speaker.rpki.cache_rows : [], params)
      end

      # The VRPs origin validation uses now, one page of them.
      def rpki_vrps(params = {})
        rows_page(@speaker.rpki ? @speaker.rpki.vrp_rows : [], params)
      end

      # The BMP stations bgp4rd reports to, one row each: where, its
      # state, how many sessions and messages, since when, the last
      # error. Empty without a bmp: key (bgp/daemon/bmp.rb).
      def bmp(params = {})
        rows_page(@speaker.bmp ? @speaker.bmp.rows : [], params)
      end

      # RFC 6811 section 2: a route not validated "SHOULD" be NotFound.
      # The VPN, VRF and EVPN rows say NotFound and that nobody looked,
      # so a reader can tell it from "no VRP covers it". Nothing without
      # an rpki: key.
      def not_validated(rows)
        return rows unless @speaker.rpki
        rows.collect { |r| r.merge('validation' => 'notfound', 'validated' => false) }
      end

      # With MAC-VRFs only: vtep4rd's socket and what stops a MAC-VRF, a
      # VNI vtep4rd lacks or has in learn mode (docs/design/evpn.md,
      # Configuration).
      def evpn_status
        m = @speaker.respond_to?(:macvrfs) && @speaker.macvrfs
        return {} unless m
        { :evpn => { :vtep => @speaker.vtep_path, :macvrfs => m.macvrfs.size, :errors => m.errors } }
      end

      # One row per configured neighbor: the session half from the
      # Speaker, the table half from `rib.view`.
      def peers
        peer_rows(rib_view && rib_view.status)
      end

      # The Loc-RIB, one row per prefix, its best path. One page of it;
      # see PAGE_LIMIT.
      #
      # A route this daemon originates and sends an srv6 neighbor with a
      # SID has srv6 too, as a received one does (own_srv6).
      def routes(params = {})
        page(params) { |prefix| rib_view.routes(prefix).collect { |r| own_srv6(r) } }
      end

      # Every candidate path per prefix, with the decision. One page of
      # it; see PAGE_LIMIT.
      def rib(params = {})
        page(params) do |prefix|
          rib_view.rib(prefix).collect { |r| r.merge(:paths => r[:paths].collect { |x| own_srv6(x, r[:prefix]) }) }
        end
      end

      # A local row, a route this daemon originates, with the srv6 its
      # UPDATE to an srv6 neighbor carries (Speaker#originated_srv6); any
      # other row as it is. docs/design/srv6-services.md, pull request 5.
      def own_srv6(row, prefix = row[:prefix])
        return row unless row[:local] && @speaker.respond_to?(:originated_srv6)
        s = @speaker.originated_srv6(prefix)
        s ? row.merge(:srv6 => s) : row
      end

      # One peer's Adj-RIB-In, as received, one page of it.
      #
      # **A `peer` parameter is required and an unknown one is refused by
      # name.** A per peer view with no peer has no sensible default: the
      # first configured neighbor would be an answer about a peer nobody
      # asked about, and every peer at once is the thing the page
      # envelope exists to prevent.
      def adj_in(params = {})
        address = peer_param(params)
        keyed(params, -> { rib_view.adj_in_prefixes(address) }) do |prefix|
          rib_view.adj_in(address, prefix)
        end
      end

      # What was advertised to one peer, one page of it, and what was not
      # advertised to it and why.
      #
      # **`skipped` rides beside the page rather than in it**, because it
      # is not keyed by the prefixes this page walks: a prefix that was
      # skipped is by definition not in the Adj-RIB-Out. It carries its
      # own total and is capped at the same limit, so a caller can see
      # there is more than it got. `Router#skipped` builds its whole list
      # either way, which is the library's own shape and is bounded by
      # the number of refusals rather than by the table.
      #
      # **`hand` rides beside it the same way and only when there is
      # something in it**: the prefixes sent to this peer by hand, whose
      # state at the peer the daemon does not know, with the verb and the
      # time. The rows above it are never patched for those; see
      # bgp/daemon/hand.rb.
      def adj_out(params = {})
        address = peer_param(params)
        snapshot do
          page = keyed(params, -> { rib_view.adj_out_prefixes(address) }) do |prefix|
            rib_view.adj_out(address, prefix)
          end
          skipped = rib_view ? rib_view.skipped(address) : []
          page = page.merge(:skipped => { :total => skipped.size,
                                          :rows => skipped.first(page[:limit]) })
          hand = @speaker.hand.rows(address)
          next page if hand.empty?
          page.merge(:hand => { :total => hand.size, :rows => hand.first(page[:limit]) })
        end
      end

      # What the daemon believes is in the kernel table, one page of it,
      # and what the kernel refused.
      #
      # **Believed and not read back.** `Fib` records what a command that
      # exited 0 did, so these rows are bgp4r's own account; `ip route
      # show` is the other question and a person asks it with `ip`.
      #
      # The facts that are not per prefix ride beside the page under
      # `fib`, for the reason `adj_out`'s `skipped` does, and `fib
      # .configured` is what tells a daemon with no `fib:` in its
      # configuration from one whose table happens to be empty: both
      # answer no rows.
      def fib(params = {})
        snapshot do
          page = keyed(params, -> { rib_view.fib_prefixes }) { |prefix| rib_view.fib_routes(prefix) }
          page.merge(:fib => rib_view ? rib_view.fib : no_fib)
        end
      end

      # BGP-LS routes, one row per route, one page of them: the ones this
      # speaker sent as a Producer, with `peer` null, then the ones it
      # received, per peer. Outside the RIB, so outside its lock: see
      # bgp/daemon/link_state_table.rb for the row.
      def link_state(params = {})
        rows = @speaker.link_state_rows
        offset, limit = window(params)
        nxt = offset + limit
        envelope(rows[offset, limit].to_a, rows.size, offset, limit, nxt < rows.size ? nxt : nil)
      end

      # Unreachability reports, one row per prefix, one page of them: the
      # ones this speaker makes, with `peer` null, then the ones it
      # received, per peer. Outside the RIB: see
      # bgp/daemon/unreachability.rb. `family` (ipv4, ipv6 or evpn) and
      # `prefix` narrow it.
      def unreachability(params = {})
        p = (params || {}).to_h { |k, v| [k.to_s, v] }
        rows = @speaker.unreachability_rows
        rows = rows.select { |r| r['family'] == p['family'].to_s } if p['family']
        rows = rows.select { |r| r['prefix'] == p['prefix'].to_s } if p['prefix']
        rows_page(rows, p.slice('offset', 'limit'))
      end

      # The VPN-IPv4 routes received (AFI 1 / SAFI 128), one row per
      # route, one page of them, sorted by RD, then prefix, then peer.
      # Outside the RIB, so outside its lock: see bgp/rib/vpn_table.rb for
      # the row. docs/design/l3vpn-pe.md, pull request 1.
      def vpn(params = {})
        rows_page(not_validated(@speaker.vpn_rows), params)
      end

      # The EVPN routes received, types 2 and 3 (AFI 25 / SAFI 70), one
      # row per path, one page of them. `route_type`, `rd` and `mac`
      # narrow it. See bgp/rib/evpn_table.rb for the row;
      # docs/design/evpn.md, pull request 1.
      def evpn(params = {})
        p = (params || {}).to_h { |k, v| [k.to_s, v] }
        rows = not_validated(@speaker.evpn_rows)
        rows = rows.select { |r| r['route_type'] == Integer(p['route_type']) } if p['route_type']
        rows = rows.select { |r| r['rd'] == p['rd'].to_s } if p['rd']
        rows = rows.select { |r| r['mac'] == p['mac'].to_s.downcase } if p['mac']
        rows_page(rows, p.slice('offset', 'limit'))
      end

      # The MAC-VRFs, one row each: VNI, RD, Route Targets, vtep4rd's
      # state for the VNI, the flood VTEPs and how many MACs.
      # bgp/rib/macvrfs.rb, docs/design/evpn.md pull request 2.
      def macvrfs(params = {})
        rows_page(@speaker.macvrf_rows, params)
      end

      # One MAC-VRF's MACs, `vni` required: the remote ones from type 2
      # routes and the local ones vtep4rd learned on its ports.
      def macvrf(params = {})
        p = (params || {}).to_h { |k, v| [k.to_s, v] }
        vni = Integer(p['vni'], exception: false)
        raise ArgumentError, 'show.macvrf: vni is required, a number' unless vni
        rows = @speaker.macvrf_mac_rows(vni)
        unless rows
          vnis = @speaker.macvrf_rows.collect { |r| r['vni'] }
          raise ArgumentError, "show.macvrf: no MAC-VRF for VNI #{vni}; this bgp4rd has #{vnis.empty? ? 'none' : vnis.join(', ')}"
        end
        rows_page(rows, p.slice('offset', 'limit'))
      end

      # One page of rows, as show.vpn and the VRF views answer them.
      def rows_page(rows, params)
        offset, limit = window(params)
        nxt = offset + limit
        envelope(rows[offset, limit].to_a, rows.size, offset, limit, nxt < rows.size ? nxt : nil)
      end

      # The PE's VRFs, one row each: name, table, RD, Route Targets, the
      # device's state, and how many routes it imported and installed.
      # bgp/rib/l3vpn.rb, docs/design/l3vpn-pe.md pull request 2.
      def vrfs(params = {})
        rows_page(@speaker.vrfs_rows, params)
      end

      # The routes each VRF imported, installed or not, one row each:
      # prefix, RD, next hop, VPN labels, transport and its labels, gateway
      # and device, installed, and why not. `vrf` picks one VRF.
      def vrf(params = {})
        rows_page(not_validated(@speaker.vrf_route_rows(params['vrf'] || params[:vrf])), params)
      end

      # The label of each VRF that sends its routes, and whether the
      # kernel has its label route, which pops it into the VRF.
      def vpn_labels(params = {})
        rows_page(@speaker.vpn_label_rows, params)
      end

      # Each SRv6 SID this PE gives out, one row each: the SID, its
      # function and behaviour, its VRF and table, the family it serves,
      # and the kernel's state, `installed` or why not; `none` before the
      # locator is known (bgp/daemon/srv6.rb).
      def srv6_sids(params = {})
        rows_page(@speaker.respond_to?(:srv6) && @speaker.srv6 ? @speaker.srv6.rows : [], params)
      end

      # The last lines this daemon logged, oldest first.
      #
      # `count` is how many, clamped. `kept` is how many the ring holds
      # and `keeps` its capacity, so a reader can tell the whole log from
      # the tail of one; `keeps` 0 says nothing is kept at all, which is a
      # Views built without one rather than a daemon with an empty log.
      #
      # **Text and not structure, which is where this parts company with
      # ospfv2's `show.log`**: see `bgp/daemon/log_ring.rb`, which has the
      # decision and the three things it rejected. A program wanting
      # structure reads `events.subscribe`.
      def log(params = {})
        count = integer(params, 'count', 100)
        ring  = @log_ring
        { :lines => ring ? ring.lines(count) : [],
          :kept  => ring ? ring.size : 0,
          :keeps => ring ? ring.keeps : 0 }
      end

      # The Loc-RIB the way a router prints it, through
      # `bgp/rib/show.rb`'s three styles, as one String.
      #
      # **The only method here that answers text, and the only reason it
      # does is that `Show` takes a Rib::Table.** `bgp/rib/view.rb`
      # exists so that nothing outside has to parse those styles, and
      # this does not change that: a driver reads `show.routes` and
      # `show.rib`, and this is for a person at `bgp4r-cli -c 'show
      # bgp'`. The three styles are **in the style of** those commands
      # and not copies, so no test may depend on this text byte for
      # byte.
      #
      # It is **not paged**, which is honest rather than tidy: a
      # vendor's `show bgp` prints the table and this prints the table.
      # A million prefixes of it is a million prefixes of it, which is
      # what `| head` is for, and a paged vendor style would be a
      # format no router has.
      # **It checks no style of its own, and the first draft did.** A
      # guard here against `Rib::Show::STYLES` passed every sabotage,
      # because `Show.new` already refuses an unknown style and names
      # the ones there are: the guard was a second statement of a check
      # the library makes, which is the shape #223 found as a constant
      # nothing read. One place refuses a style and it is `Show`.
      def text(params = {})
        return '' unless @speaker.rib
        style = (params['style'] || params[:style] || 'ios').to_s
        prefix = params['prefix'] || params[:prefix]
        @speaker.rib.show(style.to_sym, prefix)
      end

      private

      # The configured peers, each with the table's row merged on where
      # there is one.
      #
      # **A peer the table has never seen still answers `received`,
      # `sent` and `best`, as 0**, and that is the key rule
      # bgp/rib/view.rb states rather than a convenience: a key present
      # with a value is an answer, and a peer with no session holds no
      # routes, which is a known answer and not a missing one. Leaving
      # the keys out would make routescope's `bgp_peers` row, which is
      # `address remote_as state description uptime received sent`, show
      # blanks for the peers that are down, which are the interesting
      # ones. `sent` appears only in router mode, where `rib.view` puts
      # it, because a speaker that advertises nothing has no Adj-RIB-Out
      # to count.
      def peer_rows(table_status)
        from_table = ((table_status && table_status[:peers]) || []).to_h { |r| [r[:address], r] }
        @speaker.peers.map do |peer|
          defaults = { :received => 0, :best => 0 }
          defaults[:sent] = 0 if @speaker.router
          row = defaults.merge(from_table[peer.address] || {}).merge(session_row(peer))
          # How many prefixes were sent to this peer by hand, present only
          # when there are some, so a row reads as it always has until
          # something is. See bgp/daemon/hand.rb.
          hand = @speaker.hand.count(peer.address)
          row = row.merge(:hand => hand) unless hand.zero?
          # The BFD session's state, present only on a neighbor with
          # `bfd: true`: `up`, `down`, `init`, `admin_down`, or `unknown`
          # while bfdd4r has not told one. See bgp/daemon/bfd.rb.
          row = row.merge(:bfd => @speaker.bfd.state(peer.address) || 'unknown') if peer.bfd?
          # GTSM, present only on a neighbor with `ttl_security`: the hops
          # it is away and the lowest TTL its packets may arrive with.
          # See bgp/daemon/gtsm.rb.
          if peer.ttl_security
            row = row.merge(:ttl_security => { :hops => peer.ttl_security,
                                               :min_ttl => BGP::Daemon::Gtsm.minimum(peer.ttl_security) })
          end
          # TCP authentication, present only on a neighbor with one: `md5`
          # for `password`, `tcp-ao` for `tcp_ao`. Never a key. See
          # bgp/daemon/tcp_auth.rb.
          row = row.merge(:auth => 'md5') if peer.password
          row = row.merge(:auth => 'tcp-ao') if peer.config['tcp_ao']
          # The families this session's End-of-RIB came for, RFC 4724
          # section 2, as {afi, safi} in the order they came. Present once
          # one has, so every other row reads as it always has.
          eor = peer.recorder.data['end_of_rib_received']
          row = row.merge(:end_of_rib_received => eor.collect { |f| { :afi => f['afi'], :safi => f['safi'] } }) unless eor.nil? || eor.empty?
          # Route refresh, RFC 2918 and RFC 7313: the ROUTE-REFRESH messages
          # this session read and sent, by subtype (`normal`, `borr`,
          # `eorr`, `other`), the requests it answered and ignored, how
          # many of the peer's routes are stale now, after a BoRR, and the
          # families waiting for their EoRR. Present once there is a
          # message. bgp/daemon/refresh.rb.
          rr = peer.route_refresh.counts
          unless rr['received'].empty? && rr['sent'].empty? && rr['ignored'].zero?
            row = row.merge(:refresh => { :received => rr['received'].transform_keys(&:to_sym),
                                          :sent => rr['sent'].transform_keys(&:to_sym),
                                          :answered => rr['answered'], :ignored => rr['ignored'],
                                          :stale => @speaker.stale_size(peer),
                                          :waiting => peer.route_refresh.waiting.collect { |a, s| { :afi => a, :safi => s } } })
          end
          # Graceful restart, RFC 4724's Receiving Speaker, on a peer with
          # `graceful_restart`: `restarting` while the peer is away and its
          # routes are kept, `helper` while a family waits for its
          # End-of-RIB, nil otherwise; the families held; the seconds left
          # on the Restart Time or the stale timer. bgp/daemon/graceful_restart.rb.
          row = row.merge(:graceful_restart => peer.graceful_restart.row) if peer.graceful_restart.configured?
          # A CE's VRF, and the counts of each family the session carries,
          # present only on a CE's row or a session with a VPN family, so
          # a unicast speaker's rows read as they always have.
          # routescope's l3vpn-views spec, pull request 1.
          row = row.merge(:vrf => peer.vrf) if peer.vrf
          # The session's own address, what the kernel bound its TCP
          # socket to, present only while there is a socket: no session,
          # or one ended, has no local end, and a row reads as it always
          # has. FRR gives the same as `hostLocal` in `show bgp neighbors
          # json`. Its reader is routescope's docs/design/device-topology.md,
          # pull request 2, which puts a session on the port that holds
          # this address, in the row's `vrf` when it has one.
          local = local_address(peer)
          row = row.merge(:local_address => local) if local
          fams = families(peer, row)
          row = row.merge(:families => fams) if fams
          # Whether this peer is a client of ours, RFC 4456 section 6,
          # present only on a reflector, as `hand` is present only when
          # there is some: a row on a speaker that reflects nothing reads
          # as it always has.
          reflector ? row.merge(:route_reflector_client => client?(peer)) : row
        end
      end

      # What one peer received and was sent, per family, or nil.
      #
      # A CE's session is IPv4 unicast in its VRF, outside the RIB, so its
      # counts come from the CE table and what goes back to the CE: its
      # `received` above, which is the RIB's, stays 0. A session that
      # negotiated VPN-IPv4 or VPN-IPv6 lists `unicast`, which is the
      # row's own `received` and `sent` (IPv4 and IPv6 together, as the
      # RIB counts them), then each VPN family: received from the VPN
      # table, sent by this PE's VRFs and by the reflector.
      def families(peer, row)
        return [ce_family(peer)] if peer.vrf
        vpn = peer.established? ? BGP::Rib::VpnTable.families(peer.session_info) : []
        evpn = peer.established? && @speaker.evpn && BGP::Rib::EvpnTable.negotiated?(peer.session_info)
        return nil if vpn.empty? && !evpn
        received = @speaker.vpn ? @speaker.vpn.counts(peer.address) : {}
        sent = Hash.new(0)
        [@speaker.vpn_exporter && @speaker.vpn_exporter.sent_counts(peer),
         @speaker.vpn_reflector && @speaker.vpn_reflector.sent_counts(peer.address)].compact.each do |h|
          h.each { |name, n| sent[name] += n }
        end
        [{ :family => 'unicast', :received => row[:received], :sent => row[:sent] }] +
          vpn.collect do |afi, _safi|
            name = afi == 2 ? 'vpn-ipv6' : 'vpn-ipv4'
            { :family => name, :received => received.fetch(name, 0), :sent => sent[name] }
          end + (evpn ? [evpn_family(peer)] : [])
      end

      # EVPN: the routes held from the peer, types 2 and 3, and
      # `other_types`, the routes of other types it announced, which the
      # table does not keep (docs/design/evpn.md, decision 1). `sent`
      # counts this PE's own routes (pull request 3) and the routes it
      # reflected (pull request 4).
      def evpn_family(peer)
        c = @speaker.evpn.counts(peer.address)
        sent = @speaker.respond_to?(:evpn_exporter) && @speaker.evpn_exporter ? @speaker.evpn_exporter.sent_count(peer) : 0
        sent += @speaker.evpn_reflector.size(peer.address) if @speaker.respond_to?(:evpn_reflector) && @speaker.evpn_reflector
        { :family => 'evpn', :received => c[:received], :sent => sent, :other_types => c[:other_types] }
      end

      def ce_family(peer)
        ce, out = @speaker.ce_table, @speaker.vrf_ce_exporter
        { :family => 'ipv4', :received => ce ? ce.received(peer.vrf, peer.address) : 0,
          :sent => out ? out.size(peer.address) : 0 }
      end

      # The export rules when this speaker reflects, or nil.
      def reflector
        e = @speaker.router && @speaker.router.export
        e && e.route_reflector? ? e : nil
      end

      # Export#client? asks a Rib::Peer, and reads only its address and
      # whether it is internal, so the router ID here is a placeholder
      # nothing reads: the peer's own may not have arrived yet.
      def client?(peer)
        reflector.client?(BGP::Rib::Peer.new(address: peer.address, remote_as: peer.remote_as,
                                             router_id: '0.0.0.0', local_as: @speaker.my_as))
      end

      def rib_view
        rib = @speaker.rib
        rib && rib.view
      end

      # A page of a per prefix view.
      #
      # `prefix` answers that one prefix and ignores `offset`, because a
      # caller naming a prefix is asking a question with one answer.
      #
      # **The whole page is built inside one `Table#synchronize`**, which
      # is what makes it a coherent snapshot rather than N reads of a RIB
      # that may be deciding in between. The lock is reentrant, so the
      # view's own `synchronize` nests inside it. What is still
      # materialised is the sorted prefix list, because that is where
      # `View#prefixes` sorts; the rows, which are the expensive part,
      # are built for one page only.
      def page(params, &block)
        keyed(params, -> { rib_view.prefixes }, &block)
      end

      # A page of a view keyed by prefix, given the sorted key list and a
      # block that builds one key's rows.
      #
      # **One envelope builder and one window, read by every paged view**,
      # which is why `page` is three lines: `show.routes` and `show.rib`
      # walk the Loc-RIB's prefixes, `show.adj_in` and `show.adj_out` one
      # peer's, and `show.fib` the installed ones, and all five answer the
      # same shape because they come through here. A second envelope would
      # be a second set of rules about what `next_offset` nil means.
      def keyed(params, keys_fn)
        return empty_page(params) unless rib_view
        prefix = params['prefix'] || params[:prefix]
        offset, limit = window(params)
        snapshot do
          keys = keys_fn.call
          if prefix
            rows = yield(prefix)
            envelope(rows, rows.size, 0, limit)
          else
            rows = keys[offset, limit].to_a.flat_map { |p| yield(p) }
            nxt = offset + limit
            envelope(rows, keys.size, offset, limit, nxt < keys.size ? nxt : nil)
          end
        end
      end

      # The page envelope, and the one place it is built.
      #
      # **`next_offset` nil is what says the walk is over**, which is why
      # the envelope exists at all: a caller handed a short list cannot
      # tell the end of the table from a truncated answer, and `total`
      # beside it says which. One builder, so a view added later cannot
      # answer a page that means something slightly different.
      def envelope(rows, total, offset, limit, next_offset = nil)
        { :rows => rows, :total => total, :offset => offset,
          :limit => limit, :next_offset => next_offset }
      end

      def empty_page(params)
        _offset, limit = window(params)
        envelope([], 0, 0, limit)
      end

      # Runs the block holding the table's lock, so everything in one
      # answer is one state rather than N reads of a RIB that may be
      # deciding in between. The lock is reentrant and public for exactly
      # this, so a view's own synchronize and a nested page both nest
      # inside it. With no table there is no lock and nothing to protect.
      def snapshot
        return yield unless @speaker.rib
        @speaker.rib.synchronize { yield }
      end

      # The `peer` parameter of a per peer view: an address this bgp4rd is
      # configured to have, or an ArgumentError naming the ones it has.
      # `Speaker#peer!` does the refusal, so one place names them and a
      # control method and a view answer the same message.
      def peer_param(params)
        address = params['peer'] || params[:peer]
        raise ArgumentError, 'peer is required: the address of one neighbor' if address.nil?
        @speaker.peer!(address).address
      end

      # What `show.fib` says when there is no table at all, so the answer
      # has the same keys either way.
      def no_fib
        { :configured => false, :backend => nil, :total => 0, :failed => [], :skipped => [] }
      end

      # `offset` and `limit` from a request, clamped. A limit of 0 or
      # less, or one above MAX_LIMIT, is the caller asking for something
      # this cannot answer, so it is clamped rather than refused: the
      # answer carries the limit it used, so a caller can see what it
      # got.
      def window(params)
        offset = integer(params, 'offset', 0)
        limit  = integer(params, 'limit', PAGE_LIMIT)
        [offset.negative? ? 0 : offset, limit.clamp(1, MAX_LIMIT)]
      end

      def integer(params, name, default)
        v = params[name]
        v = params[name.to_sym] if v.nil?
        return default if v.nil?
        Integer(v)
      rescue ArgumentError, TypeError
        # Both, because Integer('lots') raises ArgumentError and
        # Integer([]) raises TypeError, and the refusal has to name the
        # key either way: "invalid value for Integer()" says nothing
        # about which parameter the caller got wrong.
        raise ArgumentError, "#{name} must be an integer, got #{v.inspect}"
      end

      # The session half of a peer row.
      #
      # **The state is lowercased here and that is a contract rather than
      # a style.** routescope validates against a closed list,
      # `idle connect active opensent openconfirm established`, and drops
      # a value outside it, so a capitalised state shows as an empty peer
      # list and not as an error. Measured on 2026-11-02: the states
      # bgp4r's FSM actually reaches are `:Idle`, `:Active`, `:OpenSent`,
      # `:OpenConfirm` and `:Established`, and all five are in that list
      # once downcased. bgp4r never enters `:Connect`, going straight to
      # `:Active` when it opens the socket, and `:OpenRecv` appears in
      # Neighbor's `is_*?` helpers and is never set.
      #
      # **`capabilities` is the structured form and not a list of
      # names**, which departs from docs/daemon.md's example. A name like
      # `as4_byte` is what a script *asks* for, and
      # `Neighbor::CAPABILITIES` maps six such spellings onto `CAP::As4`
      # alone, so there is no reverse mapping to answer with. What is
      # here is the capability's class name and its own `to_hash`, which
      # is what the lab state file already carries and is strictly more
      # information than a name.
      def session_row(peer)
        d = peer.recorder.data
        { :address      => peer.address,
          :remote_as    => peer.remote_as,
          :router_id    => d['peer_router_id'],
          :description  => peer.description,
          :type         => peer.ebgp? ? :ebgp : :ibgp,
          :state        => peer.state.to_s.downcase,
          :uptime       => uptime(peer.recorder.established_at),
          :flaps        => peer.recorder.flaps,
          :inq          => inq(peer),
          :outq         => outq(peer),
          :held         => held(peer),
          :last_error   => d['last_error'],
          :updates      => d['updates_received'],
          :capabilities => d['peer_capabilities'] }
      end

      # The local IP address of the peer's session socket, or nil when
      # there is no open one. The socket is reached the way bgp/daemon/bmp.rb
      # reaches it for a Peer Up, through the Neighbor. A CE's socket is
      # bound to its VRF device, so the kernel answers the address in that
      # VRF. An IPv6 listener's IPv4 peer arrives as ::ffff:a.b.c.d, which
      # is answered as a.b.c.d, the address the port holds. A session that
      # ended leaves its closed socket in the Neighbor, and reading a
      # closed one raises IOError, which is the rescue: no socket.
      def local_address(peer)
        s = peer.neighbor && peer.neighbor.socket
        return nil unless s
        a = s.local_address
        return nil unless a.ip?
        (a.ipv6? && a.ipv6_v4mapped? ? a.ipv6_to_ipv4 : a).ip_address
      rescue IOError, SystemCallError
        nil
      end

      # What is left to do for one session, which is what a console
      # asks to say whether this speaker is done with its work (routescope's
      # `bgp_drained`). Three counts and not one, because they are three
      # different waits:
      #
      #   inq   received and not yet in the table: events the session has
      #         not dispatched, plus its UPDATEs the RIB worker has not
      #         applied
      #   outq  not yet on the wire: messages in the session's output
      #         queue, plus the RIB worker's items that send something,
      #         which belong to no one peer and so count against each
      #   held  routes the MinRouteAdvertisementInterval is holding back
      #         for this peer on purpose (RFC 4271 section 9.2.1.1). They
      #         still have to go, so a speaker holding one is not done
      #
      # nil is not reported: a session with no Neighbor yet has no queues,
      # and a speaker with no table has no worker and no router.
      def inq(peer)
        n = peer.neighbor
        return nil unless n
        feed = @speaker.rib && @speaker.rib.feed
        n.inq + (feed ? feed.unapplied(n) : 0)
      end

      def outq(peer)
        n = peer.neighbor
        return nil unless n
        feed = @speaker.rib && @speaker.rib.feed
        n.pending + (feed ? feed.unsent : 0)
      end

      def held(peer)
        r = @speaker.router
        return nil unless r
        r.waiting.count { |p, _| p.address == peer.address }
      end

      # Whole seconds since t, or nil when there is no t. nil means the
      # session is not up, which is the key rule bgp/rib/view.rb states:
      # a key present with nil is an answer and not a gap.
      def uptime(t)
        t && (Time.now - t).round
      end

    end

  end
end
