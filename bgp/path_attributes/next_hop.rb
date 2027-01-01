#--
# Copyright 2008, 2009, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++


require 'bgp/path_attributes/attribute'

module BGP

  class Next_hop < Attr

    # Both keys this attribute is registered under, :next_hop and its
    # alias :nexthop.
    HASH_KEYS = [:next_hop, :nexthop].freeze

    def initialize(*args)
      @flags, @type = WELL_KNOWN_MANDATORY, NEXT_HOP
      if args[0].is_a?(String) and args[0].is_packed?
        parse(args[0])
      elsif args[0].is_a?(self.class)
        parse(args[0].encode, *args[1..-1])
      elsif args[0].is_a?(Hash)
        key = HASH_KEYS.find { |k| args[0].has_key?(k) }
        raise ArgumentError, "invalid argument #{args[0].inspect}" unless key
        @next_hop = IPAddr.create(args[0][key])
      else
        @next_hop = IPAddr.create(*args)
      end
    end

    def next_hop
      @next_hop.to_s
    end
    def to_s(method=:default)
      super(next_hop, method)
    end
    
    def to_hash
      {:next_hop=> next_hop }
    end

    def to_i
      @next_hop.to_i
    end
    def parse(s)
      @flags, @type, _, value = super(s)
      @next_hop = IPAddr.new_ntoh(value[0,4])
    end

    def encode
      super(@next_hop.encode)
    end

  end

  Attr.register(ATTR::NEXT_HOP, Next_hop, :next_hop, :nexthop)

end
load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
