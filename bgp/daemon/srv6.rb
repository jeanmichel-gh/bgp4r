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
require 'socket'
require 'bgp4r'
require 'bgp/srv6'
require 'bgp/events'
require 'bgp/rib/ip_route'
require 'bgp/daemon/link_state_sources'

module BGP
  module Daemon

    # A PE's SRv6 service SIDs: docs/design/srv6-services.md, pull request
    # 4, "Who owns the locator" and "Exporting".
    #
    #   srv6:
    #     locator: main                    # a locator isisd advertises, by name
    #     isisd: /run/isis4r/isisd.sock    # where to read show.srv6
    #     functions: { start: 0xe000, size: 4096 }
    #     encap: encap                     # encap (H.Encaps) or encap.red
    #     transposition: true              # RFC 9252 section 4's RECOMMENDED form
    #     next_hop: fc00:0:1::1            # the IPv6 next hop SRv6 routes carry
    #     global: { ipv4: true, ipv6: true }   # pull request 5: the global table
    #     main_vrf: gmain                  # the VRF device on table 254
    #
    # **The locator is isisd's** (question 1): bgp4rd reads it by name from
    # isisd's `show.srv6`, at start and on each `srv6` event, and gives
    # out functions from a range of its own. isisd advertises the locator
    # in TLV 27 and 236, so a SID inside it is routable with nothing else
    # configured, which is what RFC 9252 section 5 asks of it. A node with
    # no isisd names the prefix and structure itself, `locator: { prefix:,
    # structure: { block:, node:, function:, argument: } }`, and the lab
    # routes it.
    #
    # **One function per exporting VRF**, two with `srv6: per_af` (End.DT4
    # and End.DT6) and one with the default End.DT46, in configuration
    # order, from `functions`. A function isisd holds is skipped and the
    # log names both. They are kept while the VRF is configured.
    #
    # **The SIDs go on the VRF device**, `ip -6 route replace SID encap
    # seg6local action End.DT46 vrftable T dev V proto bgp`: measured on
    # ospflab, a SID on `lo` is taken and gets no packet, and `vrftable`
    # needs `net.vrf.strict_mode` 1 in the namespace, which the lab sets.
    # With it 0 no SID is installed, and the log and show.srv6_sids say
    # why. Each sync reads the SIDs back, `ip -j -6 route show proto bgp`,
    # so one removed by hand is put back.
    #
    # Only an installed SID is sent: the exporter asks `sid_for`, which is
    # nil for a SID the kernel does not hold.
    #
    # **The global table, pull request 5** (RFC 9252 sections 5.3 and
    # 5.4). `global` gives one SID per family, End.DT4 and End.DT6, both
    # `vrftable 254` on `main_vrf`, a VRF device the lab binds to the main
    # table. Measured on ospflab, kernel 7.0: End.DT4 needs that device,
    # and End.DT6 with the legacy `table 254`, which the spec named, is
    # taken and decapsulates but the reply is lost, where `vrftable 254`
    # pings both ways. The kernel reads table 254 back as "main".
    class Srv6

      KIND = BGP::Events.register_kind(:srv6)

      KEYS = %w[locator isisd functions encap transposition next_hop global main_vrf].freeze
      GLOBAL_KEYS = %w[ipv4 ipv6].freeze
      MAIN_TABLE = 254
      LOCATOR_KEYS = %w[prefix structure].freeze
      STRUCTURE_KEYS = %w[block node function argument].freeze
      ENCAPS = %w[encap encap.red].freeze
      FUNCTIONS = { 'start' => 0xe000, 'size' => 4096 }.freeze
      BEHAVIORS = %w[dt46 per_af].freeze
      PROTO = 'bgp'

      # One SID bgp4rd gives out: its VRF (and table and device), the
      # family it serves (nil for both), its function and behaviour name,
      # and the address once the locator is known.
      # global is true for a global table SID, whose vrf is main_vrf.
      Sid = Struct.new(:vrf, :table, :afi, :function, :behavior, :sid, :global)

      attr_reader :encap, :transposition, :next_hop, :functions, :locator

      # The Prefix-SID and the label value for one SID, as sid_for gives
      # it: { 'sid', 'behavior', 'structure' => [block, node, function,
      # argument] }. Transposed, the function is taken out of the SID and
      # carried at the top of the label (RFC 9252 section 4;
      # BGP::Srv6.transpose, FRR 10.7.1's placement); otherwise the label
      # is 3 and the SID whole, Offset and Length 0 (sections 5.1 to 5.4).
      def self.prefix_sid(s, transposed)
        block, node, function, argument = s['structure']
        if transposed
          sid, label = BGP::Srv6.transpose(s['sid'], block + node, function)
          tl, to = function, block + node
        else
          sid, label, tl, to = s['sid'], 3, 0, 0
        end
        info = BGP::Prefix_sid::Srv6_sid_information.new(sid, s['behavior'],
          BGP::Prefix_sid::Srv6_sid_structure.new(block, node, function, argument, tl, to))
        [BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l3_service.new(info)), label]
      end

      # A SID as sid_for gives it, as a show.vpn row's `srv6` reads, the
      # shape Rib::Srv6Service#to_h gives a received route: the whole
      # SID, the behaviour's name, the six lengths of the SID Structure
      # as sent, and whether the function travels in the label field.
      # What prefix_sid builds, as data, so the row and the wire agree.
      def self.service_row(s, transposed)
        block, node, function, argument = s['structure']
        tl, to = transposed ? [function, block + node] : [0, 0]
        { 'sid' => s['sid'], 'behavior' => s['behavior'],
          'structure' => { 'block' => block, 'node' => node, 'function' => function, 'argument' => argument,
                           'transposition_length' => tl, 'transposition_offset' => to },
          'transposed' => transposed }
      end

      # The IPv6 next hop of an SRv6 route (RFC 9252 section 5), of these
      # candidates in order, or nil.
      def self.ipv6_of(*candidates)
        candidates.compact.collect(&:to_s).find { |a| IPAddr.new(a).ipv6? rescue false }
      end

      # Checks the srv6: block, raising ArgumentError naming what is wrong.
      def self.check(c)
        raise ArgumentError, 'srv6: is a mapping' unless c.is_a?(Hash)
        unknown = c.keys - KEYS
        raise ArgumentError, "srv6: unknown key(s) #{unknown.join(', ')}: use one of #{KEYS.join(', ')}" unless unknown.empty?
        loc = c['locator']
        if loc.is_a?(Hash)
          raise ArgumentError, 'srv6: isisd names where a locator is read; a locator with a prefix is not read' if c['isisd']
          static_locator(loc)
        elsif loc.to_s.empty?
          raise ArgumentError, 'srv6: locator is required: a name isisd advertises, or { prefix:, structure: }'
        end
        e = c.fetch('encap', 'encap').to_s
        raise ArgumentError, "srv6: encap is #{ENCAPS.join(' or ')}, not #{e}" unless ENCAPS.include?(e)
        t = c.fetch('transposition', true)
        raise ArgumentError, "srv6: transposition is true or false, not #{t.inspect}" unless [true, false].include?(t)
        nh = c['next_hop']
        if nh && !(IPAddr.new(nh.to_s).ipv6? rescue false)
          raise ArgumentError, "srv6: next_hop #{nh} is not an IPv6 address (RFC 9252 section 5)"
        end
        functions(c['functions'])
        g = c.fetch('global', {})
        raise ArgumentError, 'srv6: global is a mapping, { ipv4:, ipv6: }' unless g.is_a?(Hash)
        unknown = g.keys - GLOBAL_KEYS
        raise ArgumentError, "srv6: global: unknown key(s) #{unknown.join(', ')}: use ipv4 and ipv6" unless unknown.empty?
        g.each do |k, v|
          raise ArgumentError, "srv6: global: #{k} is true or false, not #{v.inspect}" unless [true, false].include?(v)
        end
        if g.values.any? && c['main_vrf'].to_s.empty?
          raise ArgumentError, 'srv6: global needs main_vrf, the VRF device on table 254 (End.DT4 and End.DT6 vrftable 254)'
        end
        c
      end

      def self.functions(f)
        f = FUNCTIONS.merge(f || {})
        unknown = f.keys - FUNCTIONS.keys
        raise ArgumentError, "srv6: functions: unknown key(s) #{unknown.join(', ')}: use start and size" unless unknown.empty?
        start, size = Integer(f['start'], exception: false), Integer(f['size'], exception: false)
        unless start && size && start >= 0 && size.positive?
          raise ArgumentError, "srv6: functions: start and size are numbers, size positive"
        end
        [start, size]
      end

      # { prefix:, structure: {...} } as [IPAddr, {block, node, function, argument}].
      def self.static_locator(loc)
        unknown = loc.keys - LOCATOR_KEYS
        raise ArgumentError, "srv6: locator: unknown key(s) #{unknown.join(', ')}" unless unknown.empty?
        ip = IPAddr.new(loc['prefix'].to_s) rescue nil
        raise ArgumentError, "srv6: locator: prefix #{loc['prefix'].inspect} is not an IPv6 prefix" unless ip && ip.ipv6?
        st = loc['structure']
        raise ArgumentError, 'srv6: locator: structure: { block:, node:, function:, argument: } is required' unless st.is_a?(Hash)
        { 'prefix' => "#{ip}/#{ip.prefix}", 'structure' => structure(st) }
      end

      def self.structure(st)
        STRUCTURE_KEYS.to_h do |k|
          v = Integer(st[k] || st[k.to_sym] || 0, exception: false)
          raise ArgumentError, "srv6: locator structure: #{k} is a number of bits" unless v && v >= 0
          [k, v]
        end
      end

      # vrfs: the Rib::Vrf list; only an exporting VRF gets a SID.
      # runner: ->(argv) a Fib::IpRoute::Result, for the kernel; connect:
      # ->() an IO to isisd, for a test. speaker: what publishes events.
      def initialize(config, vrfs, events: nil, logger: nil, runner: nil, connect: nil, retry_after: 2)
        Srv6.check(config)
        @config = config
        @encap = config.fetch('encap', 'encap').to_s
        @transposition = config.fetch('transposition', true)
        @next_hop = config['next_hop']&.to_s
        @functions = Srv6.functions(config['functions'])
        @isisd = config['locator'].is_a?(Hash) ? nil : (config['isisd'] || LinkStateProducer::IsisSource::SOCKET).to_s
        @locator_name = @isisd && config['locator'].to_s
        @events, @logger, @runner = events, logger, runner
        @connect = connect || -> { UNIXSocket.new(@isisd) }
        @retry_after = retry_after
        @lock = Mutex.new
        @global = config.fetch('global', {})
        @main_vrf = config['main_vrf']&.to_s
        @wanted = plan(vrfs)                  # [Sid] with no address yet
        @sids = []                            # [Sid] with their addresses
        @held = []                            # functions isisd holds
        @state = {}                           # sid => 'installed', 'missing', or why not
        @error = nil                          # why no SID is given out at all
        @listeners = []
        set_locator(Srv6.static_locator(config['locator']), 'static') if config['locator'].is_a?(Hash)
      end

      # The SIDs this would give out, before a locator: one per exporting
      # VRF, two with per_af, in configuration order.
      def plan(vrfs)
        list = vrfs.select(&:exports?).flat_map do |v|
          if v.srv6 == 'per_af'
            [Sid.new(v.name, v.table, 1, nil, 'End.DT4'), Sid.new(v.name, v.table, 2, nil, 'End.DT6')]
          else
            [Sid.new(v.name, v.table, nil, nil, 'End.DT46')]
          end
        end
        list << Sid.new(@main_vrf, MAIN_TABLE, 1, nil, 'End.DT4', nil, true) if @global['ipv4']
        list << Sid.new(@main_vrf, MAIN_TABLE, 2, nil, 'End.DT6', nil, true) if @global['ipv6']
        list
      end

      # True when the global table of afi has a SID configured.
      def global?(afi) ; !!@global[afi == 1 ? 'ipv4' : 'ipv6'] ; end

      # Calls block after the SIDs change: a locator read, a SID installed
      # or lost. VrfSync is poked, so the exporter sends the change.
      def on_change(&block)
        @lock.synchronize { @listeners << block }
        self
      end

      # Reads isisd's locator on a thread of its own, when it is isisd's.
      def start
        sync!
        return self unless @isisd
        @stopping = false
        @thread = Thread.new { follow_isisd }
        @thread.name = 'srv6 isisd' if @thread.respond_to?(:name=)
        self
      end

      # Removes every SID this installed.
      def stop
        @stopping = true
        c, @conn = @conn, nil
        c&.close
        @thread&.join(2)
        @thread&.kill
        @lock.synchronize do
          @sids.each { |s| run(['ip', '-6', 'route', 'del', s.sid, 'proto', PROTO]) if @state[s.sid] == 'installed' }
          @state.clear
        end
        self
      end

      # The locator as known: { name, prefix, structure, source }, or nil.
      def status
        @lock.synchronize do
          next nil unless @locator
          { 'locator' => @locator_name || @locator['prefix'], 'prefix' => @locator['prefix'],
            'structure' => @locator['structure'], 'source' => @source, 'error' => @error }
        end
      end

      # show.srv6_sids: one row per SID bgp4rd gives out, or would.
      def rows
        @lock.synchronize do
          list = @sids.empty? ? @wanted : @sids
          list.collect do |s|
            { 'sid' => s.sid, 'function' => s.function, 'behavior' => s.behavior, 'vrf' => s.global ? 'global' : s.vrf,
              'table' => s.table, 'family' => { 1 => 'ipv4', 2 => 'ipv6' }[s.afi],
              'state' => s.sid ? (@state[s.sid] || 'missing') : 'none', 'error' => s.sid ? nil : @error }
          end
        end
      end

      # show.vrfs's `srv6` for one VRF: { sid, behavior, state } for its
      # End.DT46 SID, a list of them with `family` for `srv6: per_af`, or
      # nil when the VRF gives out none (it exports nothing). sid is nil
      # and state `none` before the locator is known, as in show.srv6_sids.
      def vrf_row(vrf)
        @lock.synchronize do
          list = (@sids.empty? ? @wanted : @sids).select { |x| !x.global && x.vrf == vrf }
          rows = list.collect do |x|
            h = { 'sid' => x.sid, 'behavior' => x.behavior, 'state' => x.sid ? (@state[x.sid] || 'missing') : 'none' }
            x.afi ? h.merge('family' => { 1 => 'ipv4', 2 => 'ipv6' }[x.afi]) : h
          end
          next nil if rows.empty?
          list.first.afi ? rows : rows.first
        end
      end

      # The SID a VRF's route of afi is sent with, as the exporter wants
      # it: { 'sid', 'behavior', 'structure' => [block, node, function,
      # argument] }, or nil when there is none installed.
      def sid_for(vrf, afi)
        @lock.synchronize do
          s = @sids.find { |x| !x.global && x.vrf == vrf && (x.afi.nil? || x.afi == afi) }
          answer(s)
        end
      end

      # The global table's SID for afi, as sid_for answers, or nil.
      def global_sid(afi)
        @lock.synchronize { answer(@sids.find { |x| x.global && x.afi == afi }) }
      end

      # Installs what is missing and reads back what the kernel has.
      def sync!
        changed if @lock.synchronize { sync_unlocked }
        self
      end

      private

      # A SID as the exporters want it, or nil unless it is installed.
      # Lock held.
      def answer(s)
        return nil unless s && @state[s.sid] == 'installed'
        st = @locator['structure']
        { 'sid' => s.sid, 'behavior' => s.behavior,
          'structure' => st.values_at('block', 'node', 'function', 'argument') }
      end

      # True when a SID's state changed. Lock held; the caller tells the
      # listeners once it is released.
      def sync_unlocked
        return false if @sids.empty?
        strict = run(['sysctl', '-n', 'net.vrf.strict_mode'])
        if strict.ok? && strict.output.strip != '1'
          why = 'net.vrf.strict_mode is 0: vrftable needs it 1 (the lab sets it)'
          @sids.each { |s| @state[s.sid] = why }
          note(:warn, why) unless @error == why
          was, @error = @error, why
          return was != why
        end
        have = kernel_sids
        before = @state.dup
        @sids.each do |s|
          if have[s.sid] == [s.behavior, s.table.to_s, s.vrf]
            @state[s.sid] = 'installed'
            next
          end
          r = run(['ip', '-6', 'route', 'replace', s.sid, 'encap', 'seg6local', 'action', s.behavior,
                   'vrftable', s.table.to_s, 'dev', s.vrf, 'proto', PROTO])
          @state[s.sid] = r.ok? ? 'installed' : "the kernel refused it: #{r.output.strip}"
          note(r.ok? ? :info : :warn, "SID #{s.sid} #{s.behavior} for VRF #{s.vrf}: #{@state[s.sid]}")
        end
        @error = nil
        before != @state
      end

      # bgp4rd's seg6local routes: sid => [action, vrftable, dev], from
      # `ip -j -6 route show proto bgp` (iproute2 6.19, measured):
      # {"dst":"fc00::e000","encap":{"encap_type":"seg6local",
      # "action":"End.DT46","vrftable":"100"},"dev":"A",...}.
      # The names `ip` gives the reserved tables, as rt_tables has them:
      # vrftable 254 reads back as "main" (measured, iproute2 6.19).
      TABLE_NAMES = { 'main' => '254', 'local' => '255', 'default' => '253' }.freeze

      def kernel_sids
        require 'json'
        r = run(['ip', '-j', '-6', 'route', 'show', 'proto', PROTO])
        return {} unless r.ok?
        Array(JSON.parse(r.output)).each_with_object({}) do |route, h|
          e = route['encap'] || {}
          next unless e['encap_type'] == 'seg6local'
          table = TABLE_NAMES.fetch(e['vrftable'].to_s, e['vrftable'].to_s)
          h[IPAddr.new(route['dst'].to_s.split('/').first).to_s] = [e['action'], table, route['dev']]
        end
      rescue JSON::ParserError, IPAddr::Error
        {}
      end

      # The locator is known, or has changed: give out the functions.
      # Lock held.
      def set_locator(loc, source)
        st = loc['structure']
        start, size = @functions
        if start + size - 1 >= 2**st['function']
          @error = "srv6: functions #{start} to #{start + size - 1} do not fit a #{st['function']} bit function"
          note(:error, @error)
          return
        end
        if @transposition && st['function'] > 20
          @error = "srv6: a #{st['function']} bit function cannot be transposed into a 20 bit label " \
                   '(RFC 9252 section 5.1): set transposition: false'
          note(:error, @error)
          return
        end
        if @wanted.size > size - @held.count { |f| f >= start && f < start + size }
          @error = "srv6: functions: #{size} for #{@wanted.size} SIDs"
          note(:error, @error)
          return
        end
        old = @sids
        @locator, @source = loc, source
        free = (start...(start + size)).lazy.reject { |f| @held.include?(f) }
        skipped = (start...(start + size)).select { |f| @held.include?(f) }.first(@wanted.size)
        note(:warn, "srv6: function(s) #{skipped.join(', ')} held by isisd, skipped") unless skipped.empty?
        functions = free.first(@wanted.size)
        @sids = @wanted.zip(functions).collect do |w, f|
          w.dup.tap { |s| s.function = f ; s.sid = Srv6.sid(loc, f) }
        end
        (old.collect(&:sid) - @sids.collect(&:sid)).each do |gone|
          run(['ip', '-6', 'route', 'del', gone, 'proto', PROTO]) if @state.delete(gone) == 'installed'
        end
        @error = nil
        note(:info, "srv6: locator #{loc['prefix']} (#{source}), #{@sids.size} SID(s)")
      end

      # The address of function f in loc: the locator's block and node,
      # then the function (RFC 8986 section 3.1, LOC:FUNCT:ARG).
      def self.sid(loc, f)
        st = loc['structure']
        base = IPAddr.new(loc['prefix'].split('/').first).to_i
        shift = 128 - st['block'] - st['node'] - st['function']
        IPAddr.new(base | (f << shift), Socket::AF_INET6).to_s
      end

      # isisd's locator by name, and the functions it holds in it, from
      # its `show.srv6`; again on each `srv6` event; reconnecting when the
      # socket goes.
      def follow_isisd
        until @stopping
          begin
            @conn = LinkStateProducer::Conn.new(@connect.call, 'isisd')
            @conn.call('events.subscribe', {}) { |_| nil }
            read_isisd
            until @stopping
              msg = @conn.next_message
              read_isisd if srv6_event?(msg)
            end
          rescue IOError, SystemCallError, LinkStateProducer::Error, JSON::ParserError => e
            @lock.synchronize { @error = "isisd at #{@isisd}: #{e.message}" } unless @stopping
            sleep @retry_after unless @stopping
          ensure
            c, @conn = @conn, nil
            c&.close
          end
        end
      end

      def srv6_event?(msg)
        ev = msg['event']
        ev.is_a?(Hash) && ev['kind'].to_s == 'srv6'
      end

      # One `show.srv6`: { enabled:, locators: [{name, prefix, structure}],
      # sids: [{sid, behavior, kind, locator}] } (isis
      # lib/isis/daemon/views.rb).
      def read_isisd
        ans = @conn.call('show.srv6', {}) { |_| nil }
        @lock.synchronize do
          loc = Array(ans['locators']).find { |l| l['name'].to_s == @locator_name }
          unless loc
            @error = "isisd has no SRv6 locator named #{@locator_name}"
            note(:warn, @error)
            next
          end
          found = { 'prefix' => loc['prefix'], 'structure' => Srv6.structure(loc['structure'] || {}) }
          @held = held_functions(found, Array(ans['sids']).select { |s| s['locator'].to_s == @locator_name })
          set_locator(found, 'isisd') unless found == @locator && !clash?
          sync_unlocked
        end
        changed
      end

      def clash?
        @sids.any? { |s| @held.include?(s.function) }
      end

      # The function of each of isisd's SIDs in loc.
      def held_functions(loc, sids)
        st = loc['structure']
        shift = 128 - st['block'] - st['node'] - st['function']
        mask = (1 << st['function']) - 1
        sids.filter_map { |s| (IPAddr.new(s['sid'].to_s).to_i >> shift) & mask rescue nil }
      end

      def changed
        @lock.synchronize { @listeners.dup }.each(&:call)
      end

      def note(level, msg)
        @logger&.call(level, msg)
        @events&.publish(:kind => KIND, :level => level, :message => msg)
      rescue StandardError
        nil
      end

      def run(argv)
        return @runner.call(argv) if @runner
        output = ::IO.popen(argv, :err => [:child, :out]) { |io| io.read }
        BGP::Rib::Fib::IpRoute::Result.new(argv, $?.exitstatus, output.to_s)
      rescue SystemCallError => e
        BGP::Rib::Fib::IpRoute::Result.new(argv, -1, e.message)
      end
      # Whether a global route's SRv6 SID resolves (RFC 9252 section 5),
      # for the unicast decision's `ineligible` hook. Each SID is asked
      # once, through the FIB's `ip` (Fib::IpRoute#resolve_sid), and
      # asked again every `every` seconds while a route names it; one
      # that changes sides has its prefixes decided again
      # (Table#revalidate), so a route comes back when the core does.
      class Reach
        def initialize(ip_route, every: 2, logger: nil)
          @ip, @every, @logger = ip_route, every, logger
          @lock = Mutex.new
          @ok = {}                                # sid => true or the reason
          @prefixes = Hash.new { |h, k| h[k] = [] } # sid => prefixes that named it
        end

        # nil when sid resolves, else why not. prefix names the route.
        def why_not(sid, prefix)
          @lock.synchronize do
            @prefixes[sid] |= [prefix]
            @ok[sid] = check(sid) unless @ok.key?(sid)
            @ok[sid] == true ? nil : @ok[sid]
          end
        end

        def start(table)
          @table = table
          @thread = Thread.new do
            loop do
              sleep @every
              poll
            end
          end
          @thread.name = 'srv6 reach' if @thread.respond_to?(:name=)
          self
        end

        def stop
          @thread&.kill
          self
        end

        # One pass over the SIDs asked so far: the prefixes of each that
        # changed sides are decided again. Public for the tests.
        def poll
          moved = @lock.synchronize do
            @ok.keys.flat_map do |sid|
              now = check(sid)
              next [] if (now == true) == (@ok[sid] == true)
              @ok[sid] = now
              @logger&.call(:info, "srv6: SID #{sid} #{now == true ? 'resolves' : "does not resolve: #{now}"}")
              @prefixes[sid]
            end
          end
          @table&.revalidate(moved.uniq) unless moved.empty?
          moved
        end

        private

        def check(sid)
          r = @ip.resolve_sid(sid)
          r.is_a?(String) ? r : true
        end
      end
    end

  end
end
