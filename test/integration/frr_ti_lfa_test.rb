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
