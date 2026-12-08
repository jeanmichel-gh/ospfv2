# frozen_string_literal: true

require 'test/unit'
require_relative '../support/ti_lfa_area_lab'

# The packets at the PLR (Fault::TI_LFA_PACKETS; docs/design/ti-lfa.md,
# step 5c), on real routers in network namespaces
# (test/support/ti_lfa_lab.rb): the topology ti_lfa_pq_node, the core at
# every system, the PLR S installing its routes, label routes and backups
# in the kernel, and a host H behind S. isis's
# test/interop/kernel_ti_lfa_test.rb is the model.
#
# S's daemon is stopped (SIGSTOP) before its link to F loses carrier, so
# what follows is the kernel's alone, as in the first milliseconds of a
# failure, before the daemon converges again. H sends every packet; A,
# the repair's first hop, and H itself capture what comes of each.
#
# An entry whose expect is :repair must reach A with the repair, then the
# destination's label in Q's SRGB (RFC 9855 6.1, 7.1), unless GAPS names
# why not; a :record entry must do what RECORDED says, as Linux did here.
#
# The same packets go to an inter-area route (docs/design/ti-lfa-inter-area.md,
# step 7b): ti_lfa_ia_one_abr, S in area 1, D behind the ABR B in the
# backbone. Its repair goes through C toward the exit B, then D's label
# in B's SRGB (RFC 9855 7.1).
#
# Root, iproute2, and the MPLS modules (mpls_router, mpls_iptunnel). Runs
# only with OSPFV2_FRR=1, as the other namespace tests.
class TestKernelTiLfa < Test::Unit::TestCase
  TOPOLOGY = :ti_lfa_pq_node
  # An inter-area entry: the lab, its PLR's failed neighbor and first hop.
  AREAS = :ti_lfa_ia_one_abr

  # Where the core falls short of the RFC, and why. A packet named here
  # must be dropped; once the gap closes, the test fails and says so.
  GAPS = {
    packet_prefix_sid: 'a label route has no backup in the kernel; it switches only when ospfd replaces it ' \
                       '(docs/design/ti-lfa.md, "The data plane")'
  }.freeze

  # What Linux did with each :record entry, measured 2026-12-07 on 7.0
  # (ospflab): where the packet went and what came back to H. An IP TTL
  # of 1 gets time exceeded (11/0) from S; a label with a TTL of 1, a
  # label S has no route for, and S's Adj-SID to F, whose link is down,
  # are dropped with nothing back. isisd's, measured by isis, are the same.
  RECORDED = {
    packet_ip_ttl_1: { at_a: nil, back: [[11, 0], :packet_ip_ttl_1] },
    packet_mpls_ttl_1: { at_a: nil, back: nil },
    packet_unknown_label: { at_a: nil, back: nil },
    packet_adj_sid: { at_a: nil, back: nil }
  }.freeze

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

  def destination = @lab.destination_prefix.split('/').first

  def labels(failed, to)
    { destination: @lab.srgb('S') + @lab.number(to), adj: @lab.plr_adj_sid(failed), unknown: 99_999 }
  end

  # Stops S's daemons, takes the carrier of S's link to +failed+, waits
  # for the core's kernel to take the backup through +first+, sends every
  # packet from H, and returns, per entry, what reached +first+ and what
  # came back to H. +to+ is the destination's system.
  def during_repair(frr: [], lab: TiLfaLab, name: TOPOLOGY, failed: 'F', first: 'A', to: 'D')
    @lab = lab.new("kp#{Process.pid % 1000}", name, frr: frr, sender: true).start
    @lab.settled_repair
    unless @lab.frr?('S')
      ok = @lab.wait_for(30) { @lab.plr_kernel_routes.size == 2 }
      assert ok, "S's kernel holds the route and its backup: #{@lab.plr_kernel_routes.inspect}"
    end
    frames = OSPFv2::Fault.ti_lfa_packet_names.map do
      OSPFv2::Fault.ti_lfa_packet(_1, src: '10.9.0.2', dst: destination, labels: labels(failed, to))
    end
    @kernel_before = @lab.plr_kernel_routes
    @lab.freeze('S')
    @lab.far_end_down('S', failed)
    if @lab.frr?('S')
      sleep 1
    else
      assert @lab.wait_for(5) { @lab.route_get('S', destination).include?("dev to#{first}") }, 'the kernel takes the backup'
    end
    at_h = nil
    at_a = @lab.capture(@lab.ns(first), 'toS') { at_h = @lab.capture(@lab.sender_ns, 'toS') { @lab.send_from_sender(frames) } }
    at_a = at_a.filter_map { TiLfaLab.read_frame(*_1) }.select { _1[:packet] }
    back = at_h.filter_map { TiLfaLab.read_frame(*_1) }.select { _1[:icmp] }
    OSPFv2::Fault.ti_lfa_packet_names.to_h do |name|
      a = at_a.find { _1[:packet] == name }
      b = back.find { _1[:quotes] == name }
      [name, { at_a: a && { segments: @lab.segments_of(a[:labels], first), ttl: a[:ttl] }, back: b && [b[:icmp], name] }]
    end
  ensure
    @lab&.thaw('S')
  end

  def repair
    e = OSPFv2::Fault.ti_lfa_topology(TOPOLOGY)[:expect]
    e[:segments] + (e[:q] == 'D' ? [] : [[:node, 'D']])
  end

  # Every packet, in one failure: the repair for those the RFC asks it
  # of, and the rest as recorded.
  def test_the_packets_at_the_plr_during_a_repair
    held(during_repair, repair)
  end

  # The repair of AREAS's route as the first hop reads it: toward the
  # exit, then the route's Prefix-SID in the exit's SRGB.
  def area_repair
    e = OSPFv2::Fault.ti_lfa_area_entry(AREAS)[:expect]
    @lab.segments_of(e[:labels], e[:first_hop])
  end

  # The same packets to an inter-area route: the repair toward the exit
  # B, then D's label in B's SRGB (RFC 9855 7.1).
  def test_the_packets_at_the_plr_on_an_inter_area_route
    got = during_repair(lab: TiLfaAreaLab, name: AREAS, failed: 'A', first: 'C', to: 'D')
    assert_equal [[:node, 'B'], [:node, 'D']], area_repair
    held(got, area_repair)
  end

  def held(got, repair)
    OSPFv2::Fault.ti_lfa_packets.each do |p|
      name = p[:name]
      if p[:expect] == :repair && !GAPS.key?(name)
        assert_equal({ segments: repair, ttl: 63 }, got[name][:at_a], "#{name}: the repair, RFC 9855 6.1 and 7.1")
      elsif p[:expect] == :repair
        assert_nil got[name][:at_a], "#{name} reached A: has the gap closed? #{GAPS[name]}"
      else
        assert_equal RECORDED.fetch(name), got[name], "#{name}, as recorded"
      end
    end
  end

  FRR_VERSION = '10.5.1'

  # What Linux did under FRR 10.5.1 as the PLR, measured 2026-12-07. zebra
  # installs no backup in the kernel, though FRR's own route has one
  # (frr_ti_lfa_test.rb): one route to D, through F. When S-F loses
  # carrier it goes, and nothing reaches A. An IP packet gets ICMP
  # destination unreachable (3/0) back; a labelled one is dropped. FRR's
  # isisd, measured by isis, does the same.
  RECORDED_FRR = {
    packet_ip: { at_a: nil, back: [[3, 0], :packet_ip] },
    packet_prefix_sid: { at_a: nil, back: nil },
    packet_ip_ttl_1: { at_a: nil, back: [[3, 0], :packet_ip_ttl_1] },
    packet_mpls_ttl_1: { at_a: nil, back: nil },
    packet_unknown_label: { at_a: nil, back: nil },
    packet_adj_sid: { at_a: nil, back: nil }
  }.freeze

  def frr_version = `#{FrrLab::FRR}/ospfd --version`[/version (\S+)/, 1]

  # The same packets with FRR as the PLR, recorded.
  def test_the_packets_at_frr_s_plr
    omit "FRR's packets are recorded on #{FRR_VERSION}; this is #{frr_version}" unless frr_version == FRR_VERSION
    got = during_repair(frr: ['S'])
    assert_equal 1, @kernel_before.size, "zebra's routes to D: #{@kernel_before.inspect}"
    assert_equal RECORDED_FRR, got
  end

  def test_every_packet_is_expected_or_recorded
    OSPFv2::Fault.ti_lfa_packets.each do |p|
      known = p[:expect] == :repair || RECORDED.key?(p[:name])
      assert known, "#{p[:name]} has neither the RFC's repair nor a record"
    end
  end
end
