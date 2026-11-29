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

require 'socket'
require 'bgp/version'
require 'bgp/events'
require 'bgp/bmp'
require 'bgp/bmp/routes'
require 'bgp/daemon/end_of_rib'

module BGP
  module Daemon

    # BMP in bgp4rd, RFC 7854: bgp4rd is the monitored router and dials
    # each station of the `bmp:` key.
    #
    #   bmp:
    #     stations: [{ address: 10.0.0.9, port: 5000 }]
    #     monitor: [pre_policy, post_policy, loc_rib]
    #     stats_interval: 60
    #
    # To each station, once its session is up: an Initiation, then for
    # each Established peer a Peer Up with both OPENs, that peer's
    # Adj-RIB-In as Route Monitoring and an End-of-RIB for each family
    # the session negotiated (section 3.3). Then each UPDATE a peer sends
    # as a Route Monitoring, a Peer Down when a session ends, a Stats
    # Report for each peer every stats_interval seconds, and a Termination
    # when bgp4rd stops. Nothing a station sends is used (section 3.2:
    # "No BMP message is ever sent from the monitoring station to the
    # monitored router"); it is read and dropped.
    #
    # Only the global table's peers are monitored; a CE's session in a
    # VRF is not. `pre_policy` is each Adj-RIB-In as received.
    # `post_policy` is each route as Table#import left it, the routes the
    # decision reads, with the L flag set (RFC 7854 section 5), and
    # without a route that `invalid: reject` keeps out of the decision;
    # it needs the table. `loc_rib` is the global table's best routes
    # (RFC 9069), one emulated peer of type 3, up while a station's
    # session is; it needs the table too.
    #
    # docs/design/bgp-operations.md 8c to 8e, docs/bmp.md section 7.
    class BmpMonitor

      KIND = BGP::Events.register_kind(:bmp)

      KEYS = %w[stations monitor stats_interval sys_name sys_descr].freeze
      STATION_KEYS = %w[address port retry].freeze
      MONITOR = %w[pre_policy post_policy loc_rib].freeze
      MONITOR_DEFAULT = %w[pre_policy].freeze

      # bgp4r-bmp's (bgp/bmp/station.rb): RFC 7854 names no port.
      PORT = 5000
      STATS_INTERVAL = 60

      # Section 3.2: "a default initial backoff of 30 seconds and a
      # maximum of 720 seconds is suggested".
      BACKOFF = 30
      BACKOFF_MAX = 720

      # Peer Down reasons, section 4.9.
      LOCAL_NOTIFICATION = 1
      LOCAL_NO_NOTIFICATION = 2
      REMOTE_NOTIFICATION = 3
      REMOTE_NO_NOTIFICATION = 4

      # RFC 4271 section 8.1.2's events, for reason 2's FSM Event.
      MANUAL_STOP = 2
      HOLD_TIMER_EXPIRES = 10

      # Termination reason 0, "Session administratively closed".
      ADMINISTRATIVELY_CLOSED = 0

      # RFC 9069 section 5.3: the Loc-RIB peer's Peer Down reason, with
      # the TLVs its Peer Up had. Section 5.2.1: the TLV, type 3, is
      # "global" for the global instance.
      LOC_RIB_DOWN = 6
      TABLE_NAME = 3
      GLOBAL = 'global'

      # The families the global table holds, one Multiprotocol capability
      # each in the Loc-RIB peer's OPEN (RFC 9069 section 5.2).
      LOC_RIB_FAMILIES = [[1, 1], [2, 1]].freeze

      # RFC 6793 section 9: the OPEN's My AS when ours needs four octets.
      AS_TRANS = 23_456

      def self.check(config)
        raise ArgumentError, "bmp: a mapping with #{KEYS.join(', ')}, got #{config.inspect}" unless config.is_a?(Hash)
        unknown = config.keys.collect(&:to_s) - KEYS
        raise ArgumentError, "bmp: unknown key(s) #{unknown.join(', ')}: use #{KEYS.join(', ')}" unless unknown.empty?
        stations = config['stations']
        raise ArgumentError, 'bmp: stations is a list of at least one station' unless stations.is_a?(Array) && !stations.empty?
        stations.each do |s|
          raise ArgumentError, "bmp: a station is a mapping with #{STATION_KEYS.join(', ')}, got #{s.inspect}" unless s.is_a?(Hash)
          bad = s.keys.collect(&:to_s) - STATION_KEYS
          raise ArgumentError, "bmp: a station has #{STATION_KEYS.join(', ')}, not #{bad.join(', ')}" unless bad.empty?
          raise ArgumentError, "bmp: a station needs an address, got #{s.inspect}" unless s['address']
          port = Integer(s.fetch('port', PORT))
          raise ArgumentError, "bmp: port #{port} is not 1 to 65535" unless (1..65_535).cover?(port)
          Float(s['retry']) if s.key?('retry')
        end
        names = stations.collect { |s| [IPAddr.new(s['address'].to_s).to_s, Integer(s.fetch('port', PORT))] }
        raise ArgumentError, 'bmp: a station is listed twice' unless names.uniq.size == names.size
        monitor = Array(config.fetch('monitor', MONITOR_DEFAULT))
        bad = monitor.collect(&:to_s) - MONITOR
        raise ArgumentError, "bmp: monitor #{bad.join(', ')}: this bgp4rd monitors #{MONITOR.join(', ')} only" unless bad.empty?
        raise ArgumentError, 'bmp: monitor is a list of at least one view' if monitor.empty?
        interval = Float(config.fetch('stats_interval', STATS_INTERVAL))
        raise ArgumentError, "bmp: stats_interval #{interval} is not positive" unless interval.positive?
        config
      rescue IPAddr::Error, TypeError, ArgumentError => e
        raise ArgumentError, e.message.start_with?('bmp: ') ? e.message : "bmp: #{e.message}"
      end

      # What bgp4rd keeps of one peer's session, from its Established to
      # its end. A peer is up while it is the one in @peers for its
      # address.
      class Peer
        attr_reader :address, :routes, :post, :rejected, :neighbor
        attr_accessor :header, :session_info, :local_address, :local_port, :remote_port,
                      :notification, :notification_sent, :treat_as_withdraw_updates, :treat_as_withdraw_prefixes,
                      :rejected_count

        def initialize(address, neighbor)
          @address = address
          @neighbor = neighbor
          @routes = {}
          # The post-policy view: [prefix, path_id] => [prefix, path_id,
          # attributes, next hop], and the paths policy rejected.
          @post = {}
          @rejected = {}
          @rejected_count = 0
          @treat_as_withdraw_updates = 0
          @treat_as_withdraw_prefixes = 0
        end
      end

      # One station: its address, its session and what waits to be sent.
      class Station
        attr_reader :address, :port, :retry
        attr_accessor :state, :socket, :queue, :connected_at, :sessions, :last_error, :sent

        def initialize(config)
          @address = IPAddr.new(config['address'].to_s).to_s
          @port = Integer(config.fetch('port', PORT))
          @retry = config.key?('retry') ? Float(config['retry']) : BACKOFF
          @state = 'connecting'
          @sessions = 0
          @sent = 0
        end

        def name ; @address.include?(':') ? "[#{@address}]:#{@port}" : "#{@address}:#{@port}" ; end

        # The wait before dial n, n from 1: retry doubling to 720 s.
        def backoff(n) ; [@retry * (2**(n - 1)), BACKOFF_MAX].min ; end

        def to_h
          { :station => name, :state => @state, :sessions => @sessions, :messages => @sent,
            :connected_at => @connected_at && @connected_at.utc.strftime('%Y-%m-%dT%H:%M:%SZ'), :last_error => @last_error }
        end
      end

      attr_reader :stations, :stats_interval, :monitor

      def pre? ; @monitor.include?('pre_policy') ; end
      def post? ; @monitor.include?('post_policy') ; end
      def loc? ; @monitor.include?('loc_rib') ; end

      # speaker: whose peers. :clock a ->() giving the time stamped on
      # each message; :sleep a ->(seconds), how a dial waits.
      def initialize(speaker, config, arg = {})
        BmpMonitor.check(config)
        @speaker = speaker
        @logger = arg[:logger]
        @clock = arg[:clock] || -> { Time.now }
        @sleep = arg[:sleep] || ->(seconds) { sleep(seconds) }
        @stats_interval = Float(config.fetch('stats_interval', STATS_INTERVAL))
        @sys_name = (config['sys_name'] || Socket.gethostname).to_s
        @sys_descr = (config['sys_descr'] || "bgp4r #{BGP::VERSION}").to_s
        @stations = config['stations'].collect { |s| Station.new(s) }
        @monitor = Array(config.fetch('monitor', MONITOR_DEFAULT)).collect(&:to_s)
        # Section 2: the post-policy view is what policy left, so it needs
        # the table that applies it.
        %w[post_policy loc_rib].each do |view|
          next unless @monitor.include?(view) && !(speaker && speaker.rib)
          raise ArgumentError, "bmp: monitor #{view} needs the RIB: add rib: true"
        end
        @lock = Mutex.new
        @peers = {}
        # The Loc-RIB as the monitor keeps it: prefix => [entry, seconds,
        # microseconds], the entry as post_entry makes it and the time
        # the route was installed (RFC 9069 section 5.1).
        @loc = {}
        @threads = []
      end

      # How long stop waits for a station's Termination to go.
      STOP_WAIT = 2

      def start
        @listener = ->(ev) { notification_event(ev) }
        @speaker.events.on_event(&@listener)
        watch_imports if post?
        watch_loc_rib if loc?
        @stations.each { |s| @threads << Thread.new { dial(s) } }
        @threads << Thread.new { stats_loop }
        self
      end

      # Section 4.5: a Termination to each station up, then its session
      # closes, and no station is dialed again.
      def stop
        @stopping = true
        queues = @lock.synchronize { @stations.collect(&:queue).compact }
        queues.each { |q| q << loc_rib_down.encode if loc? ; q << termination.encode << :close }
        deadline = Time.now + STOP_WAIT
        sleep 0.01 until @lock.synchronize { live.empty? } || Time.now > deadline
        # A writer still stuck is killed, and its session's ensure closes
        # the station.
        @threads.each(&:kill)
        @speaker.events.remove_event_listener(@listener) if @listener
        @speaker.rib.off_import(@import_listener) if @import_listener
        @speaker.rib.off_change(@change_listener) if @change_listener
        self
      end

      # The post-policy view follows the table's imports.
      def watch_imports
        @import_listener = ->(prefix, rib_peer, path_id, route) { imported(prefix, rib_peer, path_id, route) }
        @speaker.rib.on_import(&@import_listener)
      end

      # The Loc-RIB follows the table's changes. What it holds already is
      # taken under the table's lock as the listener goes on, so no change
      # falls between; its install time is not known, which section 5.1
      # writes as zero.
      def watch_loc_rib
        @change_listener = ->(change) { loc_rib_changed(change) }
        rib = @speaker.rib
        rib.synchronize do
          rib.on_change(&@change_listener)
          @lock.synchronize { rib.loc_rib.each { |prefix, best| @loc[prefix] = [post_entry(best), 0, 0] } }
        end
      end

      # The stations, one row each, for show.bmp.
      def rows ; @lock.synchronize { @stations.collect { |s| s.to_h.merge(:monitor => @monitor) } } ; end

      ### A peer's session, as the speaker runs it

      # Watches one session: its messages and its states.
      def attach(address, neighbor)
        peer = Peer.new(address, neighbor)
        neighbor.add_observer(Observer.new(self, peer))
        neighbor.on_state_change do |now, was|
          if now == :Established && was != :Established
            peer_up(peer)
          elsif was == :Established && now != :Established
            peer_down(peer)
          end
        end
      end

      # The neighbor's observer: each message it receives.
      class Observer
        def initialize(monitor, peer)
          @monitor = monitor
          @peer = peer
        end

        def update(msg)
          @monitor.received(@peer, msg) if msg.is_a?(BGP::Update)
        end
      end

      # A NOTIFICATION sent or received, which BGP::Neighbor publishes as
      # an event before the session goes down. The first one is the
      # Peer Down's, as Neighbor#down_cause's first cause is.
      def notification_event(ev)
        return unless ev.kind == :notification
        @lock.synchronize do
          p = @peers[ev.peer]
          next unless p && p.notification.nil?
          octets = ev.data[:octets] ? [ev.data[:octets]].pack('H*') : ''
          p.notification = BGP::Notification.new(ev.data[:code], ev.data[:subcode], octets)
          p.notification_sent = ev.data[:direction] == 'send'
        end
      end

      def peer_up(peer)
        n = peer.neighbor
        sock = n.socket
        @lock.synchronize do
          peer.session_info = n.session_info
          peer.header = BGP::Bmp::Per_peer.new(peer.address, n.rmt_as.to_i, n.rmt_bgp_id.to_s, 0,
                                               flags_for(peer.address, n.session_info), '0' * 16, *timestamp)
          peer.local_address = sock&.local_address&.ip_address || '0.0.0.0'
          peer.local_port = sock&.local_address&.ip_port.to_i
          peer.remote_port = sock&.remote_address&.ip_port.to_i
          @peers[peer.address] = peer
          send_all(peer_up_message(peer).encode)
          eors(peer).each { |o| send_all(o) }
        end
        publish('peer_up', "peer #{peer.address} up, reported to #{live.size} station(s)", :peer => peer.address)
      end

      def peer_down(peer)
        reason = nil
        @lock.synchronize do
          next unless up?(peer)
          @peers.delete(peer.address)
          reason, data = down_reason(peer)
          send_all(BGP::Bmp::Peer_down.new(stamped(peer), reason, data).encode)
        end
        publish('peer_down', "peer #{peer.address} down, reason #{reason}", :peer => peer.address, :reason => reason) if reason
      end

      # One UPDATE from a peer: kept, and sent on as Route Monitoring.
      def received(peer, update)
        @lock.synchronize do
          next unless up?(peer)
          keep(peer, update)
          send_all(route_monitoring(peer, update).encode) if pre?
        end
      end

      # A change to what Table#import holds (Table#on_import): the
      # post-policy view of rib_peer's session, if it is up. A route that
      # `invalid: reject` keeps out of the decision is out of this view
      # too, and counted for stat 0 (section 4.8, "rejected by inbound
      # policy"). Only a change is sent, so a revalidation that moves no
      # route sends nothing. Runs holding the table's lock; nothing here
      # calls the table.
      def imported(prefix, rib_peer, path_id, route)
        rejected = route && rejected?(route)
        @lock.synchronize do
          peer = @peers[rib_peer.address.to_s]
          next unless peer
          key = [prefix, path_id]
          if rejected && !peer.rejected.key?(key)
            peer.rejected[key] = true
            peer.rejected_count += 1
          end
          peer.rejected.delete(key) unless rejected
          now = route && !rejected ? post_entry(route) : nil
          was = peer.post[key]
          next if same?(now, was)
          if now
            peer.post[key] = now
            send_all(route_monitoring(peer, post_update(*now), true).encode)
          else
            peer.post.delete(key)
            send_all(route_monitoring(peer, post_withdrawal(prefix, path_id), true).encode)
          end
        end
      end

      # A change of the table's best route (Table#on_change): one Route
      # Monitoring on the Loc-RIB peer, the new best as decided, or a
      # withdrawal when the prefix has none. Each change is sent as it
      # happens, with no state compression (question 2). Runs holding the
      # table's lock; nothing here calls the table.
      def loc_rib_changed(change)
        entry = change.new && post_entry(change.new)
        @lock.synchronize do
          seconds, usec = timestamp
          if entry
            @loc[change.prefix] = [entry, seconds, usec]
            send_all(loc_monitoring(loc_update(entry), seconds, usec).encode)
          elsif @loc.delete(change.prefix)
            send_all(loc_monitoring(post_withdrawal(change.prefix, nil), seconds, usec).encode)
          end
        end
      end

      private

      def up?(peer) ; @peers[peer.address].equal?(peer) ; end

      # RFC 6811 section 3 puts the state in route policy: an Invalid
      # route under `invalid: reject`, as Decision#ineligible_reason reads it.
      def rejected?(route)
        v = @speaker.rib.validator
        !v.nil? && v.invalid == 'reject' && v.state(route) == :invalid
      end

      # [prefix, path_id, attributes, next hop] of an imported route: its
      # attributes without the MP ones, whose NLRI is the whole UPDATE's.
      def post_entry(route)
        attrs = route.path_attribute.attributes.reject { |a| a.is_a?(BGP::Mp_reach) || a.is_a?(BGP::Mp_unreach) }
        [route.prefix, route.path_id, BGP::Path_attribute.new(*attrs), route.ipv4? ? nil : route.next_hop]
      end

      # Two post-policy entries alike, attributes compared by their octets.
      def same?(a, b)
        return a.equal?(b) if a.nil? || b.nil?
        a.values_at(0, 1, 3) == b.values_at(0, 1, 3) && a[2].encode(true) == b[2].encode(true)
      end

      # A Loc-RIB entry as an UPDATE: one best route to a prefix, so no
      # path ID; IPv6 with its next hop, or :: when it has none of its
      # own, as a route bgp4rd originates has its router ID.
      def loc_update(entry)
        prefix, _, attrs, next_hop = entry
        return post_update(prefix, nil, attrs, nil) unless prefix.include?(':')
        attrs = BGP::Path_attribute.new(*attrs.attributes.reject { |a| a.is_a?(BGP::Next_hop) })
        post_update(prefix, nil, attrs, next_hop.to_s.include?(':') ? next_hop : '::')
      end

      def nlri_of(prefix, path_id) ; path_id ? { :path_id => path_id, :nlri => prefix } : prefix ; end

      # One post-policy route as an UPDATE of its own: IPv4 in the NLRI
      # field, IPv6 in an MP_REACH_NLRI with its next hop.
      def post_update(prefix, path_id, attrs, next_hop)
        return BGP::Update.new(attrs, BGP::Nlri.new(nlri_of(prefix, path_id))) unless prefix.include?(':')
        reach = BGP::Mp_reach.new(:afi => 2, :safi => 1, :nexthop => [next_hop], :nlris => [nlri_of(prefix, path_id)])
        BGP::Update.new(BGP::Path_attribute.new(*attrs.attributes, reach))
      end

      def post_withdrawal(prefix, path_id)
        return BGP::Update.new(BGP::Withdrawn.new(nlri_of(prefix, path_id))) unless prefix.include?(':')
        BGP::Update.new(BGP::Path_attribute.new(BGP::Mp_unreach.new(:afi => 2, :safi => 1, :nlris => [nlri_of(prefix, path_id)])))
      end

      # Section 4.2: V for an IPv6 peer, A when the session's AS_PATH is
      # two octets wide, L clear: pre-policy.
      def flags_for(address, info)
        f = IPAddr.new(address).ipv6? ? BGP::Bmp::FLAG_V : 0
        f |= BGP::Bmp::FLAG_A if info && !info.as4byte?
        f
      end

      def timestamp
        t = @clock.call
        [t.to_i, t.usec]
      end

      # The peer's header, stamped now; with L set for the post-policy
      # view (section 5).
      def stamped(peer, post = false)
        h = BGP::Bmp::Per_peer.new(peer.header)
        h.seconds, h.microseconds = timestamp
        h.flags |= BGP::Bmp::FLAG_L if post
        h
      end

      # Under @lock. RFC 7606's treat-as-withdraw withdraws an UPDATE's
      # routes, and is counted for stats 11 and 12.
      def keep(peer, update)
        taw = update.path_attribute&.action == :treat_as_withdraw
        BGP::Bmp::Routes.withdrawn(update).each { |afi, safi, n| peer.routes.delete(BGP::Bmp::Routes.key(afi, safi, n)) }
        announced = BGP::Bmp::Routes.announced(update)
        if taw
          peer.treat_as_withdraw_updates += 1
          peer.treat_as_withdraw_prefixes += announced.size
          announced.each { |afi, safi, n| peer.routes.delete(BGP::Bmp::Routes.key(afi, safi, n)) }
          return
        end
        attrs = BGP::Bmp::Routes.attributes(update)
        reach = BGP::Bmp::Routes.mp(update, BGP::Mp_reach)
        mp = reach && reach.to_hash[:mp_reach].reject { |k, _| k == :nlris }
        announced.each do |afi, safi, n|
          peer.routes[BGP::Bmp::Routes.key(afi, safi, n)] = [afi, safi, n, attrs, ([afi, safi] == [1, 1] && !reach ? nil : mp)]
        end
      end

      def route_monitoring(peer, update, post = false)
        BGP::Bmp::Route_monitoring.new(stamped(peer, post), update, peer.session_info)
      end

      # RFC 9069 section 5.1: type 3, a zero distinguisher and address
      # for the global instance, our AS and router ID, F clear since
      # nothing is filtered (section 4.2), and the time given.
      def loc_header(seconds, usec)
        rib = @speaker.rib
        BGP::Bmp::Per_peer.new('0.0.0.0', rib.local_as.to_i, rib.router_id.to_s, BGP::Bmp::LOC_RIB, 0, '0' * 16,
                               seconds, usec)
      end

      # Section 5.2: the fabricated OPEN, sent and received the same: the
      # 4-octet AS capability and one Multiprotocol for each family.
      def loc_open
        as = @speaker.rib.local_as.to_i
        caps = [BGP::OPT_PARM::CAP::As4.new(as)] + LOC_RIB_FAMILIES.collect { |afi, safi| BGP::OPT_PARM::CAP::Mbgp.new(afi, safi) }
        BGP::Open.new(4, as > 65_535 ? AS_TRANS : as, 0, @speaker.rib.router_id.to_s, *caps)
      end

      def loc_info ; @loc_info ||= BGP::Neighbor::Capabilities.new(loc_open, loc_open) ; end

      def loc_monitoring(update, seconds, usec)
        BGP::Bmp::Route_monitoring.new(loc_header(seconds, usec), update, loc_info)
      end

      # Section 5.2: zero local address and ports, the OPEN twice, and the
      # table's name.
      def loc_rib_up
        BGP::Bmp::Peer_up.new(loc_header(*timestamp), '0.0.0.0', 0, 0, loc_open, loc_open,
                              { :type => TABLE_NAME, :string => GLOBAL })
      end

      def loc_rib_down
        BGP::Bmp::Peer_down.new(loc_header(*timestamp), LOC_RIB_DOWN, [{ :type => TABLE_NAME, :string => GLOBAL }])
      end

      # Under @lock: the Loc-RIB peer's Peer Up, each best route stamped
      # with its install time, and an End-of-RIB for each family.
      def loc_dump
        [loc_rib_up.encode] +
          @loc.values.collect { |entry, seconds, usec| loc_monitoring(loc_update(entry), seconds, usec).encode } +
          LOC_RIB_FAMILIES.collect { |afi, safi| loc_monitoring(EndOfRib.marker(afi, safi), *timestamp).encode }
      end

      def peer_up_message(peer)
        BGP::Bmp::Peer_up.new(stamped(peer), peer.local_address, peer.local_port, peer.remote_port,
                              peer.session_info.speaker, peer.session_info.peer)
      end

      # Section 3.3: an End-of-RIB for each family, after the peer's
      # routes; with L set for the post-policy view.
      def eor(peer, post = false)
        EndOfRib.families(peer.session_info).collect do |afi, safi|
          route_monitoring(peer, EndOfRib.marker(afi, safi), post).encode
        end
      end

      # The End-of-RIBs of each view monitored.
      def eors(peer) ; (pre? ? eor(peer) : []) + (post? ? eor(peer, true) : []) ; end

      # Each view monitored, one Route Monitoring for each route, each
      # view followed by its End-of-RIBs: the Adj-RIB-In as received,
      # then the post-policy view.
      def dump(peer)
        pre = pre? ? peer.routes.values.collect { |afi, safi, n, attrs, mp|
          route_monitoring(peer, BGP::Bmp::Routes.update(afi, safi, n, attrs, mp)).encode
        } + eor(peer) : []
        post = post? ? peer.post.values.collect { |e| route_monitoring(peer, post_update(*e), true).encode } + eor(peer, true) : []
        pre + post
      end

      # Section 4.9: 1 with the NOTIFICATION bgp4rd sent, 3 with the one
      # it received, 2 with the FSM event when it ended the session
      # without one, 4 when the connection went without one.
      def down_reason(peer)
        if peer.notification
          return [peer.notification_sent ? LOCAL_NOTIFICATION : REMOTE_NOTIFICATION, peer.notification]
        end
        case peer.neighbor.down_cause
        when :tcp then [REMOTE_NO_NOTIFICATION, nil]
        when :hold_time then [LOCAL_NO_NOTIFICATION, HOLD_TIMER_EXPIRES]
        else [LOCAL_NO_NOTIFICATION, MANUAL_STOP]
        end
      end

      def initiation
        BGP::Bmp::Initiation.new({ :type => 1, :string => @sys_descr }, { :type => 2, :string => @sys_name })
      end

      def termination
        BGP::Bmp::Termination.new({ :type => 1, :code => ADMINISTRATIVELY_CLOSED })
      end

      ### The stations

      def live ; @stations.select { |s| s.queue } ; end

      # Under @lock: octets to every station up.
      def send_all(octets) ; live.each { |s| s.queue << octets } ; end

      # A station's life: dial, run the session, wait, and again.
      def dial(station)
        failures = 0
        loop do
          begin
            sock = TCPSocket.new(station.address, station.port)
            failures = 0
            run(station, sock)
          rescue IOError, SystemCallError, SocketError => e
            @lock.synchronize do
              station.last_error = e.message
            end
            log(:warn, "bgp4r: bmp: #{station.name}: #{e.message}")
          end
          failures += 1
          @sleep.call(station.backoff(failures))
        end
      end

      # One session with a station: the Initiation and each peer's dump
      # first, queued under the lock so nothing a peer sends meanwhile is
      # lost or put before them.
      def run(station, sock)
        queue = Queue.new
        @lock.synchronize do
          station.socket = sock
          station.state = 'up'
          station.sessions += 1
          station.connected_at = @clock.call
          station.last_error = nil
          queue << initiation.encode
          loc_dump.each { |o| queue << o } if loc?
          @peers.each_value do |p|
            queue << peer_up_message(p).encode
            dump(p).each { |o| queue << o }
          end
          station.queue = queue
        end
        publish('station_up', "station #{station.name} up", :station => station.name)
        reader = Thread.new { drain(sock, queue) }
        write(station, sock, queue)
      ensure
        close_station(station, @stopping ? 'bgp4rd stopped' : 'the session ended')
      end

      # What the station sends is read and dropped; its end ends the
      # session, and the writer with it.
      def drain(sock, queue)
        loop { sock.readpartial(4096) }
      rescue EOFError, IOError, SystemCallError
        queue << :close
      end

      def write(station, sock, queue)
        loop do
          o = queue.pop
          return if o == :close
          sock.write(o)
          @lock.synchronize { station.sent += 1 }
        end
      rescue IOError, SystemCallError
        # The session is over; run closes it.
      end

      def close_station(station, why)
        was = nil
        @lock.synchronize do
          was = station.queue
          station.queue = nil
          station.state = 'connecting'
          s = station.socket
          s.close if s && !s.closed?
        end
        publish('station_down', "station #{station.name} down: #{why}", :station => station.name) if was
      end

      # Section 4.8: the routes kept for each peer (7), the UPDATEs and
      # prefixes treated as withdraw (11, 12), and with post_policy the
      # prefixes policy rejected (0); with loc_rib, the Loc-RIB peer's.
      def stats_loop
        loop do
          sleep @stats_interval
          send_stats
        end
      end

      def send_stats
        @lock.synchronize do
          @peers.each_value do |p|
            stats = [[7, p.routes.size], [11, p.treat_as_withdraw_updates], [12, p.treat_as_withdraw_prefixes]]
            stats.unshift([0, p.rejected_count]) if post?
            send_all(BGP::Bmp::Stats_report.new(stamped(p), *stats).encode)
          end
          send_all(loc_stats.encode) if loc?
        end
      end

      # RFC 9069 section 5.6: the routes in the Loc-RIB (8), and in each
      # family (10).
      def loc_stats
        per = LOC_RIB_FAMILIES.collect do |afi, safi|
          { :type => 10, :afi => afi, :safi => safi, :value => @loc.keys.count { |prefix| prefix.include?(':') == (afi == 2) } }
        end
        BGP::Bmp::Stats_report.new(loc_header(*timestamp), [8, @loc.size], *per)
      end

      def publish(what, message, data)
        @speaker.events.publish(:kind => KIND, :message => "BMP #{message}", :data => { :event => what }.merge(data))
      end

      def log(level, message) ; @logger&.call(level, message) ; end
    end
  end
end
