# frozen_string_literal: true

require 'test/unit'
require_relative '../support/ti_lfa_area_lab'

# TI-LFA's inter-area and external entries (Fault::TI_LFA_AREAS) on real
# routers, in network namespaces (test/support/ti_lfa_area_lab.rb;
# docs/design/ti-lfa-inter-area.md, step 7b): an area per link, so ABRs
# and ASBRs are real routers. The core at every system is held to each
# entry's backup, as the unit tests hold it on the fake clock: the exit,
# the first hop, the labels top first, or the reason.
#
# FRR is the PLR in every entry, and B, the ABR, in two. It is held to
# what FRR 10.5.1 did here, recorded below, so a change in FRR shows; on
# another version its half is omitted.
#
# Runs only as root with OSPFV2_FRR=1.
class TestFrrTiLfaAreas < Test::Unit::TestCase
  FRR_VERSION = '10.5.1'

  # What FRR 10.5.1 did as the PLR, read as TiLfaLab#frr_repair reads it,
  # recorded from CI's interop-frr job on 2026-12-08 (#113): no backup on
  # any entry. FRR runs TI-LFA on each area's own SPF table
  # (ospf_ti_lfa_compute, called after ospf_spf_calculate per area), and
  # neither its inter-area routes (ospf_ia.c) nor its externals
  # (ospf_ase.c) reach that code. So its inter-area and external routes
  # have no backup, as RFC 9855 section 1 scopes TI-LFA to one area.
  FRR = OSPFv2::Fault::TI_LFA_AREAS.to_h { [_1.first, { none: true }] }.freeze

  # The core as the PLR, with FRR as the ABR B, recorded the same day: no
  # SID. In both entries the repair goes through C toward the exit B, so
  # it needs B's Node-SID in area 1. FRR's B gives none there: its
  # loopback is in the backbone, and it does not propagate that Prefix-SID
  # into area 1 with the N flag, as ospfd does since 7a (RFC 7684 2.1).
  # Whether it propagates it without the flag, or not at all, was not
  # read from its database.
  FRR_ABR = {
    ti_lfa_ia_one_abr: { unprotected: :no_sid },
    ti_lfa_ext_type4: { unprotected: :no_sid }
  }.freeze

  def frr_version = `#{FrrLab::FRR}/ospfd --version`[/version (\S+)/, 1]

  def frr_ready
    omit "FRR's answers are recorded on #{FRR_VERSION}; this is #{frr_version}" unless frr_version == FRR_VERSION
    flunk 'needs MPLS in the kernel: modprobe mpls_router' unless File.exist?('/proc/sys/net/mpls/platform_labels')
  end

  OSPFv2::Fault::TI_LFA_AREAS.each do |name, *|
    define_method(:"test_frr_#{name}") do
      frr_ready
      entry = OSPFv2::Fault.ti_lfa_area_entry(name)
      @lab = TiLfaAreaLab.new(prefix, name, frr: [entry[:plr]]).start
      assert_equal FRR.fetch(name), @lab.settled_repair, entry[:description]
    end
  end

  %i[ti_lfa_ia_one_abr ti_lfa_ext_type4].each do |name|
    define_method(:"test_frr_abr_#{name}") do
      frr_ready
      entry = OSPFv2::Fault.ti_lfa_area_entry(name)
      @lab = TiLfaAreaLab.new(prefix, name, frr: ['B']).start
      assert_equal FRR_ABR.fetch(name), @lab.settled_repair, entry[:description]
    end
  end

  def test_every_entry_has_frr_s_answer
    assert_equal OSPFv2::Fault::TI_LFA_AREAS.map(&:first), FRR.keys
    assert_equal %i[ti_lfa_ia_one_abr ti_lfa_ext_type4], FRR_ABR.keys
  end

  def setup
    ok, why = FrrLab.available?
    flunk "FRR interop asked for and cannot run: #{why}" if !ok && ENV['OSPFV2_FRR'] == '1'
    omit why unless ok
  end

  def teardown
    @lab&.stop
  end

  def prefix = "ta#{Process.pid % 1000}"

  OSPFv2::Fault::TI_LFA_AREAS.each do |name, *|
    define_method(:"test_core_#{name}") do
      entry = OSPFv2::Fault.ti_lfa_area_entry(name)
      @lab = TiLfaAreaLab.new(prefix, name).start
      assert_equal entry[:expect], @lab.settled_repair, entry[:description]
    end
  end
end
