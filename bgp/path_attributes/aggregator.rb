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

  class Aggregator < Attr

    def initialize(*args)
      @flags, @type, @as4byte =OPTIONAL_TRANSITIVE, AGGREGATOR, false
      if args[0].is_a?(String) and args[0].is_packed?
        parse(*args)
      elsif args.size==2 and
        args[0].is_a?(String) and args[1].is_a?(Integer)
        @ip_address = IPAddr.create(args[0])
        self.asn = args[1]
      elsif args[0].is_a?(self.class)
        parse(args[0].encode, *args[1..-1])
      elsif args[0].is_a?(Hash)
        @ip_address = IPAddr.create(args[0][:address])
        self.asn = args[0][:asn]
      else
        raise ArgumentError, "invalid argument, #{args.inspect}"
      end
    end
    
    def asn=(arg)
      raise unless arg.is_a?(Integer)
      @as=arg
    end
    

    def address=(val)
      @ip_address=IPAddr.create(val)
    end

    def address
      @ip_address.to_s
    end
    
    def asn
      @as
    end

    def as(sep='')
      case sep
      when '.'
        has = @as >> 16
        las = @as & 0xffff
        [has,las].join('.')
      else
        @as
      end
    end
    
    def aggregator(as4byte=@as4byte)
      "#{address}, #{as(as4byte ? '.':'')}"
    end
    
    def to_s(method=:default)
      super(aggregator, method)
    end
    
    def parse(s,as4byte=false)
      @flags, @type, _, @as, addr = super(s, as4byte ? 'NN' : 'nN')
      self.address = addr
    end
    
    def encode(as4byte=@as4byte)
      f = as4byte ? 'N' : 'n'
      super([@as].pack(f) + @ip_address.hton)
    end

    # RFC 6793 section 3: on a 4-octet AS session, AGGREGATOR carries a
    # 4-octet AS number (8 octets in all, RFC 7606 section 7.7).
    def encode4
      encode(true)
    end
    
    def to_hash
      {:aggregator=> {:asn=> asn, :address=> address}}
    end
    
  end

  class As4_aggregator < Aggregator
    def initialize(*args)
      super(*args)
      @flags, @type, @as4byte =OPTIONAL_TRANSITIVE, AS4_AGGREGATOR, true
    end
    def parse(s,as4byte=@as4byte)
      super(s,true)
    end
    # RFC 6793 section 3: AS4_AGGREGATOR always carries a 4-octet AS
    # number, whatever the session uses.
    def encode(as4byte=true)
      super(true)
    end

    def aggregator(as4byte=@as4byte)
      super(true)
    end

    # Its own key, where it used to inherit Aggregator's :aggregator.
    # Path_attribute then rebuilt a 2 octet AGGREGATOR from this hash and
    # cut the AS number with it, silently: AS 4200000001 came back as
    # 59905. The registry has taken an :as4_aggregator key all along.
    def to_hash
      {:as4_aggregator=> super[:aggregator]}
    end

  end
  
  class Aggregator
    class << self
      def new_hash(arg={})
        new arg[:address], arg[:as]
      end
    end    
  end

  # The AS number size follows the session (RFC 6793 section 3).
  Attr.register(ATTR::AGGREGATOR, Aggregator, :aggregator, session: :as4byte)
  # RFC 6793 section 3: AS4_AGGREGATOR always carries a 4-octet AS number.
  Attr.register(ATTR::AS4_AGGREGATOR, As4_aggregator, :as4_aggregator)

end

load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0