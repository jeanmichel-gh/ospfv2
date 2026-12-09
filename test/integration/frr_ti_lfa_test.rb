# frozen_string_literal: true

require 'test/unit'
require_relative '../support/ti_lfa_lab'

# TI-LFA's catalog (Fault::TI_LFA_TOPOLOGIES) on real routers, in network
# namespaces (test/support/ti_lfa_lab.rb; docs/design/ti-lfa.md, step 5):
# the core at every system, the PLR with TI-LFA on its interface to the
# failure. Each repair is read back as the routers forward it, from the
# first hop: a label in a router's SRGB is a Node-SID, any other that
# router's Adj-SID.
#
# The core is held to RFC 9855, as the entry expects: its segments, then
# the destination's Prefix-SID in Q's SRGB unless Q is the destination
# (7.1 rule 2).
#
# Two entries stay out of the core's half: ti_lfa_one_way, since two
# real routers report a link both ways or neither; ti_lfa_two_adj_sids,
# since the core sends one Adj-SID per adjacency. FRR, which sends two,
# runs it as B (step 5b).
#
# FRR (step 5b) is the PLR where the PLR's links are point-to-point, and
# B, a bystander, in two entries. It is held to what FRR 10.5.1 did here,
# recorded below, so a change in FRR shows; on another version its half
# is omitted.
#
# Runs only as root with OSPFV2_FRR=1.
class TestFrrTiLfa < Test::Unit::TestCase
  ON_REAL_ROUTERS = OSPFv2::Fault.ti_lfa_names - %i[ti_lfa_one_way ti_lfa_two_adj_sids]

  # What the core shows for an entry: the RFC's repair with 7.1's last
  # label; ECMP; or why not. Under node protection a repair too deep
  # falls back to the link's (core/ti_lfa/backups.rb): for ti_lfa_too_deep,
  # A0, whose own way to D avoids the link S-F.
  def self.core_expects(entry)
    e = entry[:expect]
    return { first_hop: 'A0', case: :neighbor, segments: [[:node, 'D']], fallback: true } if e[:unprotected] == :too_deep
    return { unprotected: e[:unprotected] } if e[:unprotected]
    return { ecmp: true } if e[:ecmp]

    last = e[:q] == entry[:destination] ? [] : [[:node, entry[:destination]]]
    out = { first_hop: e[:first_hop], case: e[:case], segments: e[:segments] + last }
    e[:link] ? out.merge(link: e[:link]) : out
  end

  # --- FRR (step 5b) ---

  FRR_VERSION = '10.5.1'

  # FRR as the PLR, on the entries where every link of the PLR is
  # point-to-point: FRR 10.7.1 crashed on a broadcast one (ti-lfa.md, "FRR
  # 10.7.1, measured").
  FRR_PLR = ON_REAL_ROUTERS.select do |name|
    plr = OSPFv2::Fault.ti_lfa_topology(name)[:plr]
    (OSPFv2::Fault.ti_lfa_topology(name)[:topology][:lans] || {}).none? { |_, l| l[:members].any? { _1.first == plr } }
  end

  # What FRR 10.5.1 did as the PLR, read as segments, measured 2026-12-07
  # on ospflab. Not one stack forwards as RFC 9855's would. Where FRR has a
  # backup, its first label is the PLR's own Adj-SID toward the first hop,
  # from the PLR's SRLB, or P's index in P's own SRGB, or the destination's
  # in its own, none of which the first hop knows; its last is the
  # destination's index in the failed neighbor's SRGB. An unknown label is
  # recorded by whose it is (TiLfaLab#whose), since FRR hands out its SRLB
  # in no fixed order. FRR gives no backup on ti_lfa_p_and_q_adjacent,
  # nor on ti_lfa_rfc5286_figure_5, the same case (measured 2026-12-09),
  # where the RFC has one, and gives one on ti_lfa_ecmp, where another
  # primary next hop is left. Its ospfd aborts on five entries, each in its
  # TI-LFA code, and nothing restarts it here: Figure 1 and 2 (signal 11,
  # ospf_ti_lfa_generate_p_spaces), ti_lfa_too_deep ("assertion
  # (pc_p_node) failed"), ti_lfa_parallel_links (listgetdata's assertion),
  # and ti_lfa_lan_adj_sid, where the PLR's own links are point-to-point
  # and a network elsewhere is enough (ospf_nexthop_calculation's
  # "assertion (l != NULL) failed").
  def self.dropped(*whose) = whose.map { [:unknown, _1] }
  FRR = {
    ti_lfa_neighbor: { first_hop: 'N', segments: dropped([:adj, 'S', 'N'], [:index, 'F', 'D']) },
    ti_lfa_pq_node: { first_hop: 'A', segments: dropped([:index, 'B', 'B'], [:index, 'F', 'D']) },
    ti_lfa_p_and_q_adjacent: { none: true },
    ti_lfa_figure_1: { crashed: true },
    ti_lfa_figure_2: { crashed: true },
    ti_lfa_no_path: { none: true },
    ti_lfa_ecmp: { first_hop: 'A', segments: dropped([:adj, 'S', 'A'], [:index, 'F', 'D']) },
    ti_lfa_overload: { first_hop: 'A', segments: dropped([:index, 'B', 'B'], [:index, 'F', 'D']) },
    ti_lfa_too_deep: { crashed: true },
    ti_lfa_lan_adj_sid: { crashed: true },
    ti_lfa_parallel_links: { crashed: true },
    ti_lfa_parallel_ecmp: { first_hop: 'F', segments: dropped([:index, 'D', 'D'], [:index, 'F', 'D']), link: 2 },
    ti_lfa_costed_out: { none: true },
    ti_lfa_rfc5286_figure_5: { none: true }
  }.freeze

  def frr_version = `#{FrrLab::FRR}/ospfd --version`[/version (\S+)/, 1]

  # FRR's half reads its backups from zebra, which without MPLS in the
  # kernel kept one label of each stack (CI, 2026-12-07): mpls_router.
  def frr_ready
    omit "FRR's answers are recorded on #{FRR_VERSION}; this is #{frr_version}" unless frr_version == FRR_VERSION
    flunk 'needs MPLS in the kernel: modprobe mpls_router' unless File.exist?('/proc/sys/net/mpls/platform_labels')
  end

  FRR_PLR.each do |name|
    define_method(:"test_frr_#{name}") do
      frr_ready
      entry = OSPFv2::Fault.ti_lfa_topology(name)
      @lab = TiLfaLab.new("tl#{Process.pid % 1000}", name, frr: [entry[:plr]]).start
      assert_equal FRR.fetch(name), @lab.settled_repair, entry[:description]
    end
  end

  def test_every_point_to_point_entry_has_frr_s_answer
    assert_equal FRR_PLR, FRR.keys
  end

  # FRR as B, a bystander, the core the PLR. FRR sends two Adj-SIDs per
  # adjacency; the core's repair takes one to D and forwards as the RFC's.
  def test_frr_bystander_two_adj_sids
    frr_ready
    entry = OSPFv2::Fault.ti_lfa_topology(:ti_lfa_two_adj_sids)
    @lab = TiLfaLab.new("tl#{Process.pid % 1000}", :ti_lfa_two_adj_sids, frr: ['B']).start
    assert_equal self.class.core_expects(entry), @lab.settled_repair, entry[:description]
    assert_equal({ 'A' => 2, 'D' => 2 }, @lab.adj_sids('B').values.tally)
  end

  # FRR as B on network M, a DROther as D is: FRR 10.5.1 sends Adj-SIDs to
  # its DR, C, and none to D, which it holds at 2-Way, so the core's repair
  # has no label for B to D (RFC 8665 7.4.2 allows one, and ospfd sends it,
  # ti-lfa.md question 12).
  def test_frr_bystander_lan_adj_sid
    frr_ready
    @lab = TiLfaLab.new("tl#{Process.pid % 1000}", :ti_lfa_lan_adj_sid, frr: ['B']).start
    assert_equal({ unprotected: :no_sid }, @lab.settled_repair)
    assert_equal({ 'A' => 2, 'C' => 2 }, @lab.adj_sids('B').values.tally)
  end

  def setup
    ok, why = FrrLab.available?
    flunk "FRR interop asked for and cannot run: #{why}" if !ok && ENV['OSPFV2_FRR'] == '1'
    omit why unless ok
  end

  def teardown
    @lab&.stop
  end

  ON_REAL_ROUTERS.each do |name|
    define_method(:"test_core_#{name}") do
      entry = OSPFv2::Fault.ti_lfa_topology(name)
      @lab = TiLfaLab.new("tl#{Process.pid % 1000}", name).start
      assert_equal self.class.core_expects(entry), @lab.settled_repair, entry[:description]
    end
  end
end
