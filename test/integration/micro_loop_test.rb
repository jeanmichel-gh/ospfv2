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
# ospfd has no hold yet (step 9b), so this is what step 9b must remove.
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

  def measure(frr: [], n2_delay: nil)
    @lab = MicroLoopLab.new("ml#{Process.pid % 1000}", frr: frr, n2_delay: n2_delay).start
    run = @lab.run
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
