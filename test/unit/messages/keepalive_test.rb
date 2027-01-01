#--
# Copyright 2008, 2009, 2010 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'test/unit'
require 'bgp4r'

class Keepalive_Test < Test::Unit::TestCase
  include BGP
  def test_1
    Keepalive.new
    assert_match(/^(ff){16}001304$/, Keepalive.new.to_shex)
    assert_match(/^(ff){16}001304$/, Message.keepalive.unpack('H*')[0])
    assert_equal(Keepalive, Message.factory(Keepalive.new.encode).class)
  end
end
