#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

# `bgp4r-sim`, the route injector, and `bgp4r routegen`. Not loaded by
# bgp4r.rb: require 'bgp/sim' to use it, the same arrangement
# bgp/daemon.rb, bgp/rib.rb and bgp/capture.rb have.
#
# docs/daemon.md is the design and the guide, from its `bgp4r-sim, the
# injector` heading on.

require 'bgp/sim/sent'
require 'bgp/sim/injector'
require 'bgp/sim/views'
require 'bgp/sim/http'
require 'bgp/sim/server'
require 'bgp/sim/routegen'
