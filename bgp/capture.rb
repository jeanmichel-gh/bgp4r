#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

# Reading BGP off a wire: a pcap reader, a dissector, the TCP reassembly
# that frames messages out of a stream, and the `bgp4r` command.
#
# Not loaded by bgp4r.rb: require 'bgp/capture' to use it, which is the
# same arrangement bgp/rib.rb has. A script that drives a session has no
# use for a dissector, and this pulls in json, time and optparse when the
# command runs.

require 'bgp/capture/pcap'
require 'bgp/capture/dissect'
require 'bgp/capture/stream'
require 'bgp/capture/sessions'
require 'bgp/capture/cli'
