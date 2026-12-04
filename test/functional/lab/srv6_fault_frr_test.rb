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

# `BGP::Fault::SRV6` against FRR's bgpd: each case sent by bgp4r-sim,
# through its `fault` action, on a VPN-IPv4 route of its own, and what
# bgpd's own JSON says it kept. RFC 9252 section 7 is what each case
# expects; FRR's answers are recorded, measured against 10.5.1 on the
# owner's VM on 2026-12-01, and asserted so a later FRR that differs says
# so. docs/design/srv6-services.md pull request 2. No Docker, no zebra.
#
#   ruby -I. test/functional/lab/srv6_fault_frr_test.rb
#   SRV6_PROBE=1 ruby -I. test/functional/lab/srv6_fault_frr_test.rb   # prints, asserts nothing
#
# **The next hop is IPv4**, where RFC 9252 section 5.1 puts an IPv6 one.
# A standalone bgpd 10 refuses the Extended Next Hop capability over an
# IPv4 session with no zebra: "No local IPv6 address, and zebra does not
# support V6 routing with v4 nexthops", then Cease 6/0, measured. Section
# 7's checks are on the Prefix-SID attribute and not on the next hop, so
# the matrix measures them on the route this bgpd can be sent; the same
# cases on an IPv6 session send the IPv6 next hop (Fault.srv6_update).
# The global IPv6 case is not run here for the same reason.
#
# Omitted when FRR's bgpd is not installed, unless LAB_REQUIRE_FRR=1.
#
# BGP:: names are written out in full, see Conventions in CLAUDE.md.

require 'test/unit'
require 'stringio'
require 'bgp4r'
require 'bgp/sim'
require_relative 'lab_helper'

class LabSrv6FaultFrrTest < Test::Unit::TestCase
  include LabHelper

  F = LabHelper::Frr
  LOCAL = '127.0.0.1'
  FRR = '127.0.0.2'
  AS = 65000

  MEASURED = (10..10).freeze

  # Needs IPv6 unicast, which a standalone bgpd 10 refuses over IPv4.
  NOT_RUN = %i[srv6_transposition_global].freeze

  # What bgpd 10.5.1 did, per case: :absent (not in its VPN table, the
  # session up), [:kept, remoteSid], [:kept, nil] (the route without the
  # attribute, or with no SID read from it) or :reset. Measured with
  # SRV6_PROBE=1 and SRV6_LOG=1 on 2026-12-01, each case also run alone,
  # with bgpd's own log line beside it in the comments. Section 7 asks
  # :absent for the first five and a kept route for the rest (:ineligible
  # is about best path, which a bgpd with no VRF never runs for the
  # route). **bgpd agrees with section 7 on none of the five malformed
  # cases and resets on one case the section says is not malformed.**
  FRR_DID = {
    # "Malformed SRv6 Service Sub-TLV attribute - insufficent data", then
    # the UPDATE kept without the Prefix-SID: attribute discard.
    :srv6_tlv_empty                 => [:kept, nil],
    :srv6_tlv_overrun               => [:kept, nil],
    :srv6_sub_tlv_overrun           => [:kept, nil],
    # "BGP attribute PREFIX_SID, fetch error", NOTIFICATION 3/5.
    :srv6_sid_info_short            => :reset,
    # The SID Structure's Length is not checked: kept, SID and all.
    :srv6_sub_sub_tlv_overrun       => [:kept, 'fc00:0:9::'],
    :srv6_transposition_too_long    => [:kept, 'fc00:0:9::'],
    :srv6_transposition_past_sid    => [:kept, 'fc00:0:9::'],
    :srv6_transposition_global      => :not_run,
    :srv6_argument_on_dt            => [:kept, 'fc00:0:9:1::'],
    :srv6_unknown_behavior_argument => [:kept, 'fc00:0:9:1::'],
    :srv6_unknown_behavior          => [:kept, 'fc00:0:9:1::'],
    :srv6_two_l3_tlvs               => [:kept, 'fc00:0:9::'],
    # "SRv6 Service Sub-TLV sub-type=200 is not supported, skipped", then
    # "PREFIX_SID, fetch error" and NOTIFICATION 3/5. Section 7: "Any
    # TLV, Sub-TLV, or Sub-Sub-TLV is not considered malformed because
    # its Type is unrecognized."
    :srv6_unknown_sub_tlv           => :reset,
    :srv6_reserved_set              => [:kept, 'fc00:0:9::'],
    :srv6_deprecated_tlv4           => [:kept, nil],
  }.freeze

  def setup
    unless F.available?
      flunk('FRR bgpd is not installed') if ENV['LAB_REQUIRE_FRR'] == '1'
      omit('FRR bgpd is not installed')
    end
    major = F.major
    unless F.measured?(MEASURED, major)
      omit("measured against FRR #{MEASURED}, found #{major.inspect}: re-measure before asserting")
    end
    Log.set_filename(StringIO.new)
    Log.level = Logger::WARN
  end

  def teardown
    puts "\n== bgpd\n#{@router.log}" if @router && !passed?
    @router&.down
    @sim&.stop
  end

  def test_every_srv6_case
    got = run_cases
    if ENV['SRV6_PROBE'] == '1'
      got.each { |n, v| puts format('%-32s %s', n, v.inspect) }
      return
    end
    assert_equal(FRR_DID, got)
  end

  # The good route first: what the cases are compared with. FRR keeps
  # it with the SID as sent, which is what makes an :absent below a
  # verdict about the case and not about the harness.
  def test_the_clean_route_is_kept_with_its_sid
    start
    @sim.act('fault', 'case' => 'srv6_reserved_set', 'prefixes' => ['10.99.0.0/24'], 'next_hop' => F::NEXT_HOP)
    assert_equal([:kept, 'fc00:0:9::'], wait_verdict('10.99.0.0/24'))
  end

  private

  def run_cases
    start
    got = {}
    only = ENV['SRV6_ONLY'] ? ENV['SRV6_ONLY'].split(',').collect(&:to_sym) : nil
    BGP::Fault.srv6_names.each_with_index do |name, i|
      # The EVPN cases need an EVPN session and are measured through a
      # GoBGP in evpn_srv6_gobgp_test.rb; FRR 10.7.1 has no EVPN SRv6.
      next if BGP::Fault.srv6_catalog[i][:route][:family] == :evpn
      next got[name] = :not_run if NOT_RUN.include?(name)
      next if only && !only.include?(name)
      mark = @router.log.size
      prefix = "10.99.#{i + 1}.0/24"
      @drops = 0
      @sim.act('fault', 'case' => name.to_s, 'prefixes' => [prefix], 'next_hop' => F::NEXT_HOP)
      got[name] = wait_verdict(prefix)
      if ENV['SRV6_LOG']
        puts "== #{name}", @router.log[mark..].lines.grep(/NOTIF|withdraw|malformed|error|prefix.?sid|srv6|attr/i)
                                     .grep_v(/KEEPALIVE/).first(8).join
      end
      if got[name] == :reset
        assert_equal(true, wait_for_bool(30) { @sim.speaker.peers.first.established? }, "back after #{name}")
      end
    end
    got
  end

  def start
    @router = F.new(:local => FRR, :as => AS, :router_id => '10.0.0.2', :peer => LOCAL, :peer_as => AS,
                    :port => LabHelper::Local.free_port, :families => [F::VPN],
                    :neighbor_lines => [" neighbor #{LOCAL} passive"])
    @sim = BGP::Sim::Injector.new('router_id' => '10.0.0.1', 'as' => AS, 'listen_address' => LOCAL,
                                  'local_address' => LOCAL, 'port' => @router.port,
                                  'neighbors' => [{ 'address' => FRR, 'as' => AS, 'port' => @router.listen_port,
                                                    'connect' => true, 'retry' => 0.5,
                                                    'capabilities' => %w[as4_byte mbgp_ipv4_mpls_vpn_unicast] }])
    @drops = 0
    @sim.speaker.events.on_event do |e|
      @drops += 1 if e.kind == :session && e.data[:state].to_s == 'Idle'
    end
    @sim.start
    @router.up
    assert_equal(true, wait_for_bool(60) { @sim.speaker.peers.first.established? }, 'the sim is up')
  end

  # What bgpd holds for prefix after a case, once it has settled.
  def wait_verdict(prefix)
    v = nil
    wait_for_bool(3) { (v = verdict(prefix)) != :absent }
    sleep 0.5
    return :reset if @drops > 0
    verdict(prefix)
  end

  def verdict(prefix)
    d = @router.vty_json("show bgp ipv4 vpn #{prefix} json") || {}
    paths = d.values.collect { |r| r.is_a?(Hash) ? r['paths'] : nil }.compact.flatten
    return :absent if paths.empty?
    [:kept, paths.first['remoteSid']]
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
