#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

# `bgp4rd`, the daemon, and `bgp4r-cli`, its client. Not loaded by
# bgp4r.rb: require 'bgp/daemon' to use it, the same arrangement
# bgp/rib.rb and bgp/capture.rb have.
#
# docs/daemon.md is the design and the guide.

require 'bgp/daemon/speaker'
require 'bgp/daemon/log_ring'
require 'bgp/daemon/views'
require 'bgp/daemon/control'
require 'bgp/daemon/candidate'
require 'bgp/daemon/api'
require 'bgp/daemon/client'
require 'bgp/daemon/cli'
require 'bgp/daemon/server'
