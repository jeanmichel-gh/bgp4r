#--
# Copyright 2008, 2009, 2010, 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

require 'bgp/path_attributes/attribute'
require 'bgp/path_attributes/mp_reach'
require 'bgp/nlris/nlris'

module BGP

  class Mp_unreach < Attr

    include MpReachCommon

    attr_reader :safi, :nlris, :path_id

    def initialize(*args)
      @safi, @nexthops, @nlris, @path_id= 1, [], [], nil # default is ipv4/unicast
      @flags, @type = OPTIONAL, MP_UNREACH
      if args[0].is_a?(String) and args[0].is_packed?
        parse(*args)
      elsif args[0].is_a?(self.class)
        s = args.shift.encode
        parse(s, *args)
      elsif args[0].is_a?(Hash) and args.size==1
        set(*args)
      else
        raise ArgumentError, "invalid argument" 
      end
    end

    def afi
      @afi ||= @nlris[0].afi
    end

    def mp_unreach
      "\n    AFI #{IANA.afi_s(afi)}, SAFI #{IANA.safi_s(safi)}" +
      (['']+ @nlris.collect { |nlri| nlri.to_s }).join("\n      ")
    end

    def to_s(method=:default)
      super(mp_unreach, method)
    end
  
    def parse(s,arg=false)
      
      @flags, @type, _, value = super(s)
      @afi, @safi = value.slice!(0,3).unpack('nC')
      
      if arg.respond_to?(:path_id?)
        path_id_flag = arg.path_id? :recv, @afi, @safi
      else
        path_id_flag = arg
      end
      
      while value.size>0
        path_id = value.slice!(0,4).unpack('N')[0]  if path_id_flag
        # The family says how long its NLRI is; see
        # MpReachCommon::ClassMethods#nlri_size. nil is octets too short
        # to hold a length field, so stop and let the leftover below
        # raise rather than loop.
        n = self.class.nlri_size(value, @afi, @safi)
        break if n.nil? || n <= 0
        # true: this is MP_UNREACH_NLRI, so a labeled NLRI carries the RFC
        # 8277 section 2.4 Compatibility field where a label would be.
        # This is the one place that fact is known.
        @nlris << self.class.nlri_ntop(value.slice!(0,n), @afi, @safi,
                                       path_id, true)
      end
      raise RuntimeError, "leftover after parsing: #{value.unpack('H*')}" if value.size>0
    end
    
    def encode
      super([afi, @safi, @nlris.collect { |n| n.encode }.join].pack('nCa*'))
    end

    def to_hash
      {:mp_unreach=>super}
    end
    
  end

  Attr.register(ATTR::MP_UNREACH, Mp_unreach, :mp_unreach, session: :path_id)

end

load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
