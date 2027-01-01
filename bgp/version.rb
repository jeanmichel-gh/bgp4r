#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

module BGP
  # One place for the version, read by bgp4r.gemspec and printed by
  # `bgp4r version`. It lived in the gemspec alone until there was an
  # executable to print it, and a command cannot print what the library
  # does not answer.
  unless const_defined? :VERSION
    VERSION = '0.0.19'
  end
end
