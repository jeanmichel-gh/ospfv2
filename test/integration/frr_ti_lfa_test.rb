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
# Two entries stay unit and simulator tests: ti_lfa_one_way, since two
# real routers report a link both ways or neither; ti_lfa_two_adj_sids,
# since the core sends one Adj-SID per adjacency (FRR, which sends two,
# is step 5b).
#
# Runs only as root with OSPFV2_FRR=1.
class TestFrrTiLfa < Test::Unit::TestCase
  ON_REAL_ROUTERS = OSPFv2::Fault.ti_lfa_names - %i[ti_lfa_one_way ti_lfa_two_adj_sids]

  # Where the core on real routers answers other than the entry, and why.
  #
  # ti_lfa_lan_adj_sid: B and D are both DROthers on M, so their neighbor
  # state stays 2-Way (RFC 2328 10.4), and ospfd sends LAN Adj-SIDs to Full
  # neighbors only (docs/design/sr-ospf.md, "As built, pull request 4").
  # RFC 8665 7.4.2 lets a router send one to a DR-OTHER ("MAY also
  # advertise a LAN Adjacency SID for other neighbors"), and the entry
  # assumes B does. Without it the repair has no label for B to D.
  # Measured 2026-12-06: B's Adj-SIDs go to A and C, D is 2-Way.
  CORE = { ti_lfa_lan_adj_sid: { unprotected: :no_sid } }.freeze

  # What the core shows for an entry: the RFC's repair with 7.1's last
  # label; ECMP; or why not. Under node protection a repair too deep
  # falls back to the link's (core/ti_lfa/backups.rb): for ti_lfa_too_deep,
  # A0, whose own way to D avoids the link S-F.
  def self.core_expects(entry)
    return CORE.fetch(entry[:name]) if CORE.key?(entry[:name])

    e = entry[:expect]
    return { first_hop: 'A0', case: :neighbor, segments: [[:node, 'D']], fallback: true } if e[:unprotected] == :too_deep
    return { unprotected: e[:unprotected] } if e[:unprotected]
    return { ecmp: true } if e[:ecmp]

    last = e[:q] == entry[:destination] ? [] : [[:node, entry[:destination]]]
    out = { first_hop: e[:first_hop], case: e[:case], segments: e[:segments] + last }
    e[:link] ? out.merge(link: e[:link]) : out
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
