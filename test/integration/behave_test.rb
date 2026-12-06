# frozen_string_literal: true

require 'test/unit'
require 'stringio'
require 'timeout'
require 'ospfv2'
require 'ospfv2/core'
require 'ospfv2/simulator'

# The simulator's behaviours (Fault::BEHAVIOURS; docs/design/ti-lfa.md,
# step 4c) held to what the router core beside it learns, over the
# in-memory segment in real time: a 2 by 2 grid with a Node-SID on each
# router, behind the simulator. test/unit/sim/behave_test.rb holds what the
# simulator sends.
class TestBehave < Test::Unit::TestCase
  include OSPFv2

  def setup
    LSDB::Link.reset
    @hub = Transport::Hub.new
    @sim_log = StringIO.new
    @core_log = []
    @loop = EventLoop.new(on_error: ->(e) { @core_log << "ERROR #{e.class}: #{e.message}" }).start
    t = Topology.from_hash('simulator' => { 'router_id' => '1.1.1.1', 'interface' => '10.0.0.1/24', 'hello_interval' => 1,
                                            'dead_interval' => 3, 'network_type' => 'p2p' },
                           'segment_routing' => {}, 'grid' => { 'columns' => 2, 'rows' => 2, 'sids' => 1 })
    @sim = Simulator.new(t, transport: Transport::Loopback.new(@hub, '10.0.0.1'), log: @sim_log, min_ls_interval: 0)
    @sim.start
    @core = Core::Instance.new(router_id: '9.9.9.9', loop: @loop, logger: ->(_level, msg) { @core_log << msg })
    @loop.call do
      @core.add_interface(name: 'eth0', address: '10.0.0.9/24', type: :p2p, hello_interval: 1, dead_interval: 3,
                          transport: Transport::Loopback.new(@hub, '10.0.0.9'))
      @core.opaque = true
      @core.segment_routing = { srgb: [90_000, 1000], srlb: [89_000, 1000], index: 99 }
      @core.start
    end
    wait_for { full? && route?('0.1.0.2/32') && route?('0.2.0.2/32') }
  end

  def teardown
    @sim&.stop
    @loop.call { @core&.stop }
    @loop.stop
  end

  def wait_for(timeout = 30)
    Timeout.timeout(timeout) { sleep 0.05 until yield }
  rescue Timeout::Error
    flunk "timed out\ncore:\n#{@core_log.last(30).join("\n")}\nsim:\n#{@sim_log.string[-3000..]}"
  end

  def full? = @loop.call { @core.neighbors.first&.full? }

  def route?(prefix)
    a, len = prefix.split('/')
    @loop.call { @core.routes.key?([Core::Addr.to_i(a), len.to_i]) }
  end

  def node_srgb(rid) = @loop.call { @core.sr_labels&.nodes&.dig([0, rid])&.srgb }

  def out_labels(prefix) = @loop.call { @core.sr_labels&.out_labels&.[](prefix)&.values }

  # RFC 2328 16.1 (2)(b): r1c2's links have no link back, so no route
  # crosses it, and its own prefix goes; behave_stop brings both back.
  def test_stale_lsa
    @sim.behave(:stale_lsa, router: 'r1c2')
    wait_for { !route?('0.1.0.2/32') }
    assert route?('0.2.0.2/32'), 'r2c2 still through r2c1'
    have = @loop.call { @core.database.find { |_, l| l.type == 1 && Core::Addr.to_s(l.advr) == '0.1.0.2' }&.last }
    refute have.max_age?, 'its LSA is still there, as it was'
    @sim.behave_stop
    wait_for { route?('0.1.0.2/32') }
  end

  # RFC 8665 section 3.2, RFC 8660 section 2.4: r2c2's block moves, and
  # the simulator's own moves the labels the core pushes toward it.
  def test_srgb_change
    @sim.behave(:srgb_change, router: 'r2c2')
    wait_for { node_srgb('0.2.0.2') == [[116_000, 8000]] }
    @sim.behave_stop
    wait_for { node_srgb('0.2.0.2') == [[16_000, 8000]] }
    assert_equal [16_004], out_labels('0.2.0.2/32'), 'index 4 in the next hop\'s SRGB'
    sleep 1.1 # MinLSArrival (RFC 2328 section 13 (5a)) for the next instance of the simulator's RI
    @sim.behave(:srgb_change, router: 'sim', start: 30_000)
    wait_for { out_labels('0.2.0.2/32') == [30_004] }
  end

  # RFC 2328 10.2, 10.3: the core's InactivityTimer fires when hellos
  # stop, and the adjacency comes back when they return.
  def test_flap
    out = @sim.behave(:flap, count: 1)
    assert_equal [4.0, 3.0], out[:params].values_at(:down, :up), 'dead 3 s and hello 1 s'
    wait_for(10) { !full? }
    wait_for(15) { !route?('0.1.0.2/32') } # the core's new router-LSA may wait MinLSInterval, 5 s
    wait_for(30) { full? && route?('0.1.0.2/32') }
    wait_for(10) { @sim.behaviour.nil? }
    assert_includes @sim.events.map(&:text), 'behaviour flap ended'
  end
end
