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

  module ATTR
  end

  class Originator_id < Attr

    class << self
      def new_hash(arg={})
        new arg[:originator_id]
      end
    end


    def initialize(*args)
      @flags, @type = OPTIONAL, ORIGINATOR_ID
      if args[0].is_a?(String) and args[0].is_packed?
        parse(args[0])
      elsif args[0].is_a?(self.class)
        parse(args[0].encode, *args[1..-1])
      else
        self.originator_id=args[0]
      end
    end

    def to_i
      @origin_id.to_i
    end
    def parse(s)
      @flags, @type, _, value = super(s)
      @origin_id = IPAddr.create(value)
    end

    def encode
      super(@origin_id.encode)
    end

    def to_s(method=:default)
      super(@origin_id.to_s, method)
    end
    
    def originator_id
      @origin_id.to_s
    end
    
    def to_hash
      {:originator_id=> originator_id}
    end
    
    def originator_id=(val)
      @origin_id=IPAddr.create(val)
    end


  end

  Attr.register(ATTR::ORIGINATOR_ID, Originator_id, :originator_id)

end

load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
