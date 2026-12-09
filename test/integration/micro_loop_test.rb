# frozen_string_literal: true

require 'test/unit'
require 'json'
require_relative '../support/micro_loop_lab'

# The micro-loop of RFC 5286 section 4.1, on real routers
# (docs/design/ti-lfa-hold.md, step 9a): RFC 5286 Figure 5 in network
# namespaces (test/support/micro_loop_lab.rb), a probe every 10 ms from a
# host behind N2 to D, and S's link to E losing carrier.
#
# S takes its repair through N2, then its SPF installs the plain route
# through N2, which has not converged and sends D's traffic back to S.
# With step 9b's hold (S_HOLD at S), S keeps the repair past N2's
# convergence, and no probe loops.
#
# Two runs, as the design asks:
# - with N2 held (N2_DELAY, RFC 8405's initial delay at N2), the loop
#   repeats: proved, packet by packet. The regression case (question 7);
# - natural convergence: recorded, not required (question 1). Each run
#   prints its numbers, so CI's log carries them.
#
# N2 is ospfd's core, or FRR (test_frr_n2_), the slow neighbor of
# another vendor (the design's "FRR"). Root, iproute2, the MPLS modules,
# and FRR for FRR's half. Runs only with OSPFV2_FRR=1, as the other
# namespace tests.
class TestMicroLoop < Test::Unit::TestCase
  N2_DELAY = 2.0
  # S's hold: past N2's 2 s, with a second to spare.
  S_HOLD = 3.0

  def setup
    ok, why = FrrLab.available?
    unless ok && File.read('/proc/modules').include?('mpls_iptunnel')
      why ||= 'needs the MPLS modules: sudo modprobe mpls_router mpls_iptunnel'
      flunk "FRR interop asked for and cannot run: #{why}" if ENV['OSPFV2_FRR'] == '1'
      omit why
    end
  end

  def teardown
    @lab&.stop
  end

  def measure(frr: [], n2_delay: nil, s_hold: nil)
    @lab = MicroLoopLab.new("ml#{Process.pid % 1000}", frr: frr, n2_delay: n2_delay, s_hold: s_hold).start
    # With a hold, the flow runs past its end.
    run = @lab.run(count: s_hold ? 800 : 600)
    summary = run.summary
    puts "\n#{name}: #{JSON.generate(summary)}"
    [run, summary]
  end

  # What every run must show: the flow reached D before the failure, S
  # took the repair and then its SPF's route, N2 converged, and the flow
  # reached D again by the end.
  def assert_converged(run, s)
    assert_equal 0, s[:lost_before_failure], 'the flow reached D before the failure'
    assert s[:repair_ms], "S's kernel takes the repair: #{s[:s_changes].inspect}"
    assert s[:s_spf_ms], "S's kernel takes its SPF's route through N2: #{s[:s_changes].inspect}"
    assert_operator s[:repair_ms], :<, s[:s_spf_ms], 'the repair first'
    assert_not_empty run.s_spf_runs, "S's SPF ran after the failure"
    assert s[:n2_converged_ms], "N2 converged: #{s[:n2_changes].inspect}"
    tail = run.sent.keys.max(20)
    assert_empty tail - run.reached, 'the last probes reach D'
  end

  # The loop, proved as the design asks: N2 still through S after S's
  # route changed, and probes that crossed S-N2 both ways, TTL falling.
  def assert_loop(run, s)
    assert_converged(run, s)
    assert s[:n2_through_s_after_s_spf], "N2 still sends D through S after S's SPF route: #{s[:n2_changes].inspect}"
    assert_operator s[:looped], :>, 0, 'a probe crossed S-N2 both ways'
    assert_operator s[:example][:ttls_at_s].first, :>, s[:example][:ttls_at_n2].first
    assert_operator s[:example][:ttls_at_n2].first, :>, s[:example][:ttls_at_s][1]
    assert run.loop_proven?
  end

  # The hold, as the design asks (step 9b): S kept the repair for its
  # delay after its SPF run, no probe crossed S-N2 both ways, and none
  # was lost once S had its repair: no more loss than the repair alone.
  # With N2 held (+slow+), the order that makes the loop is required too:
  # S's SPF ran while N2 still sent D through S, and S kept the repair
  # until N2 converged. Without it, N2 may converge before S's SPF runs
  # (FRR at 15 ms, S at 54 ms, in CI), so either order passes.
  def assert_held(run, s, slow:)
    assert_converged(run, s)
    spf = run.s_spf_runs.first.first
    assert_operator s[:s_spf_ms], :>=, spf + (S_HOLD * 1000) - 100, "S held the repair #{S_HOLD} s after its SPF run"
    if slow
      assert_operator spf, :<, s[:n2_converged_ms], "S's SPF ran before N2 converged"
      assert_operator s[:s_spf_ms], :>, s[:n2_converged_ms], 'S kept the repair until after N2 converged'
    end
    assert_equal 0, s[:looped], 'no probe crossed S-N2 both ways'
    late = run.lost.select { |n| (run.sent[n] - run.failed_at) * 1000 > s[:repair_ms] + (MicroLoopLab::INTERVAL * 1000) }
    assert_empty late, 'no probe lost once S had its repair'
  end

  def test_core_hold_with_n2_held
    assert_held(*measure(n2_delay: N2_DELAY, s_hold: S_HOLD), slow: true)
  end

  def test_core_hold_natural
    assert_held(*measure(s_hold: S_HOLD), slow: false)
  end

  def test_frr_n2_hold_with_n2_held
    assert_held(*measure(frr: ['N2'], n2_delay: N2_DELAY, s_hold: S_HOLD), slow: true)
  end

  def test_frr_n2_hold_natural
    assert_held(*measure(frr: ['N2'], s_hold: S_HOLD), slow: false)
  end

  def test_core_micro_loop_with_n2_held
    assert_loop(*measure(n2_delay: N2_DELAY))
  end

  def test_core_micro_loop_natural
    assert_converged(*measure)
  end

  def test_frr_n2_micro_loop_with_n2_held
    assert_loop(*measure(frr: ['N2'], n2_delay: N2_DELAY))
  end

  def test_frr_n2_micro_loop_natural
    assert_converged(*measure(frr: ['N2']))
  end
end
