# frozen_string_literal: true

require 'test/unit'
require_relative '../support/ti_lfa_flex_lab'

# TI-LFA per algorithm on real routers (docs/design/ti-lfa-flex-algo.md,
# step 8b), in network namespaces (test/support/ti_lfa_flex_lab.rb), the
# core at every system.
#
# The catalog: each ti_lfa_fa_* entry of Fault::FLEX_ALGO_TOPOLOGIES. S's
# backups of D's label routes, for FLEX_ALGO and for algorithm 0, as S
# computed them from the LSAs its neighbors flooded, are held to the
# entry, as the unit tests hold them on the fake clock.
#
# The packets at the PLR: S's SPF held 30 s (RFC 8405's delays, the core
# runner's spf option), so SPF cannot move a route during the test. S's
# link to F loses carrier; S's link watch takes the interface out, and
# its FIB installs the repair of FLEX_ALGO's label route. An ICMP echo
# request under that label, sent into S, reaches D, and B, the repair's
# first hop, receives it with the repair's stack.
#
# Root, iproute2, and the MPLS modules (mpls_router, mpls_iptunnel). Runs
# only with OSPFV2_FRR=1, as the other namespace tests; FRR has no
# flex-algo in ospfd, so no FRR here (ti-lfa-flex-algo.md, "FRR").
class TestTiLfaFlexAlgo < Test::Unit::TestCase
  K = OSPFv2::Fault::FLEX_ALGO
  ENTRIES = OSPFv2::Fault.flex_algo_topologies.select { _1[:name].start_with?('ti_lfa_fa_') }.map { _1[:name] }

  def setup
    ok, why = FrrLab.available?
    unless ok && File.read('/proc/modules').include?('mpls_iptunnel')
      why ||= 'needs the MPLS modules: sudo modprobe mpls_router mpls_iptunnel'
      flunk "namespace tests asked for and cannot run: #{why}" if ENV['OSPFV2_FRR'] == '1'
      omit why
    end
  end

  def teardown
    @lab&.stop
  end

  def prefix = "tf#{Process.pid % 1000}"

  ENTRIES.each do |name|
    define_method(:"test_core_#{name}") do
      @lab = TiLfaFlexLab.new(prefix, name).start
      got = @lab.settled_repair
      assert_equal @lab.expected, got, OSPFv2::Fault.flex_algo_topology(name)[:description]
    end
  end

  # ti_lfa_fa_constraint: 128's repair goes by B, D's 128 SID in B's
  # SRGB; algorithm 0's by A.
  ENTRY = :ti_lfa_fa_constraint
  ECHOS = 5

  def test_the_packets_at_the_plr_while_spf_waits
    @lab = TiLfaFlexLab.new(prefix, ENTRY, sender: true, hold_spf: true).start
    assert_equal @lab.expected, @lab.settled_repair(300)
    repair = @lab.expected[:flex]
    assert_equal 'B', repair[:via]
    label = @lab.flex_in_label
    assert_equal @lab.srgb('S') + 100 + @lab.number('D'), label, "D's 128 SID in S's SRGB"
    assert @lab.wait_for(30) { @lab.kernel_label_route('S', label).include?('dev toF') },
           "S's kernel: 128's label route out to F: #{@lab.kernel_label_route('S', label).inspect}"
    runs = @lab.state('S')['spf'].last['n']

    @lab.far_end_down('S', 'F')
    to_b = @lab.interfaces('S').find { _1.peer == 'B' }
    b_addr = @lab.interfaces('B').find { _1.peer == 'S' }.address.split('/').first
    taken = @lab.wait_for(5) { @lab.kernel_label_route('S', label).include?('dev toB') }
    assert taken, "the repair taken: #{@lab.kernel_label_route('S', label).inspect}"
    assert_equal "#{label} as to #{repair[:labels].join('/')} via inet #{b_addr} dev #{to_b.name}",
                 @lab.kernel_label_route('S', label), "S's kernel: the repair's next hop and stack"
    # S writes its state once a second: wait for one from after the
    # failure, which has toF gone.
    assert @lab.wait_for(5) { !@lab.state('S')['stats'].key?('toF') }, "S's state after the failure"
    st = @lab.state('S')
    assert_equal [true, runs], [st['spf_pending'], st['spf'].last['n']], "SPF waits, and has not run: #{st['spf'].inspect}"

    before = @lab.in_echos('D')
    frames = (1..ECHOS).map { @lab.echo_frame(label, _1) }
    at_b = @lab.capture(@lab.ns('B'), 'toS') { @lab.send_from_sender(frames) }
    seen = at_b.filter_map { TiLfaFlexLab.read_labelled(*_1) }.select { _1[:protocol] == 1 }
    assert_equal [{ labels: repair[:labels], protocol: 1, destination: @lab.router_id('D') }] * ECHOS, seen,
                 "at B, each echo with 128's repair stack"
    assert @lab.wait_for(5) { @lab.in_echos('D') - before >= ECHOS }, "D took in #{@lab.in_echos('D') - before} echos"
    # A state S took after D was seen to have the echoes, so an SPF run
    # while they went is seen.
    delivered = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    st = @lab.state_after('S', delivered)
    assert_equal [true, runs], [st['spf_pending'], st['spf'].last['n']], 'SPF still waits: the repair, not SPF, carried them'
  end
end
