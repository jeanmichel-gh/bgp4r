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

  class Multi_exit_disc < Attr

    class << self
      def new_hash(arg={})
        new arg
      end
    end

    def initialize(arg=0)
      @flags, @type=OPTIONAL, MULTI_EXIT_DISC
      if arg.is_a?(String) and arg.is_packed?
        parse(arg)
      elsif arg.is_a?(self.class)
        parse(arg.encode)
      elsif arg.is_a?(Integer)
        @med = arg
      elsif arg.is_a?(Hash) and arg[:multi_exit_disc] or arg[:med]
        self.med = arg[:med] if arg[:med]
        self.med = arg[:multi_exit_disc] if arg[:multi_exit_disc]
      else
        raise ArgumentError, "invalid argument, #{arg.inspect}"
      end
    end

    def med=(val)
      raise ArgumentError, "invalid argument" unless val.is_a?(Integer)
      @med=val
    end

    def to_i
      @med
    end

    def +(val)
      @med +=val
    end

    def encode
      super([to_i].pack('N'))
    end
    
    def multi_exit_disc
      format("(0x%4.4x) %d", to_i, to_i)
    end

    def to_s(method=:default)
      super(multi_exit_disc, method)
    end

    def to_hash
      {:med=>to_i}
    end

    private

    def parse(s)
      @flags, @type, _, @med=super(s,'N')
    end

  end

  Attr.register(ATTR::MULTI_EXIT_DISC, Multi_exit_disc, :multi_exit_disc, :med)

end
load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
