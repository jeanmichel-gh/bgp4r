#--
# Copyright 2008, 2009, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'bgp/optional_parameters/capability'

module BGP
module OPT_PARM
module CAP
  
class As4 < OPT_PARM::Capability
  # Three ways, like everything else: the AS number, a hash, or wire
  # bytes. The hash path was missing, so a Hash became @as and encode
  # raised TypeError inside pack. It takes the hash to_hash produces,
  # {:code=>65, :capability=>{:as=>100}}, and the bare {:as=>100} too,
  # since a caller writing one by hand has no reason to nest it.
  def initialize(s)
    if s.is_a?(String) and s.is_packed?
      parse(s)
    elsif s.is_a?(Hash)
      super(OPT_PARM::CAP_AS4)
      h = s[:capability] || s
      @as = h[:as]
    else
      super(OPT_PARM::CAP_AS4)
      @as=s
    end
  end
  
  def encode(extended: false)
    super([@as].pack('N'), :extended => extended)
  end

  def parse(s)
    @as = super(s).unpack('N')[0]
  end

  def to_s
    super + "\n    Capability(#{CAP_AS4}): 4-octet AS number: " + @as.to_s
  end

  # The AS number is the whole of this capability, and a revision that
  # advertises or removes it says nothing without it.
  def to_s_brief
    "AS4 #{@as}"
  end

  def to_hash
    super({:as => @as})
  end
end
end
end
end

load "../../test/unit/optional_parameters/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
