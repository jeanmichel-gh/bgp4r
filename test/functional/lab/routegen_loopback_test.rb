#--
# Copyright 2026 Jean-Michel Esnault.
# All rights reserved.
# See LICENSE.txt for permissions.
#
# This file is part of BGP4R.
# SPDX-License-Identifier: BSD-2-Clause
#++

# lab/topologies/routegen over loopback, as plain processes. No Docker.
#
#   ruby -I. test/functional/lab/routegen_loopback_test.rb
#   ROUTEGEN_COUNT=200000 ruby -I. test/functional/lab/routegen_loopback_test.rb

require_relative 'routegen_scenario'

class LabRoutegenLoopbackTest < Test::Unit::TestCase
  include RoutegenScenario

  PORT = LabHelper::Local.free_port
  COUNT, PER_UPDATE = RoutegenScenario.sizes(3000, 127)

  # The same nodes as lab/topologies/routegen, moved to 127.0.0.1.
  def self.nodes
    topo = File.join(LabHelper::ROOT, 'lab', 'topologies', 'routegen')
    gen = YAML.safe_load(File.read(File.join(topo, 'gen.yml')))
    sink = YAML.safe_load(File.read(File.join(topo, 'sink.yml')))
    sink.merge!('listen_address' => '127.0.0.1', 'port' => PORT)
    sink['neighbors'][0]['address'] = '127.0.0.1'
    gen['neighbors'][0].merge!('address' => '127.0.0.1', 'port' => PORT, 'retry' => 0.5)
    { 'sink' => sink, 'gen' => gen }
  end

  def self.startup
    env = { 'ROUTEGEN_COUNT' => COUNT.to_s, 'ROUTEGEN_PER_UPDATE' => PER_UPDATE.to_s }
    @@lab = LabHelper::Local.new(nodes, env: env)
    @@lab.up
  end

  def self.shutdown
    @@lab.down
  end

  def setup
    @lab = @@lab
  end

  def gen_addr ; '127.0.0.1' ; end
  def sink_addr ; '127.0.0.1' ; end
  def count ; COUNT ; end
  def per_update ; PER_UPDATE ; end
end
