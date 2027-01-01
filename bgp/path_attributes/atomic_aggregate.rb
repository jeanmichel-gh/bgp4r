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

  class Atomic_aggregate < Attr
    def initialize(arg=nil)
      # RFC 4271 section 4.3: ATOMIC_AGGREGATE is well-known discretionary,
      # so the Transitive bit is set and the Optional bit is not.
      @flags, @type=WELL_KNOWN_DISCRETIONARY, ATOMIC_AGGREGATE
      if arg.is_a?(String) and arg.is_packed?
        parse(arg)
      elsif arg.nil?
      else
        raise ArgumentError, "invalid argument, #{arg.class} #{arg}"
      end
    end
    # The attribute carries no value, so the hash says only that it is
    # there. It used to answer {}, which added no key when
    # Path_attribute#to_hash merged it, so a round tripped attribute set
    # came back without ATOMIC_AGGREGATE in it and said nothing. The
    # registry has taken an :atomic_aggregate key all along.
    def to_hash
      {:atomic_aggregate=> true}
    end

    private

    # Keep the flags received, so an attribute parsed from the wire is
    # encoded back as it came, odd flags included.
    def parse(s)
      @flags, @type, _ = super(s)
    end
  end

  Attr.register(ATTR::ATOMIC_AGGREGATE, Atomic_aggregate, :atomic_aggregate) { Atomic_aggregate.new }

end

load "../../test/unit/path_attributes/#{ File.basename($0.gsub(/.rb/,'_test.rb'))}" if __FILE__ == $0
