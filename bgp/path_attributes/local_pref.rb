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

  class Local_pref < Attr

    class << self
      def new_hash(arg={})
        new arg
      end
    end

    def initialize(arg=100)
      @flags, @type = WELL_KNOWN_MANDATORY, LOCAL_PREF
      if arg.is_a?(String) and arg.is_packed?
        parse(arg)
      elsif arg.is_a?(self.class)
        parse(arg.encode)
      elsif arg.is_a?(Integer)
        self.local_pref = arg
      elsif arg.is_a?(Hash) and arg[:local_pref]
        self.local_pref = arg[:local_pref]
      else
        raise ArgumentError, "invalid argument, #{arg.inspect}"
      end
    end

    def local_pref=(val)
      raise ArgumentError, "invalid argument" unless val.is_a?(Integer)
      @local_pref=val
    end
    
    def +(val)
      @local_pref +=val
    end

    def to_i
      @local_pref
    end
    
    def to_hash
      {:local_pref=>to_i}
    end

    def encode
      super([to_i].pack('N'))
    end

    def local_pref
      format("(0x%4.4x) %d", to_i, to_i)
    end

    def to_s(method=:default)
      super(local_pref, method)
    end

    private

    def parse(s)
      @flags, @type, _, @local_pref = super(s,'N')
    end

  end

  Attr.register(ATTR::LOCAL_PREF, Local_pref, :local_pref)

end
load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
