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
    @segs = s = Array.new(4) { @lab.segment }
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

  # eth0 goes, and SPF has not run yet (docs/design/ti-lfa-held-backups.md):
  # the routes still out of eth0 keep their backups, marked held, and the
  # kernel's view of them does not change. d's ECMP stays ECMP.
  def test_a_gone_interface_holds_its_backups
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    before = @a.ti_lfa_backups
    @a.remove_interface('eth0')
    assert_equal 'eth0', @a.routes[[A['3.3.3.3'], 32]].next_hops.first.interface, 'no SPF yet'
    assert @a.compute_backups, 'the repairs changed (docs/design/ti-lfa-repair-on-detection.md)'
    b = @a.ti_lfa_backups
    assert_equal before.installable, b.installable, 'the backups did not'
    assert_equal before.routes.select { |_, x| x.is_a?(TiLfa::Backups::Backup) }.keys.sort, b.repairs.keys.sort
    assert_equal [['eth1', A['10.0.14.2']]], b.surviving['4.4.4.4/32'].map(&:sort_key), "d's other next hop"
    assert_equal 4, b.repaired_through('eth0', A['10.0.12.2'])
    to_c = b.routes['3.3.3.3/32']
    assert_equal ['eth1', A['10.0.14.2'], [19_003], true], [to_c.interface, to_c.gateway, to_c.labels, to_c.held]
    refute before.routes['3.3.3.3/32'].held, 'the last computation is not changed'
    assert_instance_of TiLfa::Backups::Ecmp, b.routes['4.4.4.4/32']
    s = b.summaries.first
    assert_equal ['eth0', A['2.2.2.2'], :link, true, 4, 1], [s.interface, s.neighbor, s.mode, s.held, s.protected, s.ecmp]
    assert_equal before.areas[0], b.areas[0], 'its area, from the last run'
    assert_equal true, b.to_data.first[:held]
    assert_match(/eth0 2\.2\.2\.2: 4 protected, 1 ecmp, held until SPF/, events(@a, :ti_lfa).select { _1.data[:protecting] }.last.message)
    assert_match(/repairing 4 routes after InterfaceDown of 2\.2\.2\.2 on eth0/, events(@a, :ti_lfa).last.message)
    # SPF moves the routes: nothing out of eth0, nothing held.
    assert @lab.run_until(10) { @a.routes[[A['3.3.3.3'], 32]].next_hops.map(&:interface) == ['eth1'] }
    assert_empty @a.ti_lfa_backups.routes
    assert_empty @a.ti_lfa_backups.summaries
    assert_empty @a.ti_lfa_backups.repairs
    assert_match(/repair over, SPF moved 4 routes/, events(@a, :ti_lfa).last.message)
  end

  # A held backup that leaves by an interface that is gone too is
  # dropped: the kernel could not take it.
  def test_a_held_backup_needs_its_own_way_out
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    before = @a.ti_lfa_backups
    @a.remove_interface('eth0')
    @a.remove_interface('eth1')
    b = TiLfa::Backups.new(@a, interfaces: { 'eth0' => :link }, previous: before).compute
    assert_empty b.installable
    assert_instance_of TiLfa::Backups::Ecmp, b.routes['4.4.4.4/32'], 'nothing to install, kept for the views'
    refute b.routes.key?('3.3.3.3/32')
    assert_empty b.repairs, 'no repair through a failed way out'
  end

  # BFD says Down on eth0, carrier kept (docs/design/ti-lfa-repair-on-detection.md):
  # eth0 stays up with no Full neighbor, so nothing is computed on it. The
  # routes through b keep their backups and take them now, IP and label,
  # before SPF moves them (RFC 5286 section 4, RFC 9855 section 1).
  def test_bfd_down_takes_the_repair_at_once
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    before = @a.ti_lfa_backups
    @segs[0].drop_if { true }
    @a.interfaces['eth0'].neighbors.each_value.first.kill(Bfd::EVENT)
    assert @a.interfaces['eth0'].up?
    assert_equal({ ['eth0', A['10.0.12.2']] => { router_id: A['2.2.2.2'], reason: 'BFD down', told: false,
                                                 link: { address: A['10.0.12.1'], mask: A['255.255.255.252'], dr: nil } } },
                 @a.failed_adjacencies)
    @a.compute_labels
    b = @a.ti_lfa_backups
    assert_equal before.routes.select { |_, x| x.is_a?(TiLfa::Backups::Backup) }.keys.sort, b.repairs.keys.sort
    assert_equal ['eth1', A['10.0.14.2'], [19_003]], b.repairs['3.3.3.3/32'].to_a.first(3)
    in_c = @a.sr_labels.in_labels['3.3.3.3/32']
    assert_equal 16_003, in_c
    assert_equal ['eth1', A['10.0.14.2'], [19_003]], b.label_repairs[in_c], "c's SID in d's SRGB (RFC 9855 7.1 rule 2)"
    ev = events(@a, :ti_lfa).last
    assert_equal({ interface: 'eth0', neighbor: '2.2.2.2', reason: 'BFD down', routes: 4, algorithm: 0 }, ev.data[:repair])
    assert @lab.run_until(30) { @a.routes[[A['3.3.3.3'], 32]].next_hops.map(&:interface) == ['eth1'] }
    assert_empty @a.ti_lfa_backups.repairs
    assert_match(/repair over, SPF moved 4 routes/, events(@a, :ti_lfa).last.message)
  end

  # A repaired label route's stack, by RFC 9855 section 7.1. The ring's
  # SIDs ask for PHP (NP clear, RFC 8665 section 5).
  def test_a_repaired_label_route_by_rfc_9855_7_1
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    bk = @a.ti_lfa_backups
    route = @a.route_table.routes.values.find { _1.dest_s == '3.3.3.3/32' }
    sid = @a.sr_labels.sids['3.3.3.3/32']
    refute sid[:flags].anybits?(ExtendedPrefix::PrefixSid::NP)
    a, c, d = %w[1.1.1.1 3.3.3.3 4.4.4.4].map { [:router, A[_1]] }
    stack = ->(rep, labels) { bk.send(:label_stack, route, TiLfa::Backups::Backup.new('eth1', 1, labels, rep, false)) }
    repair = ->(segments, q, path) { TiLfa::Repair.new(c, nil, d, nil, nil, segments, :test, nil, q, path) }
    # Rule 2: Q is d, not c. c's SID in d's SRGB after the list.
    real = bk.routes['3.3.3.3/32']
    assert_equal [19_003], stack.(real.repair, real.labels)
    # Q is c itself, which expects no label under PHP: the SID is popped.
    assert_equal [19_004], stack.(repair.([{ node: d }], c, [a, d, c]), [19_004])
    # Rule 1: the list ends with an Adj-SID onto c's penultimate node, d.
    assert_equal [77], stack.(repair.([{ adj: [a, d], key: 1 }], d, [a, d, c]), [77, 19_003])
    # Not rule 1 when the list ends with a Node-SID: rule 2.
    assert_equal [19_004, 19_003], stack.(repair.([{ node: d }], d, [a, d, c]), [19_004, 19_003])
    # NP set: c keeps its label even when Q is c, c's index in c's SRGB.
    sid[:flags] |= ExtendedPrefix::PrefixSid::NP
    assert_equal [19_004, 18_003], stack.(repair.([{ node: d }], c, [a, d, c]), [19_004])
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
                   fallback: 0, unprotected: {}, algorithm: 0 }, row)
    @a.compute_labels
    assert_equal 1, events(@a, :ti_lfa).size, 'the same summary is not told again'
    @a.ti_lfa = nil
    assert_nil @a.ti_lfa_backups
    assert_equal [false, []], events(@a, :ti_lfa).last.data.values_at(:enabled, :protecting)
  end

  # An external route is repaired toward its ASBR, c, in the area (step
  # 7, docs/design/ti-lfa-inter-area.md). d is the first hop and Q; c's
  # Node-SID in d's SRGB pins the exit. No Prefix-SID: c routes it as IP.
  def test_an_external_route_is_repaired_toward_its_asbr
    ring
    @c.externals = [{ prefix: A['198.51.100.0'], prefix_len: 24, metric: 20, type: 2, tag: 0 }]
    settle([@a, @b, @c, @d])
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    got = @a.ti_lfa_backups.routes['198.51.100.0/24']
    assert_instance_of TiLfa::Backups::Backup, got
    assert_equal ['eth1', A['10.0.14.2'], [19_003], [:router, A['3.3.3.3']]], [got.interface, got.gateway, got.labels, got.exit]
    assert_equal [:router, A['4.4.4.4']], got.repair.q
    assert_equal({}, @a.ti_lfa_backups.summaries.first.unprotected)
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

  # ---- step 3: node protection ----

  # The ring under node protection of b. c: a-d-c without b, d the
  # neighbor case as for the link, but against the node. b's own prefixes
  # have nothing that avoids b: they take the link's backup, fallback.
  # 10.0.34.0/30 is c's through b: protected against b. d stays ECMP.
  def test_node_protection_on_a_ring
    ring
    @a.ti_lfa = { interfaces: { 'eth0' => :node } }
    b = @a.ti_lfa_backups
    to_c = b.routes['3.3.3.3/32']
    assert_equal ['eth1', [19_003], :node, false], [to_c.interface, to_c.labels, to_c.protects, to_c.fallback]
    to_b = b.routes['2.2.2.2/32']
    assert_equal [[19_002], :link, true], [to_b.labels, to_b.protects, to_b.fallback], "b's own: the link's backup"
    assert b.routes['10.0.23.0/30'].fallback, "b's at 20"
    assert_equal :node, b.routes['10.0.34.0/30'].protects
    assert_instance_of TiLfa::Backups::Ecmp, b.routes['4.4.4.4/32']
    s = b.summaries.first
    assert_equal [1, A['2.2.2.2'], :node], [b.summaries.size, s.neighbor, s.mode]
    assert_equal [4, 1, 2, {}], [s.protected, s.ecmp, s.fallback, s.unprotected]
    assert_equal 'node', events(@a, :ti_lfa).last.data[:protecting].first[:mode]
  end

  #   a --[N 10.0.0.0/24]-- b --10-- d
  #         |                        |
  #         c -------- +cd+ ---------+
  #   a --50-- d
  #
  # a, b, c on a broadcast network at 10, b-d at 10, c-d at +cd+, a-d at
  # 50. Node protection on a's LAN interface.
  def lan_with_c_to_d(cd)
    @lab = CoreLab.new
    @lan = lan = @lab.segment
    bd = @lab.segment
    cd_seg = @lab.segment
    ad = @lab.segment
    @a = @lab.router('1.1.1.1', [lan, '10.0.0.1/24', { cost: 10, priority: 0 }], [ad, '10.0.14.1/30', P2P.merge(cost: 50)],
                     [:passive, '1.1.1.1/32'])
    @b = @lab.router('2.2.2.2', [lan, '10.0.0.2/24', { cost: 10, priority: 10 }], [bd, '10.0.24.1/30', P2P.merge(cost: 10)],
                     [:passive, '2.2.2.2/32'])
    @c = @lab.router('3.3.3.3', [lan, '10.0.0.3/24', { cost: 10, priority: 5 }], [cd_seg, '10.0.34.1/30', P2P.merge(cost: cd)],
                     [:passive, '3.3.3.3/32'])
    @d = @lab.router('4.4.4.4', [bd, '10.0.24.2/30', P2P.merge(cost: 10)], [cd_seg, '10.0.34.2/30', P2P.merge(cost: cd)],
                     [ad, '10.0.14.2/30', P2P.merge(cost: 50)], [:passive, '4.4.4.4/32'])
    all = [@a, @b, @c, @d]
    all.each_with_index { |r, i| sr(r, i) }
    @lab.start
    assert @lab.run_until(120) { @lab.full?(@a, @b) && @lab.full?(@a, @c) && @lab.full?(@b, @d) && @lab.full?(@c, @d) && @lab.full?(@a, @d) }
    settle(all)
    @a.ti_lfa = { interfaces: { 'eth0' => :node } }
    @a.ti_lfa_backups
  end

  # c-d at 20: d is through b at 20. With b gone and the network up,
  # a-N-c-d at 40 would be shorter; but losing our interface loses the
  # network too, so the repair avoids it (RFC 5286 section 3.3): a-d
  # direct, on eth1. c's prefix: F is c, its own, the link's backup. One
  # row per neighbor, each naming the network by the DR.
  def test_node_protection_on_a_broadcast_interface
    b = lan_with_c_to_d(20)
    to_d = b.routes['4.4.4.4/32']
    assert_equal ['eth1', A['10.0.14.2'], [], :node], [to_d.interface, to_d.gateway, to_d.labels, to_d.protects]
    to_c = b.routes['3.3.3.3/32']
    assert_equal ['eth1', [19_003], true], [to_c.interface, to_c.labels, to_c.fallback]
    rows = b.summaries.map { [_1.neighbor, _1.network, _1.mode] }
    assert_equal [[A['2.2.2.2'], A['10.0.0.2'], :node], [A['3.3.3.3'], A['10.0.0.2'], :node]], rows
    # b's row: d, and b's own two by fallback. c's: its loopback and
    # 10.0.34.0/30 (c's at 30, d's at 40), both by fallback.
    assert_equal [[3, 2], [2, 2]], b.summaries.map { [_1.protected, _1.fallback] }
  end

  # a cut from the network, its carrier kept: BFD takes b, the DR, then
  # c. Once b is down a's DR is c, whose network-LSA nobody originated:
  # a computation now would find no path. Each failure keeps the repairs
  # the last SPF's computation gave (docs/design/ti-lfa-repair-on-
  # detection.md), and those avoid the network (RFC 5286 section 3.3).
  # The ti_lfa lab's BFD case.
  def test_bfd_down_of_the_dr_takes_the_repair
    before = lan_with_c_to_d(20)
    lan = @a.interfaces['eth0']
    @lan.drop_if { true }
    lan.neighbors.each_value.find { _1.router_id == A['2.2.2.2'] }.kill(Bfd::EVENT)
    assert_equal A['10.0.0.3'], lan.dr
    @a.compute_labels
    b = @a.ti_lfa_backups
    assert_equal ['eth1', A['10.0.14.2'], []], b.repairs['4.4.4.4/32'].to_a.first(3)
    lan.neighbors.each_value.find { _1.router_id == A['3.3.3.3'] }.kill(Bfd::EVENT)
    @a.compute_labels
    b = @a.ti_lfa_backups
    assert_equal ['eth1', A['10.0.14.2'], []], b.repairs['4.4.4.4/32'].to_a.first(3)
    assert_equal ['eth1', A['10.0.14.2'], [19_003]], b.repairs['3.3.3.3/32'].to_a.first(3)
    protected = before.routes.select { |_, x| x.is_a?(TiLfa::Backups::Backup) }.keys.sort
    assert_equal protected, b.repairs.keys.sort
    # SPF moves the routes; b and c stay gone, and their failures end
    # with no route through them, so eth0 is computed again.
    assert @lab.run_until(30) { @a.routes[[A['4.4.4.4'], 32]].next_hops.map(&:interface) == ['eth1'] }
    assert_empty @a.failed_adjacencies
    assert_empty @a.ti_lfa_backups.repairs
    assert_empty @a.ti_lfa_backups.summaries.select(&:held)
  end

  # The same cut, but b and c see it first (docs/design/ti-lfa-lsdb-first.md).
  # b, the DR, floods a network-LSA without a, and it reaches a through d
  # before a's own BFD fires. SPF is in its long wait, so a's routes still
  # go out eth0. A computation now finds no edge from a to the network
  # (RFC 2328 section 16.1's two-way check), so nothing on eth0 to
  # protect. It must keep the last backups, so BFD Down has repairs to
  # take. The ti_lfa lab's BFD case, CI run 48084214911.
  def test_the_drs_lsa_before_our_bfd_down_keeps_the_repairs
    before = lan_with_c_to_d(20)
    protected = before.routes.select { |_, x| x.is_a?(TiLfa::Backups::Backup) }.keys.sort
    spf = @a.spf
    assert @lab.run_until(8) { spf.state == :long_wait && !spf.pending? }, spf.state.inspect
    @lan.drop_if { true }
    [@b, @c].each { |r| r.interfaces['eth0'].neighbors.each_value.find { _1.router_id == A['1.1.1.1'] }.kill(Bfd::EVENT) }
    without_a = lambda do
      l = @a.areas[0].lsdb.live.find { _1.type == 2 && _1.advr == A['2.2.2.2'] }
      l && !l.network_body.last.include?(A['1.1.1.1'])
    end
    assert @lab.run_until(3) { without_a.() }, "b's network-LSA without a reaches a through d"
    assert spf.pending?, 'SPF waits out the long delay'
    assert_equal ['eth0'], @a.routes[[A['4.4.4.4'], 32]].next_hops.map(&:interface).uniq
    lan = @a.interfaces['eth0']
    assert_equal 2, lan.full_neighbors.size, "a's BFD has not fired"
    @a.compute_labels
    b = @a.ti_lfa_backups
    assert_equal protected, b.routes.select { |_, x| x.is_a?(TiLfa::Backups::Backup) }.keys.sort
    assert b.summaries.select { _1.interface == 'eth0' }.all?(&:held)
    assert_empty b.repairs, 'nothing failed here yet'
    # Now a's BFD says Down, b then c: the repairs are there to take.
    lan.neighbors.each_value.find { _1.router_id == A['2.2.2.2'] }.kill(Bfd::EVENT)
    @a.compute_labels
    lan.neighbors.each_value.find { _1.router_id == A['3.3.3.3'] }.kill(Bfd::EVENT)
    @a.compute_labels
    b = @a.ti_lfa_backups
    assert_equal protected, b.repairs.keys.sort
    assert_equal ['eth1', A['10.0.14.2'], []], b.repairs['4.4.4.4/32'].to_a.first(3)
    assert @lab.run_until(10) { @a.routes[[A['4.4.4.4'], 32]].next_hops.map(&:interface) == ['eth1'] }
    assert_empty @a.ti_lfa_backups.repairs
    assert_empty @a.ti_lfa_backups.summaries.select(&:held)
  end

  # c-d at 10: d is through b and c at 20, on the one network. No one F:
  # the link's backup, fallback, counted with b, the lower router ID.
  def test_through_two_routers_on_a_network
    b = lan_with_c_to_d(10)
    to_d = b.routes['4.4.4.4/32']
    assert_equal [true, :link, 'eth1'], [to_d.fallback, to_d.protects, to_d.interface]
    assert_equal [[A['2.2.2.2'], 3], [A['3.3.3.3'], 2]], b.summaries.map { [_1.neighbor, _1.fallback] }
  end

  #   a ==10== b --10-- c --10-- d --30-- a
  #
  # Two links a-b, eth0 and eth1. c is through b on both, so losing the
  # link eth0 leaves eth1: ECMP. Losing b takes both: it is repaired
  # through d, a-d-c, against the node.
  def test_a_neighbor_on_two_interfaces
    @lab = CoreLab.new
    ab1 = @lab.segment
    ab2 = @lab.segment
    bc = @lab.segment
    cd = @lab.segment
    da = @lab.segment
    @a = @lab.router('1.1.1.1', [ab1, '10.0.12.1/30', P2P.merge(cost: 10)], [ab2, '10.0.21.1/30', P2P.merge(cost: 10)],
                     [da, '10.0.14.1/30', P2P.merge(cost: 30)], [:passive, '1.1.1.1/32'])
    @b = @lab.router('2.2.2.2', [ab1, '10.0.12.2/30', P2P.merge(cost: 10)], [ab2, '10.0.21.2/30', P2P.merge(cost: 10)],
                     [bc, '10.0.23.1/30', P2P.merge(cost: 10)], [:passive, '2.2.2.2/32'])
    @c = @lab.router('3.3.3.3', [bc, '10.0.23.2/30', P2P.merge(cost: 10)], [cd, '10.0.34.1/30', P2P.merge(cost: 10)],
                     [:passive, '3.3.3.3/32'])
    @d = @lab.router('4.4.4.4', [cd, '10.0.34.2/30', P2P.merge(cost: 10)], [da, '10.0.14.2/30', P2P.merge(cost: 30)],
                     [:passive, '4.4.4.4/32'])
    all = [@a, @b, @c, @d]
    all.each_with_index { |r, i| sr(r, i) }
    @lab.start
    assert @lab.run_until(120) { @a.neighbors.count(&:full?) == 3 && @lab.full?(@b, @c) && @lab.full?(@c, @d) }
    settle(all)
    assert_equal 2, @a.routes[[A['3.3.3.3'], 32]].next_hops.size
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    assert_instance_of TiLfa::Backups::Ecmp, @a.ti_lfa_backups.routes['3.3.3.3/32']
    @a.ti_lfa = { interfaces: { 'eth0' => :node } }
    to_c = @a.ti_lfa_backups.routes['3.3.3.3/32']
    assert_instance_of TiLfa::Backups::Backup, to_c
    assert_equal ['eth2', A['10.0.14.2'], :node], [to_c.interface, to_c.gateway, to_c.protects]
  end
end
