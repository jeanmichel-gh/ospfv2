# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fib'
require 'support/core_lab'

# Holding the repair after SPF, docs/design/ti-lfa-hold.md, Part A (step
# 9b), on the fake clock. RFC 5286 Figure 5, as the catalog has it
# (ti_lfa_rfc5286_figure_5):
#
#        S --1-- E --1-- D        S protects its link to E. After the
#        |  \            |        failure S's new primary for D is N2,
#        1   10          10       which sent D's traffic through S
#        |     \         |        before: not loop-free. The repair is
#        N2     N1 -10- D         N2's Adj-SID to D, out to N2.
#        |               |
#        +------10-------+
#
# S 1.1.1.1, E 2.2.2.2, D 3.3.3.3, N2 4.4.4.4, N1 5.5.5.5, each with
# its number as its index and 16000 plus 1000 times it as its SRGB.
# S's SPF waits 0.5 s, so both ends' detections fall in one window.
class TestTiLfaHold < Test::Unit::TestCase
  include OSPFv2
  A = ->(s) { Core::Addr.to_i(s) }
  P2P = { type: :p2p }.freeze
  D = '3.3.3.3/32'
  DELAY = 2.0
  # Flexible algorithm 128 on the IGP metric, no constraints, D's FAD.
  K = 128
  FAD = { metric_type: 0, priority: 100, exclude_any: [], include_any: [], include_all: [], exclude_srlg: [] }.freeze

  # +n2_d+: N2's cost to D. +parallel+: a second S-N2 link. +x+: X,
  # 6.6.6.6, on two links from S, with [its cost from S, its cost to D].
  # +hold+: the delay. +no_adj_sid+: S has no Adj-SID to N2, so no
  # extended link LSA of S's goes when an S-N2 adjacency does.
  def build(n2_d: 10, parallel: false, x: nil, hold: DELAY, flex: false, no_adj_sid: false)
    @lab = CoreLab.new
    rids = { 'S' => '1.1.1.1', 'E' => '2.2.2.2', 'D' => '3.3.3.3', 'N2' => '4.4.4.4', 'N1' => '5.5.5.5', 'X' => '6.6.6.6' }
    links = [%w[S E 1], %w[E D 1], %w[S N2 1], %w[S N1 10], %w[N1 D 10], ['N2', 'D', n2_d.to_s]]
    links << %w[S N2 1] if parallel
    links += [['S', 'X', x[0].to_s], ['S', 'X', x[0].to_s], ['X', 'D', x[1].to_s]] if x
    names = links.flat_map { _1.first(2) }.uniq
    ifs = names.to_h { [_1, []] }
    @ifname = {}
    links.each_with_index do |(a, b, cost), i|
      hub = @lab.segment
      [[a, b, 1], [b, a, 2]].each do |me, other, host|
        ifs[me] << [hub, "10.0.#{i}.#{host}/30", P2P.merge(cost: Integer(cost))]
        (@ifname[[me, other]] ||= []) << "eth#{ifs[me].size - 1}"
      end
    end
    @r = names.to_h do |n|
      spf = n == 'S' ? { initial: 0.5, short: 0.5 } : {}
      [n, @lab.router(rids[n], *ifs[n], [:passive, "#{rids[n]}/32"], spf: spf)]
    end
    # Each router's number, as the catalog's: its index, and its SRGB at
    # 16000 plus 1000 times it.
    @r.each do |name, r|
      i = rids.keys.index(name) + 1
      r.opaque = true
      sr = { srgb: [16_000 + (1000 * i), 1_000], srlb: [15_000, 1_000], index: i }
      sr[:flex_algo] = { K => { participate: true, index: 100 + i, definition: name == 'D' ? FAD : nil } } if flex
      sr[:no_adj_sid] = @ifname[%w[S N2]] if no_adj_sid && name == 'S'
      r.segment_routing = sr
    end
    @s = @r['S']
    @kernel = Fib::Memory.new
    @fib = Fib::Manager.new(loop: @lab.loop, backend: @kernel, reconcile: 3600)
    @fib.backups_on = true
    @fib.attach(@s)
    @s.ti_lfa = { interfaces: { @ifname[%w[S E]].first => :link }, maximum_labels: 30, hold: hold }
    @lab.start
    assert @lab.converge(@r.values, adjacent: links.map { [@r[_1[0]], @r[_1[1]]] }), @lab.log.last(20).join("\n")
    assert @lab.run_until(60) { @s.ti_lfa_backups&.routes&.[](D).is_a?(Core::TiLfa::Backups::Backup) }
    assert @lab.run_until(60) { @s.ti_lfa_backups.flex[[K, D]].is_a?(Core::TiLfa::Backups::Backup) } if flex
    # RFC 8405's holddown and MinLSInterval behind us: the failure finds
    # SPF quiet and our router-LSA free to go at once.
    @lab.advance(11)
  end

  # The adjacency of +a+ to +b+ on their +n+th link goes, as BFD would
  # say: the link drops every packet and +a+ kills the neighbor.
  def fail(a, b, n = 0)
    ifname = @ifname[[a, b]][n]
    nbr = @r[a].interfaces[ifname].neighbors.each_value.first
    @r[a].interfaces[ifname].transport.hub.drop_if { true }
    @lab.loop.call { nbr.kill(Core::Bfd::EVENT) }
  end

  def both(a, b, n = 0)
    fail(a, b, n)
    fail(b, a, n)
  end

  # Next hops as [interface, gateway, labels]: the kernel keeps one label
  # as itself.
  def hops(list) = list&.map { |i, g, l| [i, g, Array(l)] }
  def kernel(prefix = D) = hops(@kernel.dump.find { _1.dest_s == prefix && _1.metric == @fib.metric }&.next_hops)
  def in_label(prefix = D) = @s.sr_labels.in_labels[prefix]
  def label_route(prefix = D) = hops(@kernel.labels[in_label(prefix)]&.next_hops)
  def via(a, b, n = 0) = [@ifname[[a, b]][n], A[peer_address(a, b, n)]]

  def peer_address(a, b, n)
    nbr = @r[a].interfaces[@ifname[[a, b]][n]].neighbors.each_value.first
    Core::Addr.to_s(nbr.address)
  end

  def spf_runs = @s.spf.runs
  def events = @s.events.select { _1.kind == :ti_lfa && _1.data[:repair] }.map { _1.data[:repair] }

  # The last event that started or ended a hold.
  def hold_event = events.select { _1[:held] || _1[:reason] }.last

  # SPF has run since +n+ and the routes moved.
  def after_spf(n) = @lab.run_until(6) { spf_runs > n && !@s.spf.pending? }

  def repair_hops
    b = @s.ti_lfa_backups.routes[D]
    [[b.interface, b.gateway, b.labels]]
  end

  # ---- the hold ----

  def test_the_hold_keeps_the_repair_until_its_delay
    build
    repair = repair_hops
    assert_equal 'N2', repair_first_hop
    n = spf_runs
    both('S', 'E')
    assert @lab.run_until(0.5) { kernel == repair }, kernel.inspect
    assert after_spf(n)
    assert_equal [@ifname[%w[S N2]].first], @s.routes[[A['3.3.3.3'], 32]].next_hops.map(&:interface),
                 'the routing table takes SPF\'s route at once (question 6)'
    h = @s.ti_lfa_hold
    assert h&.holding?, 'held'
    assert_equal :started, @s.hold_decision
    assert_includes h.routes.keys, D
    assert_equal repair, kernel, 'the FIB keeps the repair'
    assert_equal repair, label_route, 'and the label route'
    held = events.find { _1[:held] }
    assert_equal [true, 0], held.values_at(:held, :algorithm)
    assert_operator held[:routes], :>=, 1
    @lab.advance(DELAY - 0.6)
    assert_equal repair, kernel, 'still held'
    assert @lab.run_until(1) { @s.ti_lfa_hold.nil? }
    out = via('S', 'N2')
    assert_equal [[*out, [20_003]]], kernel, "the staged primary: D's index in N2's SRGB"
    assert_equal [[*out, [20_003]]], label_route
    assert_equal({ ended: true, reason: 'delay', routes: held[:routes], algorithm: 0 }, hold_event)
  end

  def repair_first_hop
    b = @s.ti_lfa_backups.routes[D]
    @r.find { |_, r| r.router_id == b.repair.first_hop[1] }&.first
  end

  # Without the statement, SPF's route goes in at once: the micro-loop
  # 9a measured.
  def test_off_unless_configured
    build(hold: nil)
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    assert_nil @s.ti_lfa_hold
    assert_nil @s.hold_decision
    assert_equal [[*via('S', 'N2'), [20_003]]], kernel
  end

  # ---- the correlation ----

  # E's router-LSA, without its link to S, arrives before S's own
  # detection, in the same SPF window: one failure, held.
  def test_the_far_end_first
    build
    n = spf_runs
    fail('E', 'S')
    @lab.advance(0.1)
    fail('S', 'E')
    assert after_spf(n)
    assert @s.ti_lfa_hold&.holding?
  end

  # The far end's LSA after SPF ran: part of the failure, the hold goes on.
  def test_the_far_end_after
    build
    n = spf_runs
    fail('S', 'E')
    assert after_spf(n)
    assert @s.ti_lfa_hold&.holding?
    fail('E', 'S')
    @lab.advance(1)
    assert @s.ti_lfa_hold&.holding?, events.inspect
  end

  # Two local failures in one SPF window: not one failure, no hold.
  def test_two_failures_in_one_window
    build
    n = spf_runs
    both('S', 'E')
    both('S', 'N1')
    assert after_spf(n)
    assert_nil @s.ti_lfa_hold
    assert_equal :no_local_failure, @s.hold_decision
  end

  # A remote change in the window: not only the failure, no hold.
  def test_an_unrelated_change_in_the_window
    build
    n = spf_runs
    both('S', 'E')
    @lab.loop.call { @r['N1'].add_interface(name: 'lo9', address: '9.9.9.9/32', passive: true) }
    assert after_spf(n)
    assert_nil @s.ti_lfa_hold
    assert_equal :other_changes, @s.hold_decision
  end

  # ---- which routes ----

  # N2 at 2 from D was loop-free before (2 < 1 + 2): installed at once.
  def test_a_loop_free_new_primary_is_not_held
    build(n2_d: 2)
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    refute @s.ti_lfa_hold&.routes&.key?(D), 'D: N2 is loop-free'
    assert_include %i[started no_route_to_hold], @s.hold_decision
    assert_equal [@ifname[%w[S N2]].first], kernel.map(&:first)
  end

  # ---- the ends ----

  # Another LSA changes: the hold ends, its staged primaries dropped; D
  # stays on its repair until the next SPF run, whose route goes in.
  def test_another_change_ends_it
    build
    repair = repair_hops
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    m = spf_runs
    @lab.loop.call { @r['N1'].add_interface(name: 'lo9', address: '9.9.9.9/32', passive: true) }
    assert @lab.run_until(0.5) { @s.ti_lfa_hold&.state == :ended }
    assert_equal 'change', hold_event[:reason]
    assert_equal repair, kernel, 'not the staged primary: the repair, until SPF'
    assert after_spf(m)
    assert_nil @s.ti_lfa_hold, 'not held again'
    assert_equal [[*via('S', 'N2'), [20_003]]], kernel
  end

  def test_a_commit_ends_it
    build
    repair = repair_hops
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    @lab.loop.call { @s.ti_lfa = @s.ti_lfa.merge(hold: 3.0) }
    assert_equal 'config', hold_event[:reason]
    assert_equal :ended, @s.ti_lfa_hold.state
    @lab.advance(0.1)
    assert_equal repair, kernel
  end

  # The repair goes out one of two links to N2, and that link fails.
  # N2 is up on the other, and still sends D's traffic through S: not a
  # safe fallback. D's IP and label routes are withdrawn until S's next
  # SPF run.
  def test_the_repair_fails_n2_alive
    build(parallel: true)
    b = @s.ti_lfa_backups.routes[D]
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    assert @s.ti_lfa_hold&.holding?
    link = @ifname[%w[S N2]].index(b.interface)
    m = spf_runs
    both('S', 'N2', link)
    assert @lab.run_until(0.5) { kernel.nil? }, kernel.inspect
    assert_nil label_route, 'the label route too'
    assert_equal 1, @s.neighbors.count { _1.router_id == A['4.4.4.4'] && _1.full? }, 'N2 is up'
    assert after_spf(m)
    refute_nil kernel, "the next SPF run's routes go in"
  end

  # The same, the repair failing 0.2 s before the delay ends, seen by S
  # alone: no LSA says it yet (S's router-LSA waits for MinLSInterval,
  # and S has no Adj-SID to N2 to flush), so the hold goes on, and its
  # delay ends while SPF still waits. D stays withdrawn: its staged
  # primary is N2, not loop-free, on the other S-N2 link. Only the next
  # SPF run puts routes back (the owner's review of #131, P1).
  def test_the_repair_fails_then_the_delay_ends_before_spf
    build(parallel: true, no_adj_sid: true)
    b = @s.ti_lfa_backups.routes[D]
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    h = @s.ti_lfa_hold
    assert h&.holding?
    @lab.advance(h.until - @lab.loop.clock.now - 0.2)
    assert h.holding?
    link = @ifname[%w[S N2]].index(b.interface)
    m = spf_runs
    fail('S', 'N2', link)
    @lab.advance(0.1)
    assert h.holding?, 'no LSA has said it yet'
    assert_nil kernel, 'withdrawn'
    @lab.advance(0.2)
    assert_equal :delay, h.reason, 'the delay is over'
    assert_equal m, spf_runs, 'SPF has not run'
    assert_nil kernel, 'still withdrawn, not the staged primary through N2'
    assert_nil label_route, 'the label route too'
    assert after_spf(m)
    refute_nil kernel, "the next SPF run's routes go in"
  end

  # X on two links from S, each at 9, and at 2 from D. D's new primary
  # is three equal-cost next hops: N2, which is not loop-free, and X twice,
  # which is: 2 < 9 + 2. So D is held, with X's two links as safe
  # fallbacks. X being loop-free and on the new path, the repair goes to
  # X on one link, with no label.
  def x_case
    build(x: [9, 2])
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    h = @s.ti_lfa_hold
    assert h&.holding?
    x = @ifname[%w[S X]]
    assert_equal x.sort, h.fallbacks[D].map(&:interface).sort
    assert_includes x, h.routes[D].interface, 'the repair goes to X'
    h
  end

  # A second failure at S (S-N1) ends the hold; then the repair's link to
  # X fails. Every change since SPF removed links at S, so the proof
  # holds: D takes X's other link.
  def test_the_repair_fails_a_fallback_after_a_failure_at_s
    h = x_case
    link = @ifname[%w[S X]].index(h.routes[D].interface)
    both('S', 'N1')
    @lab.advance(0.5)
    assert_equal 'failure', hold_event[:reason]
    assert @s.ti_lfa_hold.proof
    both('S', 'X', link)
    other = @ifname[%w[S X]][1 - link]
    assert @lab.run_until(0.5) { kernel&.map(&:first) == [other] }, kernel.inspect
  end

  # The same, but X's link to D goes to 50 first: X now reaches D through
  # S, though X stays up. A change not at S voids the proof: when the
  # repair's link fails, D is withdrawn, not sent to X.
  def test_the_fallback_stays_up_its_path_changes
    h = x_case
    link = @ifname[%w[S X]].index(h.routes[D].interface)
    x = @r['X']
    @lab.loop.call { x.interfaces[@ifname[%w[X D]].first].cost = 50 }
    assert @lab.run_until(2) { @s.ti_lfa_hold&.state == :ended }, @s.ti_lfa_hold.inspect
    refute @s.ti_lfa_hold.proof
    both('S', 'X', link)
    assert @lab.run_until(0.5) { kernel.nil? }, kernel.inspect
  end

  # ---- a flexible algorithm ----

  # 128's label route for D is held as algorithm 0's IP route is.
  def test_algorithm_128_is_held
    build(flex: true)
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    h = @s.ti_lfa_hold
    assert_includes h.flex.keys, [K, D]
    assert_operator h.counts[K], :>=, 1
    label = @s.sr_labels.flex_sids[[K, D]][:in_label]
    b = h.flex[[K, D]]
    assert_equal [[b.interface, b.gateway, b.labels]], hops(@kernel.labels[label]&.next_hops), "128's repair"
    assert @lab.run_until(3) { @s.ti_lfa_hold.nil? }
    assert_equal [@ifname[%w[S N2]].first], @kernel.labels[label].next_hops.map(&:first), "128's new tree"
  end

  # D's FAD changes during the hold. Rule 5 drops 128's held repair
  # (docs/design/ti-lfa-flex-algo.md): its label route is withdrawn, first,
  # though the repair's link is up and the fallbacks' proof is kept here.
  def test_rule_5_withdraws_a_held_label_route
    build(flex: true)
    n = spf_runs
    both('S', 'E')
    assert after_spf(n)
    label = @s.sr_labels.flex_sids[[K, D]][:in_label]
    d = @r['D']
    fad = FAD.merge(priority: 101)
    @lab.loop.call { d.segment_routing = d.segment_routing.merge(flex_algo: { K => d.segment_routing[:flex_algo][K].merge(definition: fad) }) }
    assert @lab.run_until(1) { @s.ti_lfa_hold&.state == :ended }
    @s.ti_lfa_hold.proof = true
    @lab.loop.call { @s.compute_labels }
    assert_include @s.ti_lfa_backups.withdrawn, label
    assert_nil @kernel.labels[label], 'withdrawn until SPF'
    refute @s.ti_lfa_backups.flex_repairs.key?([K, D])
  end
end
