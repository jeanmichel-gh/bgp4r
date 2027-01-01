#--
# Copyright 2008, 2009, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'bgp/path_attributes/originator_id'
require 'test/unit'  
class Originator_id_Test < Test::Unit::TestCase
  include BGP
  def test_1
    orig_id = Originator_id.new('10.0.0.1')
    assert_equal('10.0.0.1', orig_id.originator_id)
    assert_equal("[Oncr]  (9) Originator Id: [8009040a000001] '10.0.0.1'", orig_id.to_s)
    assert_equal(167772161, orig_id.to_i)
    assert_equal('8009040a000001', orig_id.to_shex)
    assert_equal('80090401010101', Originator_id.new('1.1.1.1').to_shex)
    assert_equal(orig_id.to_shex, Originator_id.new(orig_id.encode).to_shex)
    orig_id1 = Originator_id.new(orig_id)
    assert_equal(orig_id.encode, orig_id1.encode)
  end
  # An Integer address is packed into four octets, so one that does not fit
  # is refused by IPAddr.create rather than truncated. It used to come back
  # as a different address: -1 became 255.255.255.255.
  def test_an_integer_that_does_not_fit_is_refused
    assert_raise(ArgumentError) { BGP::Originator_id.new(-1) }
    assert_raise(ArgumentError) { BGP::Originator_id.new(2**32) }
    assert_equal('80090400000000', BGP::Originator_id.new(0).to_shex)
  end

end
