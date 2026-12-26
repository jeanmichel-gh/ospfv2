require 'test/unit'
require 'ospfv2/simulator'
require_relative '../../support/capture_transport'

# What changed since the topology file, and the area put back
# (routescope docs/design/injectors-and-simulators.md, step 6).
class TestSimulatorReset < Test::Unit::TestCase
  include OSPFv2

  INTERVAL = 0.4

  def topo(sr: false)
    Topology.build do
      simulator router_id: '1.1.1.1', interface: '192.168.1.1/24', hello_interval: 60
      grid columns: 2, rows: 2, metric: 10
      router 'edge', id: '10.0.0.1' do
        summaries '30.0.0.0/24', count: 2, metric: 15
        externals '50.0.0.0/24', count: 2, metric: 20
      end
      link 'r2c2', 'edge', metric: 5
      link 'r1c1', 'edge', metric: 7, state: :down
    end
  end

  def sim(interval = 0)
    @sim = Simulator.new(topo, transport: CaptureTransport.new('192.168.1.1'), min_ls_interval: interval)
  end

  def teardown
    LsAge.aging(@aging ? :on : :off)
    @sim&.stop
  end

  def setup
    @aging = LsAge.aging?
  end

  def texts = @sim.changes.map { _1[:text] }

  # Every LSA's contents, without what a new instance changes. A router
  # LSA's links in one order: a link put back goes last.
  def contents
    @sim.ls_db.all.to_h do |l|
      d = Core::Lsa.parse(l.encode.b).detail
      [l.key, d.key?(:links) ? d.merge(links: d[:links].sort_by(&:to_s)) : d]
    end
  end

  def test_a_fresh_simulator_has_no_changes_and_a_reset_does_nothing
    sim.start
    seqs = @sim.ls_db.all.map { _1.sequence_number.to_I }
    assert_equal [], @sim.changes
    assert_equal({ undone: [], deferred_ms: 0 }, @sim.reset)
    assert_equal seqs, @sim.ls_db.all.map { _1.sequence_number.to_I }
  end

  def test_what_changed_is_listed_and_undone
    sim.start
    before = contents
    @sim.set_metric('r2c2--edge', 100)
    @sim.link_down('r1c1--r1c2')
    @sim.link_up('r1c1--edge')
    @sim.routes_withdraw('edge', '50.0.1.0/24')
    @sim.routes_withdraw('edge', '30.0.0.0/24')
    @sim.lsa_flush('router', '0.2.0.1', '0.2.0.1')
    @sim.aging = !@aging
    @sim.min_ls_interval = 1
    assert_equal ['r1c1--r1c2 down', 'r2c2--edge metric 5 to 100', 'r1c1--edge up', 'edge 50.0.1.0/24 withdrawn',
                  'edge 30.0.0.0/24 withdrawn', 'router 0.2.0.1 from 0.2.0.1 flushed', "aging #{@aging ? 'off' : 'on'}",
                  'MinLSInterval 0.0 s to 1.0 s'], texts
    assert_equal({ kind: :metric, name: 'r2c2--edge', from: 5, to: 100, text: 'r2c2--edge metric 5 to 100' }, @sim.changes[1])
    listed = @sim.changes
    assert_equal listed, @sim.reset[:undone]
    assert_equal [], @sim.changes
    assert_equal before, contents
    assert(@sim.ls_db.all.select { @sim.ls_db.proxied?(_1.advertising_router) }.none? { _1.ls_age.to_i == 3600 })
    assert_match(/reset to the topology file: r1c1--r1c2 down; /, @sim.events.last.text)
  end

  def test_a_value_put_back_by_hand_is_no_change
    sim
    @sim.set_metric('r2c2--edge', 100)
    @sim.set_metric('r2c2--edge', 5)
    @sim.routes_withdraw('edge', '50.0.1.0/24')
    @sim.routes_advertise('edge', '50.0.1.0/24')
    assert_equal [], @sim.changes
  end

  # MinLSInterval still holds: a reset right after the change says how long.
  def test_a_reset_waits_out_min_ls_interval
    sim(INTERVAL).start
    @sim.routes_withdraw('edge', '50.0.1.0/24')
    r = @sim.reset
    assert r[:deferred_ms].between?(1, INTERVAL * 1000)
    assert_equal [], @sim.changes, 'on its way back'
    @sim.ls_db.ls_ack(@sim.ls_db.lookup(:as_external, '50.0.1.0', '10.0.0.1'))
    sleep INTERVAL + 0.2
    assert_equal 0, @sim.ls_db.lookup(:as_external, '50.0.1.0', '10.0.0.1').ls_age.to_i
  end

  def test_a_flush_of_all_and_stopped_hellos
    sim.start
    before = contents
    @sim.flush_all
    @sim.stop
    assert_equal ['every LSA flushed', 'hellos stopped'], texts
    @sim.reset
    assert @sim.running?
    assert_equal [[], before], [@sim.changes, contents]
  end

  def test_a_flap_a_behaviour_and_a_fault
    sim.start
    before = contents
    @sim.flap('r1c1--r1c2', count: 100, interval: 0.05)
    @sim.behave(:stale_lsa, router: 'edge')
    @sim.fault(Fault.names.first)
    sleep 0.1
    assert_equal ['behaviour stale_lsa edge running', 'r1c1--r1c2 flapping', '1 fault LSA sent'],
                 texts.reject { _1 == 'r1c1--r1c2 down' }
    @sim.reset
    sleep 0.15
    assert_equal [[], nil, before], [@sim.changes, @sim.behaviour, contents]
    assert_equal [], @sim.faults[:sent]
  end
end
