# frozen_string_literal: true

require 'test/unit'
require 'timeout'
require 'ospfv2/simulator'
require_relative '../../support/capture_transport'

# The simulator's behaviours (Fault::BEHAVIOURS; docs/design/ti-lfa.md,
# step 4c): flap, stale_lsa, srgb_change, and behave_stop undoing each.
# test/integration/behave_test.rb holds them to what a router core beside
# the simulator learns.
class TestSimulatorBehave < Test::Unit::TestCase
  include OSPFv2

  def setup
    t = Topology.from_hash('segment_routing' => {}, 'grid' => { 'columns' => 2, 'rows' => 2, 'sids' => 1 })
    @sim = Simulator.new(t, transport: CaptureTransport.new, min_ls_interval: 0)
  end

  def teardown = @sim.stop

  def router(rid) = @sim.ls_db.lookup(:router, rid, rid)

  def links_to(rid) = router(rid).links.select { _1.router_link_type.to_i == 1 }.map { _1.link_id.to_ip }.sort

  def seq(l) = l.sequence_number.to_I

  def ri_srgb(rid)
    @sim.ls_db.lookup(:area, '4.0.0.0', rid).decoded.ranges(Core::RouterInformation::SidLabelRange).map { [_1.first, _1.size] }
  end

  # ---- the catalog

  def test_the_catalog
    assert_equal %i[flap stale_lsa srgb_change], Fault.behaviour_names
    Fault.behaviours.each do |e|
      assert_match(/\ARFC \d+/, e[:rfc], e[:name])
      assert_empty e[:required] - e[:params].keys, e[:name]
    end
    e = assert_raise(ArgumentError) { Fault.behaviour(:bogus) }
    assert_match(/the behaviours are flap, stale_lsa, srgb_change/, e.message)
    assert_equal Fault.behaviours, @sim.faults[:behaviours]
  end

  def test_bad_calls
    { [:stale_lsa, {}] => /stale_lsa needs router/,
      [:stale_lsa, { router: 'nope' }] => /no router "nope"/,
      [:stale_lsa, { router: 'sim' }] => /the simulator's own router/,
      [:srgb_change, { router: 'r1c1', color: 1 }] => /takes router, start, not color/,
      [:srgb_change, { router: 'r1c1', start: 1_045_000 }] => /must fit from 16 to 1048575/,
      [:srgb_change, { router: 'r1c1', start: 14_000 }] => /overlap the SRLB/,
      [:flap, { count: 0 }] => /a count of 1 or more/,
      [:flap, {}] => /the neighbor is stopped/ }.each do |(name, params), want|
      e = assert_raise(ArgumentError) { @sim.behave(name, **params) }
      assert_match want, e.message, [name, params].inspect
      assert_nil @sim.behaviour, 'a refused behaviour is not running'
    end
  end

  def test_one_at_a_time
    @sim.behave(:srgb_change, router: 'r1c1')
    assert_equal :srgb_change, @sim.behaviour[:name]
    e = assert_raise(ArgumentError) { @sim.behave(:stale_lsa, router: 'r1c2') }
    assert_match(/behaviour srgb_change runs; stop it first/, e.message)
    assert_equal({ stopped: :srgb_change }, @sim.behave_stop)
    assert_equal({ stopped: nil }, @sim.behave_stop)
  end

  # ---- stale_lsa

  # RFC 2328 16.1 (2)(b): the far ends drop their links to r1c2, while
  # r1c2's own LSAs stay as they were.
  def test_stale_lsa
    mine = @sim.ls_db.all.select { _1.advertising_router.to_ip == '0.1.0.2' }
    before = mine.to_h { [_1.key, seq(_1)] }
    out = @sim.behave(:stale_lsa, router: 'r1c2')
    assert_equal ['0.1.0.2', %w[r1c1--r1c2 r1c2--r2c2], mine.size], out.values_at(:router_id, :links, :lsas)
    refute_includes links_to('0.1.0.1'), '0.1.0.2'
    refute_includes links_to('0.2.0.2'), '0.1.0.2'
    assert_equal %w[0.1.0.1 0.2.0.2], links_to('0.1.0.2'), 'its own still has both'
    @sim.refresh_all
    @sim.link_down('r1c1--r2c1')
    @sim.link_up('r1c1--r2c1')
    assert_equal before, mine.to_h { [_1.key, seq(_1)] }, 'never sent again'
    @sim.ls_db.ls_refresh_time = -1
    refute(@sim.ls_db.refresh.any? { _1.advertising_router.to_ip == '0.1.0.2' }, 'never refreshed')

    assert_equal({ stopped: :stale_lsa }, @sim.behave_stop)
    assert_includes links_to('0.1.0.1'), '0.1.0.2'
    assert_includes links_to('0.2.0.2'), '0.1.0.2'
    assert(mine.all? { seq(_1) > before[_1.key] }, 'each sent again')
  end

  def test_a_stale_router_s_links_and_lsas_are_refused
    @sim.behave(:stale_lsa, router: '0.1.0.2')
    [-> { @sim.link_down('r1c1--r1c2') }, -> { @sim.link_up('r1c2--r2c2') }, -> { @sim.set_metric('r1c1--r1c2', 5) },
     -> { @sim.flap('r1c2--r2c2') }, -> { @sim.lsa_refresh('router', '0.1.0.2', '0.1.0.2') },
     -> { @sim.lsa_flush('area', '4.0.0.0', '0.1.0.2') }].each do |f|
      assert_raise_message(/stale \(behaviour stale_lsa\); stop it first/) { f.call }
    end
    assert_raise_message(/behaviour stale_lsa holds LSAs/) { @sim.flush_all }
  end

  # RFC 2328 14: the router under test flushes the stale LSA at MaxAge.
  # The simulator takes the flush, where it would otherwise go past it
  # with a newer instance (13.4), and behave_stop sends it again.
  def test_a_stale_lsa_aged_out_is_let_go
    @sim.behave(:stale_lsa, router: 'r1c2')
    ours = router('0.1.0.2')
    s = seq(ours)
    aged = Lsa.factory(ours.encode)
    aged.maxage
    @sim.ls_db.recv_link_state_update([aged])
    assert_nil router('0.1.0.2'), 'let go'
    @sim.behave_stop
    assert_equal s + 1, seq(router('0.1.0.2'))
    refute router('0.1.0.2').maxaged?
    # Not stale, the simulator goes past a flush of its own LSA.
    aged = Lsa.factory(router('0.1.0.2').encode)
    aged.maxage
    @sim.ls_db.recv_link_state_update([aged])
    assert_equal s + 2, seq(router('0.1.0.2'))
  end

  # ---- srgb_change

  # RFC 8665 section 3.2: the SID/Label Range moves; the index stays.
  def test_srgb_change
    s = seq(@sim.ls_db.lookup(:area, '4.0.0.0', '0.2.0.2'))
    out = @sim.behave(:srgb_change, router: 'r2c2')
    assert_equal({ from: { start: 16_000, size: 8000 }, to: { start: 116_000, size: 8000 } }, out[:srgb])
    assert_equal 116_000, out[:params][:start]
    assert_equal [[116_000, 8000]], ri_srgb('0.2.0.2')
    assert_equal s + 1, seq(@sim.ls_db.lookup(:area, '4.0.0.0', '0.2.0.2'))
    assert_equal [[16_000, 8000]], ri_srgb('0.1.0.1'), 'the others as they were'
    @sim.behave_stop
    assert_equal [[16_000, 8000]], ri_srgb('0.2.0.2')
    assert_equal s + 2, seq(@sim.ls_db.lookup(:area, '4.0.0.0', '0.2.0.2'))
  end

  def test_srgb_change_of_the_simulator_s_own_router
    out = @sim.behave(:srgb_change, router: 'sim', start: 30_000)
    assert_equal '1.1.1.1', out[:router_id]
    assert_equal [[30_000, 8000]], ri_srgb('1.1.1.1')
  end

  def test_srgb_change_needs_sr
    sim = Simulator.new(Topology.from_hash('grid' => { 'columns' => 2, 'rows' => 1 }), transport: CaptureTransport.new)
    assert_raise_message(/needs a topology with segment_routing/) { sim.behave(:srgb_change, router: 'r1c1') }
  ensure
    sim&.stop
  end

  # ---- flap

  # RFC 2328 10.2, 10.3: hellos stop, so the router's InactivityTimer
  # fires; then they come back.
  def test_flap
    @sim.start
    out = @sim.behave(:flap, count: 2, down: 0.2, up: 0.1)
    assert_equal 0.5, out[:ends_in]
    seen = []
    Timeout.timeout(5) do
      until @sim.behaviour.nil?
        seen << @sim.running?
        sleep 0.01
      end
    end
    assert @sim.running?
    assert_include seen, false
    texts = @sim.events.map(&:text)
    assert_equal ['flap 1 of 2: hellos stopped for 0.2 s', 'flap 1 of 2: hellos sent again',
                  'flap 2 of 2: hellos stopped for 0.2 s', 'flap 2 of 2: hellos sent again', 'behaviour flap ended'],
                 texts.grep(/\Aflap \d|flap ended/)
  end

  # down and up from the simulator's intervals, and behave_stop sends
  # hellos again at once.
  def test_flap_defaults_and_stop
    @sim.start
    out = @sim.behave(:flap, count: 1)
    assert_equal [1, 50.0, 40.0], out[:params].values_at(:count, :down, :up), 'hello 10 s, dead 40 s'
    Timeout.timeout(5) { sleep 0.01 while @sim.running? }
    @sim.behave_stop
    assert @sim.running?
    assert_nil @sim.behaviour
  end
end
