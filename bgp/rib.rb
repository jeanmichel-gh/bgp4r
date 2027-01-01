#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

# BGP routing information bases and the decision process (RFC 4271
# section 9). Not loaded by bgp4r.rb: require 'bgp/rib' to use it.

require 'bgp/rib/route'
require 'bgp/rib/decision'
require 'bgp/rib/adj_rib_in'
require 'bgp/rib/loc_rib'
require 'bgp/rib/adj_rib_out'
require 'bgp/rib/export'
require 'bgp/rib/update_builder'
require 'bgp/rib/mrai'
require 'bgp/rib/table'
require 'bgp/rib/peer_adapter'
require 'bgp/rib/vpn_route'
require 'bgp/rib/vpn_table'
require 'bgp/rib/evpn_path'
require 'bgp/rib/evpn_table'
require 'bgp/rib/vrf'
require 'bgp/rib/vpn_transport'
require 'bgp/rib/vrf_fib'
require 'bgp/rib/l3vpn'
require 'bgp/rib/macvrfs'
require 'bgp/rib/vrf_ce_table'
require 'bgp/rib/peer_feed'
require 'bgp/rib/router'
require 'bgp/rib/show'
require 'bgp/rib/view'
require 'bgp/rib/fib'
require 'bgp/rib/fib_installer'
