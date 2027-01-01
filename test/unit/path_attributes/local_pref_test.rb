#--
# Copyright 2008, 2009 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'bgp/path_attributes/local_pref'
require 'test/unit'  
class Local_pref_Test < Test::Unit::TestCase
  include BGP
  def test_1
    assert_equal("40050400000064", Local_pref.new.to_shex)
    assert_equal("40050400000064", Local_pref.new(100).to_shex)
    assert_equal("400504000000c8", Local_pref.new(200).to_shex)
    assert_equal('40050400000064', Local_pref.new(:local_pref=>100).to_shex)
    assert_raise(ArgumentError) { Local_pref.new({})}
  end
  def test_2
    lp =  Local_pref.new(200)
    assert_equal("400504000000c8", Local_pref.new(lp.encode).to_shex)
    assert_equal("(0x00c8) 200", Local_pref.new(200).local_pref)
    assert_equal("[wTcr]  (5) Local Pref: [400504000000c8] '(0x00c8) 200'", Local_pref.new(200).to_s)
    assert_equal(200, Local_pref.new(200).to_i)
    lp1 = Local_pref.new(lp)
    assert_equal(lp.encode, lp1.encode)
  end
  def test_3
    lp = Local_pref.new_hash :local_pref=>100
    assert_equal({:local_pref=>100}, lp.to_hash)
    assert_equal(lp.to_hash, Local_pref.new_hash(lp.to_hash).to_hash)
  end
end
