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
    #
    # **EVPN over SRv6** (docs/design/evpn-srv6.md, decisions 2 and 4): two
    # SIDs per MAC-VRF of `encapsulation: srv6`, End.DT2U for unicast and
    # End.DT2M for BUM (RFC 8986 sections 4.11 and 4.12), after the VRFs'
    # and the global table's, so the SIDs a PE gives out today do not
    # move when a MAC-VRF is added. The kernel has neither behaviour
    # (measured, Linux 7.0), so each goes in the local table, `ip -6 route
    # replace local SID dev lo proto bgp`, and vtep4rd's raw socket of
    # Next Header 143 reads what the kernel hands up. A local route needs
    # no VRF, so net.vrf.strict_mode does not hold it back.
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
      # vni and kind are a MAC-VRF's, kind :unicast or :bum; vrf and table
      # are then nil.
      Sid = Struct.new(:vrf, :table, :afi, :function, :behavior, :sid, :global, :vni, :kind) do
        def local? ; !vni.nil? ; end
      end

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

      # The same for an EVPN route (RFC 9252 section 6): an SRv6 L2 Service
      # TLV, and the 24-bit value of Label1 or the PMSI label. Transposed,
      # the function goes at the top of the 24 bits, as prefix_sid puts it
      # at the top of 20 (docs/design/evpn-srv6.md, decision 5: function
      # 0xe001 gives 0xe00100); otherwise the field is Implicit NULL in
      # the high 20 bits, 0x000030 (section 6.2).
      IMPLICIT_NULL_24 = 0x000030

      def self.l2_prefix_sid(s, transposed)
        block, node, function, argument = s['structure']
        if transposed
          sid, field = BGP::Srv6.transpose(s['sid'], block + node, function, width: 24)
          tl, to = function, block + node
        else
          sid, field, tl, to = s['sid'], IMPLICIT_NULL_24, 0, 0
        end
        info = BGP::Prefix_sid::Srv6_sid_information.new(sid, s['behavior'],
          BGP::Prefix_sid::Srv6_sid_structure.new(block, node, function, argument, tl, to))
        [BGP::Prefix_sid.new(BGP::Prefix_sid::Srv6_l2_service.new(info)), field]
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

      # The MAC-VRFs of `encapsulation: srv6`: two SIDs each, after every
      # SID already planned. Called once, before start, when the MAC-VRFs
      # are built after the VRFs. With the locator known already, a static
      # one, the functions are given out again, in the same order, so the
      # VRFs' do not move.
      def add_macvrfs(macvrfs)
        @lock.synchronize do
          macvrfs.select(&:srv6?).each do |m|
            @wanted << Sid.new(nil, nil, nil, nil, 'End.DT2U', nil, false, m.vni, :unicast)
            @wanted << Sid.new(nil, nil, nil, nil, 'End.DT2M', nil, false, m.vni, :bum)
          end
          set_locator(@locator, @source) if @locator
        end
        self
      end

      # A MAC-VRF's two SIDs as sid_for answers each, { 'unicast' =>,
      # 'bum' => }, or nil until both are installed.
      def macvrf_sids(vni)
        @lock.synchronize do
          u, b = %i[unicast bum].collect { |k| answer(@sids.find { |x| x.vni == vni && x.kind == k }) }
          u && b ? { 'unicast' => u, 'bum' => b } : nil
        end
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
          @sids.each { |s| remove(s) if @state[s.sid] == 'installed' }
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
            row = { 'sid' => s.sid, 'function' => s.function, 'behavior' => s.behavior, 'vrf' => s.global ? 'global' : s.vrf,
                    'table' => s.table, 'family' => { 1 => 'ipv4', 2 => 'ipv6' }[s.afi],
                    'state' => s.sid ? (@state[s.sid] || 'missing') : 'none', 'error' => s.sid ? nil : @error }
            s.local? ? row.merge('macvrf' => s.vni) : row
          end
        end
      end

      # show.vrfs's srv6 for one VRF (docs/design/srv6-services.md, "The
      # API and CLI"): { sid, behavior, state } for End.DT46, a list of
      # { sid, behavior, family, state } with `srv6: per_af`, or nil for
      # a VRF that gives out no SID. state is show.srv6_sids's: installed,
      # or why not, and sid is nil before the locator is known.
      def vrf_srv6(vrf)
        mine = rows.select { |r| r['vrf'] == vrf.to_s }
        return nil if mine.empty?
        list = mine.collect { |r| r.slice('sid', 'behavior', 'family', 'state') }
        list.size == 1 && list.first['family'].nil? ? list.first.except('family') : list
      end

      # The SID a VRF's route of afi is sent with, as the exporter wants
      # it: { 'sid', 'behavior', 'structure' => [block, node, function,
      # argument] }, or nil when there is none installed.
      def sid_for(vrf, afi)
        @lock.synchronize do
          s = @sids.find { |x| !x.global && !x.local? && x.vrf == vrf && (x.afi.nil? || x.afi == afi) }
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
      # A MAC-VRF's SID is a local route and needs no VRF, so strict mode
      # holds back only the vrftable SIDs.
      def sync_unlocked
        return false if @sids.empty?
        before = @state.dup
        was = @error
        vrf_sids = @sids.reject(&:local?)
        strict = vrf_sids.empty? ? nil : run(['sysctl', '-n', 'net.vrf.strict_mode'])
        blocked = strict && strict.ok? && strict.output.strip != '1'
        if blocked
          why = 'net.vrf.strict_mode is 0: vrftable needs it 1 (the lab sets it)'
          vrf_sids.each { |s| @state[s.sid] = why }
          note(:warn, why) unless @error == why
          @error = why
        else
          @error = nil
        end
        have = kernel_sids
        (blocked ? @sids.select(&:local?) : @sids).each do |s|
          if have[s.sid] == expected(s)
            @state[s.sid] = 'installed'
            next
          end
          r = run(install_argv(s))
          @state[s.sid] = r.ok? ? 'installed' : "the kernel refused it: #{r.output.strip}"
          note(r.ok? ? :info : :warn, "SID #{s.sid} #{s.behavior} for #{owner(s)}: #{@state[s.sid]}")
        end
        before != @state || was != @error
      end

      # What kernel_sids answers for s when the kernel holds it.
      def expected(s)
        s.local? ? ['local', nil, 'lo'] : [s.behavior, s.table.to_s, s.vrf]
      end

      def install_argv(s)
        return ['ip', '-6', 'route', 'replace', 'local', s.sid, 'dev', 'lo', 'proto', PROTO] if s.local?
        ['ip', '-6', 'route', 'replace', s.sid, 'encap', 'seg6local', 'action', s.behavior,
         'vrftable', s.table.to_s, 'dev', s.vrf, 'proto', PROTO]
      end

      def remove(s)
        return run(['ip', '-6', 'route', 'del', 'local', s.sid, 'dev', 'lo', 'proto', PROTO]) if s.local?
        run(['ip', '-6', 'route', 'del', s.sid, 'proto', PROTO])
      end

      def owner(s)
        s.local? ? "MAC-VRF #{s.vni}" : "VRF #{s.vrf}"
      end

      # bgp4rd's seg6local routes: sid => [action, vrftable, dev], from
      # `ip -j -6 route show proto bgp` (iproute2 6.19, measured):
      # {"dst":"fc00::e000","encap":{"encap_type":"seg6local",
      # "action":"End.DT46","vrftable":"100"},"dev":"A",...}. And its
      # local routes, the MAC-VRFs' SIDs: sid => ['local', nil, dev], from
      # `ip -j -6 route show table local proto bgp`, which answers
      # {"type":"local","dst":"fc00:0:1:e002::","dev":"lo",...} (measured,
      # iproute2 6.19, kernel 7.0).
      # The names `ip` gives the reserved tables, as rt_tables has them:
      # vrftable 254 reads back as "main" (measured, iproute2 6.19).
      TABLE_NAMES = { 'main' => '254', 'local' => '255', 'default' => '253' }.freeze

      def kernel_sids
        require 'json'
        h = {}
        unless @sids.all?(&:local?)
          r = run(['ip', '-j', '-6', 'route', 'show', 'proto', PROTO])
          routes(r).each do |route|
            e = route['encap'] || {}
            next unless e['encap_type'] == 'seg6local'
            table = TABLE_NAMES.fetch(e['vrftable'].to_s, e['vrftable'].to_s)
            h[address(route)] = [e['action'], table, route['dev']]
          end
        end
        if @sids.any?(&:local?)
          r = run(['ip', '-j', '-6', 'route', 'show', 'table', 'local', 'proto', PROTO])
          routes(r).each { |route| h[address(route)] = ['local', nil, route['dev']] if route['type'] == 'local' }
        end
        h
      rescue JSON::ParserError, IPAddr::Error
        {}
      end

      def routes(r)
        r.ok? ? Array(JSON.parse(r.output)) : []
      end

      def address(route)
        IPAddr.new(route['dst'].to_s.split('/').first).to_s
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
          was = old.find { |x| x.sid == gone }
          remove(was) if @state.delete(gone) == 'installed'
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
