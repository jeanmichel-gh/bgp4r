#--
# Copyright 2011, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require "bgp/iana"

require 'test/unit'
class TestBgpIana < Test::Unit::TestCase
  def test_afi?
    assert_equal 1, IANA.afi?(:ipv4)
    assert_equal 2, IANA.afi?(:ipv6)
    assert_equal 5, IANA.afi?(:bbn)
    assert_equal 12, IANA.afi?(:appletalk)
    assert_equal 'IPv4', IANA.afi?(1)
    assert_equal 'IPv6', IANA.afi?(2)
    assert_equal 'NSAP', IANA.afi?(3)
  end
  def test_safi?
    assert_equal 1, IANA.safi?(:unicast)
    assert_equal 2, IANA.safi?(:multicast)
    assert_equal 4, IANA.safi?(:label_nlri)
    assert_equal 5, IANA.safi?(:mcast_vpn)
    assert_equal 64, IANA.safi?(:tunnel)
    assert_equal 65, IANA.safi?(:vpls)
  end
  # The display forms. afi? and safi? answer nil for a code point the
  # registries here do not name, and every printer in bgp4r interpolated
  # that nil, so an unnamed family came out as nothing at all.
  def test_the_name_of_a_family_the_registries_do_not_name_is_its_number
    # The long form, name and number, which is what the printers show.
    assert_equal 'IPv4 (1)', IANA.afi_s(1)
    assert_equal 'L2VPN (25)', IANA.afi_s(25)
    assert_equal 'Unicast (1)', IANA.safi_s(1)
    assert_equal 'Labeled VPN Unicast (128)', IANA.safi_s(128)
    # With no name there is no point in the parentheses: the number once.
    assert_equal '999', IANA.afi_s(999)
    assert_equal '77', IANA.safi_s(77)
    assert_equal '0', IANA.afi_s(0)
    assert_equal '65535', IANA.safi_s(65535)
    # The brief form is the name or the number, with no parentheses.
    assert_equal 'IPv4', IANA.afi_name(1)
    assert_equal 'Unicast', IANA.safi_name(1)
    assert_equal 999, IANA.afi_name(999)
    assert_equal 77, IANA.safi_name(77)
    # And afi? and safi? still answer nil, which is what a caller asking
    # whether a family has a name needs.
    assert_nil IANA.afi?(999)
    assert_nil IANA.safi?(77)
  end
end
