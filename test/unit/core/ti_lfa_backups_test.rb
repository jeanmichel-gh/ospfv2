# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'support/core_lab'

# TiLfa::Backups on running instances (docs/design/ti-lfa.md, step 2a):
# which routes get a backup, its next hop and labels, the label routes,
# the reasons, the summary and the ti_lfa event.
class TestCoreTiLfaBackups < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  A = ->(s) { Addr.to_i(s) }
  P2P = { type: :p2p }.freeze

  def sr(r, i)
    r.opaque = true
    r.segment_routing = { srgb: [16_000 + (1000 * i), 8_000], srlb: [15_000, 1_000], index: i + 1 }
  end

  def events(r, kind) = r.events.select { _1.kind == kind }

  #   a --10-- b --10-- c
  #   |                 |
  #   30                10
  #   +------- d -------+
  #
  # SRGBs 16000, 17000, 18000, 19000; Node-SID indexes 1 to 4. TI-LFA on
  # a's eth0, toward b.
  def ring
    @lab = CoreLab.new
    s = Array.new(4) { @lab.segment }
    @a = @lab.router('1.1.1.1', [s[0], '10.0.12.1/30', P2P.merge(cost: 10)], [s[3], '10.0.14.1/30', P2P.merge(cost: 30)],
                     [:passive, '1.1.1.1/32'])
    @b = @lab.router('2.2.2.2', [s[0], '10.0.12.2/30', P2P.merge(cost: 10)], [s[1], '10.0.23.1/30', P2P.merge(cost: 10)],
                     [:passive, '2.2.2.2/32'])
    @c = @lab.router('3.3.3.3', [s[1], '10.0.23.2/30', P2P.merge(cost: 10)], [s[2], '10.0.34.1/30', P2P.merge(cost: 10)],
                     [:passive, '3.3.3.3/32'])
    @d = @lab.router('4.4.4.4', [s[2], '10.0.34.2/30', P2P.merge(cost: 10)], [s[3], '10.0.14.2/30', P2P.merge(cost: 30)],
                     [:passive, '4.4.4.4/32'])
    all = [@a, @b, @c, @d]
    all.each_with_index { |r, i| sr(r, i) }
    @lab.start
    assert @lab.run_until(120) { @lab.full?(@a, @b) && @lab.full?(@b, @c) && @lab.full?(@c, @d) && @lab.full?(@d, @a) }
    settle(all)
  end

  def settle(all)
    assert @lab.run_until(60) { @lab.synced?(*all) && @lab.quiet?(*all) && @a.sr_labels&.nodes&.size == all.size }
    @lab.advance(5)
  end

  # c: the post-convergence path a-d-c; d is in both spaces, 5.1, and
  # pushes c's index in d's SRGB. b: a-d-c-b, d again. d itself: at 30
  # both ways, ECMP. A network of ours on eth0 is not repaired.
  def test_link_protection_on_a_ring
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    b = @a.ti_lfa_backups
    to_c = b.routes['3.3.3.3/32']
    assert_instance_of TiLfa::Backups::Backup, to_c
    assert_equal ['eth1', A['10.0.14.2'], [19_003]], [to_c.interface, to_c.gateway, to_c.labels]
    assert_equal [:neighbor, :link], [to_c.repair.case, to_c.protects]
    assert_equal [19_002], b.routes['2.2.2.2/32'].labels
    assert_instance_of TiLfa::Backups::Ecmp, b.routes['4.4.4.4/32']
    # 10.0.23.0/30 is b's (at 20) and c's (at 30): repaired toward b, with
    # no Prefix-SID, so no label: d forwards it as IP.
    assert_equal [], b.routes['10.0.23.0/30'].labels
    refute b.routes.key?('10.0.12.0/30'), 'our own network on eth0'
    assert_equal [], b.routes['10.0.34.0/30'].labels, "c's at 30 through b, d's at 40"
    refute b.routes.key?('10.0.14.0/30'), 'not through eth0'
    s = b.summaries.first
    assert_equal ['eth0', A['2.2.2.2'], nil, :link], [s.interface, s.neighbor, s.network, s.mode]
    assert_equal [4, 1, {}], [s.protected, s.ecmp, s.unprotected]
    assert_operator b.areas[0].trees, :>, 0
  end

  # A Prefix-SID's label route backs up as its prefix: a's in-label for
  # c's index 3 is 16003.
  def test_a_label_route_takes_its_prefix_backup
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    assert_equal :prefix_sid, @a.sr_labels.entries[16_003].kind
    assert_same @a.ti_lfa_backups.routes['3.3.3.3/32'], @a.ti_lfa_backups.labels[16_003]
  end

  # One event when TI-LFA starts protecting, none while nothing changes,
  # one when it stops.
  def test_the_ti_lfa_event
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    ev = events(@a, :ti_lfa)
    assert_equal 1, ev.size
    assert ev.first.data[:enabled]
    row = ev.first.data[:protecting].first
    assert_equal({ area: '0.0.0.0', interface: 'eth0', neighbor: '2.2.2.2', mode: 'link', protected: 4, ecmp: 1,
                   fallback: 0, unprotected: {} }, row)
    @a.compute_labels
    assert_equal 1, events(@a, :ti_lfa).size, 'the same summary is not told again'
    @a.ti_lfa = nil
    assert_nil @a.ti_lfa_backups
    assert_equal [false, []], events(@a, :ti_lfa).last.data.values_at(:enabled, :protecting)
  end

  # External routes wait for step 7 (RFC 5286 section 6.3).
  def test_an_external_route_is_unprotected
    ring
    @c.externals = [{ prefix: A['198.51.100.0'], prefix_len: 24, metric: 20, type: 2, tag: 0 }]
    settle([@a, @b, @c, @d])
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    got = @a.ti_lfa_backups.routes['198.51.100.0/24']
    assert_equal [false, :external], [got.protected?, got.reason]
    assert_equal({ external: 1 }, @a.ti_lfa_backups.summaries.first.unprotected)
  end

  # More labels than maximum_labels: too_deep. c's backup is one label.
  def test_too_deep
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link }, maximum_labels: 0 }
    assert_equal :too_deep, @a.ti_lfa_backups.routes['3.3.3.3/32'].reason
  end

  # Without SR, no labels: no backups.
  def test_none_without_segment_routing
    ring
    @a.segment_routing = nil
    @a.compute_labels
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    assert_nil @a.ti_lfa_backups
  end

  #   a --[N 10.0.0.0/24]-- b --10-- d
  #         |                        |
  #         c                    a --50-- d
  #
  # a, b, c on a broadcast network, each at 10; b-d at 10; a-d at 50.
  # TI-LFA on a's LAN interface: X is a's link to the network, so b and c
  # are lost together. d: through the network at 20, after at 50 direct,
  # 5.1 with Q d, its own prefix, so no label. b: a-d-b at 60, d is Q, b's
  # index in d's SRGB. c: a-d-b-N-c, across the network through b, d
  # again.
  def test_a_broadcast_interface
    @lab = CoreLab.new
    lan = @lab.segment
    bd = @lab.segment
    ad = @lab.segment
    @a = @lab.router('1.1.1.1', [lan, '10.0.0.1/24', { cost: 10, priority: 0 }], [ad, '10.0.14.1/30', P2P.merge(cost: 50)],
                     [:passive, '1.1.1.1/32'])
    @b = @lab.router('2.2.2.2', [lan, '10.0.0.2/24', { cost: 10, priority: 10 }], [bd, '10.0.24.1/30', P2P.merge(cost: 10)],
                     [:passive, '2.2.2.2/32'])
    @c = @lab.router('3.3.3.3', [lan, '10.0.0.3/24', { cost: 10, priority: 5 }], [:passive, '3.3.3.3/32'])
    @d = @lab.router('4.4.4.4', [bd, '10.0.24.2/30', P2P.merge(cost: 10)], [ad, '10.0.14.2/30', P2P.merge(cost: 50)],
                     [:passive, '4.4.4.4/32'])
    all = [@a, @b, @c, @d]
    all.each_with_index { |r, i| sr(r, i) }
    @lab.start
    assert @lab.run_until(120) { @lab.full?(@a, @b) && @lab.full?(@a, @c) && @lab.full?(@b, @d) && @lab.full?(@a, @d) }
    settle(all)
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    b = @a.ti_lfa_backups
    to_d = b.routes['4.4.4.4/32']
    assert_equal ['eth1', A['10.0.14.2'], [], :neighbor], [to_d.interface, to_d.gateway, to_d.labels, to_d.repair.case]
    assert_equal [19_002], b.routes['2.2.2.2/32'].labels
    assert_equal [19_003], b.routes['3.3.3.3/32'].labels
    s = b.summaries.first
    assert_equal [nil, A['10.0.0.2']], [s.neighbor, s.network], 'the row names the network, by the DR'
  end

  #   a - b - c - d - e - a, every link at 10. TI-LFA on a's eth0, toward
  #   b. To b after the failure: a-e-d-c-b at 40. e reaches b through a,
  #   so e is not in Q(b); d is in both spaces: 5.2, d's Node-SID in e's
  #   SRGB, then b's Prefix-SID in d's (RFC 9855 section 7.1).
  def test_a_pq_node_two_labels
    @lab = CoreLab.new
    s = Array.new(5) { @lab.segment }
    ids = %w[1.1.1.1 2.2.2.2 3.3.3.3 4.4.4.4 5.5.5.5]
    rs = ids.each_with_index.map do |rid, i|
      left = s[(i + 4) % 5]
      right = s[i]
      @lab.router(rid, [right, "10.0.#{i}.1/30", P2P.merge(cost: 10)], [left, "10.0.#{(i + 4) % 5}.2/30", P2P.merge(cost: 10)],
                  [:passive, "#{rid}/32"])
    end
    rs.each_with_index { |r, i| sr(r, i) }
    @a = rs[0]
    @lab.start
    assert @lab.run_until(120) { rs.each_cons(2).all? { |x, y| @lab.full?(x, y) } && @lab.full?(rs[4], rs[0]) }
    settle(rs)
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    to_b = @a.ti_lfa_backups.routes['2.2.2.2/32']
    assert_equal [:pq_node, 'eth1', A['10.0.4.1']], [to_b.repair.case, to_b.interface, to_b.gateway]
    assert_equal [20_000 + 4, 19_000 + 2], to_b.labels, "d (index 4) in e's SRGB, b (index 2) in d's"
  end
end
