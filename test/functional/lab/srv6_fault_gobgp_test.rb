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
#++

# `BGP::Fault::SRV6` against gobgpd: each case sent by bgp4r-sim through
# its `fault` action on a route of its own, and what gobgpd's RIB holds.
# The twin of srv6_fault_frr_test.rb; docs/design/srv6-services.md pull
# request 2. GoBGP decodes RFC 9252's TLVs and installs nothing, so its
# verdict is its RIB: the route, and the SID it read. Measured against
# 3.23.0 and 4.10.0 on the owner's VM on 2026-12-01, and the two
# disagree, so each has its table. No Docker.
#
#   ruby -I. test/functional/lab/srv6_fault_gobgp_test.rb
#   GOBGPD=~/gobgp/3.23.0/gobgpd GOBGP=~/gobgp/3.23.0/gobgp ruby -I. ...
#   SRV6_PROBE=1 ruby -I. test/functional/lab/srv6_fault_gobgp_test.rb   # prints
#
# Omitted when gobgpd is not installed, unless LAB_REQUIRE_GOBGP=1.
#
# BGP:: names are written out in full, see Conventions in CLAUDE.md.

require 'test/unit'
require 'stringio'
require 'bgp4r'
require 'bgp/sim'
require_relative 'lab_helper'

class LabSrv6FaultGobgpTest < Test::Unit::TestCase
  include LabHelper

  G = LabHelper::Gobgpd
  AS = 65000
  NEXT_HOP = '192.0.2.9'

  # What gobgpd did, per case and version: :absent, [:kept, sid] with
  # the first SID it read, [:kept, nil] for the route with no Prefix-SID,
  # :reset, or :crash, the daemon gone. Measured with SRV6_PROBE=1 on
  # 2026-12-01. **Neither version does section 7's treat-as-withdraw**:
  # each keeps the route, both log "Some attributes were discarded" with
  # "Prefix SID TLV malformed" (or Sub TLV, Sub Sub TLV), and keep the
  # route with no Prefix-SID: attribute discard. Neither checks a
  # transposition, an argument or a behaviour, so the :ineligible cases
  # are kept with their SID; that is about best path, which GoBGP runs
  # on its RIB only. They differ on two cases.
  KEPT = {
    :srv6_tlv_empty                 => [:kept, nil],
    :srv6_tlv_overrun               => [:kept, nil],
    :srv6_sub_tlv_overrun           => [:kept, nil],
    :srv6_sid_info_short            => [:kept, nil],
    :srv6_sub_sub_tlv_overrun       => [:kept, nil],
    :srv6_transposition_too_long    => [:kept, 'fc00:0:9::'],
    :srv6_transposition_past_sid    => [:kept, 'fc00:0:9::'],
    :srv6_transposition_global      => [:kept, 'fc00:0:9::'],
    :srv6_argument_on_dt            => [:kept, 'fc00:0:9:1::'],
    :srv6_unknown_behavior_argument => [:kept, 'fc00:0:9:1::'],
    :srv6_unknown_behavior          => [:kept, 'fc00:0:9:1::'],
    :srv6_two_l3_tlvs               => [:kept, 'fc00:0:9::'],
    :srv6_unknown_sub_tlv           => [:kept, 'fc00:0:9::'],
    :srv6_reserved_set              => [:kept, 'fc00:0:9::'],
    :srv6_deprecated_tlv4           => [:kept, nil],
  }.freeze
  DID = {
    '4.10.0' => KEPT,
    '3.23.0' => KEPT.merge(
      # A SID Information of 20 octets read as if it were whole: the SID
      # is in its first 17, so it comes out right. Not malformed to it.
      :srv6_sid_info_short  => [:kept, 'fc00:0:9::'],
      # "panic: runtime error: slice bounds out of range [4:1]" in
      # SRv6ServiceTLV.DecodeFromBytes (prefix_sid.go:662): gobgpd exits.
      # Sub-TLV 200 with a one-octet value, before a whole SID
      # Information; section 7 says an unknown type is not malformed.
      # A crash like the two RT-constrain found in 3.23.0, recorded and
      # not filed, per the standing decision.
      :srv6_unknown_sub_tlv => :crash),
  }.freeze

  def setup
    unless G.available?
      flunk('gobgpd is not installed') if ENV['LAB_REQUIRE_GOBGP'] == '1'
      omit('gobgpd is not installed')
    end
    @version = G.version.to_s[/\d+\.\d+\.\d+/]
    Log.set_filename(StringIO.new)
    Log.level = Logger::WARN
  end

  def teardown
    puts "\n== gobgpd\n#{@router.log}" if @router && !passed?
    @router&.down
    @sim&.stop
  end

  def test_every_srv6_case
    got = run_cases
    if ENV['SRV6_PROBE'] == '1'
      puts "gobgpd #{@version}"
      got.each { |n, v| puts format('%-32s %s', n, v.inspect) }
      return
    end
    want = DID[@version] or omit("measured against #{DID.keys.join(' and ')}, found #{@version}: re-measure before asserting")
    assert_equal(want, got)
  end

  private

  def run_cases
    start
    got = {}
    only = ENV['SRV6_ONLY'] ? ENV['SRV6_ONLY'].split(',').collect(&:to_sym) : nil
    BGP::Fault.srv6_catalog.each_with_index do |c, i|
      name = c[:name]
      next if only && !only.include?(name)
      # The EVPN cases need an EVPN session: evpn_srv6_gobgp_test.rb.
      next if c[:route][:family] == :evpn
      v6 = c[:route][:family] == :ipv6_unicast
      prefix = v6 ? "2001:db8:99:#{i + 1}::/64" : "10.99.#{i + 1}.0/24"
      @drops = 0
      @sim.act('fault', 'case' => name.to_s, 'prefixes' => [prefix], 'next_hop' => NEXT_HOP)
      got[name] = wait_verdict(v6, prefix)
      if @router.exited?
        # The daemon died on this case: say so, and measure the rest on
        # a fresh one.
        got[name] = :crash
        @sim.stop
        @router.down
        start
      elsif got[name] == :reset
        assert_equal(true, wait_for_bool(30) { @sim.speaker.peers.first.established? }, "back after #{name}")
      end
    end
    got
  end

  def start
    @router = G.new(:local => '127.0.0.2', :as => AS, :router_id => '10.0.0.2', :peer => '127.0.0.1',
                    :peer_as => AS, :families => [G::VPN_IPV4])
    @router.up
    @sim = BGP::Sim::Injector.new('router_id' => '10.0.0.1', 'as' => AS, 'listen_address' => '127.0.0.1',
                                  'port' => @router.port,
                                  'neighbors' => [{ 'address' => '127.0.0.2', 'as' => AS,
                                                    'capabilities' => ['as4_byte', 'mbgp_ipv4_mpls_vpn_unicast',
                                                                       { 'mbgp' => %w[ipv4 unicast] },
                                                                       { 'mbgp' => %w[ipv6 unicast] }] }])
    @drops = 0
    @sim.speaker.events.on_event do |e|
      @drops += 1 if e.kind == :session && e.data[:state].to_s == 'Idle'
    end
    @sim.start
    assert_equal(true, wait_for_bool(40) { @sim.speaker.peers.first.established? }, 'the sim is up')
  end

  def wait_verdict(v6, prefix)
    v = nil
    wait_for_bool(3) { (v = verdict(v6, prefix)) != :absent }
    sleep 0.5
    return :reset if @drops > 0
    verdict(v6, prefix)
  end

  def verdict(v6, prefix)
    rib = @router.rib_family(v6 ? 'ipv6' : G::VPN_IPV4) || {}
    key = rib.keys.find { |k| k == prefix || k.end_with?(":#{prefix}") }
    return :absent unless key
    attrs = Array(rib[key]).first.to_h['attrs'].to_a
    psid = attrs.find { |a| a['type'] == 40 }
    return [:kept, nil] unless psid
    sid = Array(psid['TLVs']).collect { |t| Array(t['SubTLVs']).collect { |s| s['sid'] } }.flatten.compact.first
    [:kept, sid && IPAddr.new_ntoh(sid.unpack1('m0')).to_s]
  end

  def wait_for_bool(seconds)
    deadline = Time.now + seconds
    until Time.now > deadline
      return true if yield
      sleep 0.2
    end
    false
  end
end
