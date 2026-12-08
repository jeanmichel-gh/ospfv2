# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fib'
require 'support/core_lab'

# A flexible algorithm's label table, on running instances over the
# in-memory kernel (docs/design/flex-algo.md, step 5, "Labels and
# forwarding"; RFC 9350 section 14.1).
#
#   a --1-- b --1-- d     b to d is red, both ways; d's FAD for 128
#   |               |     excludes red. a reaches d by b in algorithm 0,
#   +--5--- c --5---+     by c in 128.
#
# Router i (a 0 to d 3) has SRGB 16000 + 1000 i, size 1000, index i + 1
# for algorithm 0 and 101 + i for 128. The FIB installs a's.
class TestCoreFlexAlgoLabels < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  A = ->(s) { Addr.to_i(s) }
  K = 128
  RED = 1
  FAD = { metric_type: 0, priority: 100, exclude_any: [RED], include_any: [], include_all: [], exclude_srlg: [] }.freeze

  def p2p(cost) = { type: :p2p, cost: cost }

  def setup = build

  # +spf+: a's RFC 8405 timers.
  def build(spf: {})
    @lab = CoreLab.new
    ab, ac, bd, cd = @segs = Array.new(4) { @lab.segment }
    @a = @lab.router('1.1.1.1', [ab, '10.0.12.1/30', p2p(1)], [ac, '10.0.13.1/30', p2p(5)], [:passive, '1.1.1.1/32'],
                     spf: spf)
    @b = @lab.router('2.2.2.2', [ab, '10.0.12.2/30', p2p(1)], [bd, '10.0.24.1/30', p2p(1)], [:passive, '2.2.2.2/32'])
    @c = @lab.router('3.3.3.3', [ac, '10.0.13.2/30', p2p(5)], [cd, '10.0.34.1/30', p2p(5)], [:passive, '3.3.3.3/32'])
    @d = @lab.router('4.4.4.4', [bd, '10.0.24.2/30', p2p(1)], [cd, '10.0.34.2/30', p2p(5)], [:passive, '4.4.4.4/32'])
    @all = [@a, @b, @c, @d]
    @all.each { _1.opaque = true }
    @kernel = Fib::Memory.new
    @fib = Fib::Manager.new(loop: @lab.loop, backend: @kernel, reconcile: 3600)
  end

  # Router +r+, number +i+: SR with 128, its links' attributes.
  def sr(r, i, attributes: {}, index: 101 + i, definition: nil)
    r.segment_routing = { srgb: [16_000 + (1000 * i), 1000], srlb: [15_000, 1000], index: i + 1,
                          link_attributes: attributes,
                          flex_algo: { K => { participate: true, index: index, definition: definition } } }
  end

  def converge(b_index: 102, b_base_index: 2, timeout: 120)
    sr(@a, 0)
    sr(@b, 1, attributes: { 'eth1' => { affinity: [RED] } }, index: b_index)
    @b.segment_routing = @b.segment_routing.merge(index: b_base_index)
    sr(@c, 2)
    sr(@d, 3, attributes: { 'eth0' => { affinity: [RED] } }, definition: FAD)
    @fib.attach(@a)
    @lab.start
    assert @lab.run_until(timeout) { @kernel.labels.key?(16_104) && @kernel.labels.key?(16_004) }
    @lab.advance(10)
  end

  def labels_s = @kernel.dump_labels.map(&:to_s).sort
  def row = @a.flex_algo(0)[K]

  def test_a_label_table_per_algorithm
    converge
    assert_include labels_s, 'label 16004 swap 17004 via 10.0.12.2 dev eth0', "algorithm 0: d by b, b's block"
    assert_include labels_s, 'label 16104 swap 18104 via 10.0.13.2 dev eth1', "128: d by c, c's block, 128's index"
    assert_include labels_s, 'label 16102 pop via 10.0.12.2 dev eth0', 'b sent its own SID: PHP'
    assert_include labels_s, 'label 16103 pop via 10.0.13.2 dev eth1'
    e = @a.sr_labels.entries
    assert_equal [0, K, K], [e[16_004].algorithm, e[16_104].algorithm, e[16_102].algorithm]
    assert_equal({ ['eth0', A['10.0.12.2']] => 17_004 }, @a.sr_labels.out_labels['4.4.4.4/32'],
                 "the IP route pushes algorithm 0's label alone")
    assert_equal ['eth0'], @a.routes[[A['4.4.4.4'], 32]].next_hops.map(&:interface), 'IP stays on algorithm 0'

    # 5 and 5, then d's loopback's cost, 10, as for algorithm 0.
    d = row[:routes].find { _1[:prefix] == '4.4.4.4/32' }
    assert_equal({ prefix: '4.4.4.4/32', metric: 20, index: 104, label: 16_104,
                   next_hops: [{ interface: 'eth1', address: '10.0.13.2' }] }, d)
    assert_equal [['2.2.2.2', '4.4.4.4', 'exclude_any'], ['4.4.4.4', '2.2.2.2', 'exclude_any']],
                 row[:pruned].map { _1.values_at(:router_id, :link_id, :rule) }.sort
  end

  # RFC 9350 section 14.1: no path in 128, no label route; the packet
  # is dropped. Algorithm 0's label and the IP route stay.
  def test_a_label_withdrawn_when_its_prefix_is_cut_off
    converge
    sr(@c, 2, attributes: { 'eth1' => { affinity: [RED] } })
    assert @lab.run_until(60) { !@kernel.labels.key?(16_104) }
    assert @kernel.labels.key?(16_004)
    assert @a.routes.key?([A['4.4.4.4'], 32])
    refute(row[:routes].any? { _1[:prefix] == '4.4.4.4/32' })
    sr(@c, 2)
    assert @lab.run_until(60) { @kernel.labels.key?(16_104) }, 'back with the color gone'
  end

  # A router with a SID for 128 and none for algorithm 0: its own SID
  # for 128 decides the out-label, so PHP, not its block.
  def test_the_next_hops_own_sid_for_the_algorithm
    converge(b_base_index: nil)
    assert_equal [:php, [3]], [@a.sr_labels.entries[16_102].op, @a.sr_labels.entries[16_102].next_hops.map { _1[:out_label] }]
    refute @a.sr_labels.entries.key?(16_002)
  end

  # An index algorithm 0's table already has: prefix_sid_duplicate, and
  # algorithm 0 keeps it.
  def test_an_index_used_by_algorithm_0
    converge(b_index: 3)
    assert_equal 0, @a.sr_labels.entries[16_003].algorithm
    assert_equal '3.3.3.3/32', @a.sr_labels.entries[16_003].fec
    f = @a.sr_labels.findings.find { _1[:name] == 'prefix_sid_duplicate' }
    assert_match(/algorithm 128: the Prefix-SID of 2\.2\.2\.2\/32, already algorithm 0's/, f[:detail])
  end

  # TI-LFA per algorithm (docs/design/ti-lfa-flex-algo.md): a label of
  # 128 has its own backup, on 128's graph. Against a to b, algorithm 0
  # repairs b's label by c and d; 128 cannot, since b to d is red.
  # d's label of 128 leaves by eth1, so eth0 has nothing for it.
  def test_a_backup_per_algorithm
    converge
    @a.ti_lfa = { interfaces: { 'eth0' => :link } }
    backups = @a.ti_lfa_backups.labels
    assert_instance_of TiLfa::Backups::Backup, backups[16_002]
    assert_equal [false, :no_path], [backups[16_102].protected?, backups[16_102].reason]
    refute backups.key?(16_104)
    assert_equal [0, 128], @a.ti_lfa_backups.summaries.map(&:algorithm)
  end

  # docs/design/flex-algo.md, "8. Time": 128's tree is computed on the
  # SPF scheduler (RFC 8405), as algorithm 0's routes are. With a's SPF
  # held 30 s, a change that moves 128's route waits for that run: a color
  # 128 excludes on c's link to d, sent in c's extended link LSA; then
  # the label computations it sets off keep the last tree.
  HELD = { initial: 30, short: 30, long: 30 }.freeze

  def d_by(r = @a) = r.flex_trees[[0, K]].routes[[A['4.4.4.4'], 32]]&.next_hops&.map(&:interface)

  def test_a_color_waits_for_spf
    build(spf: HELD)
    converge(timeout: 300)
    assert @lab.run_until(120) { @a.spf.pending? == false }
    assert_equal ['eth1'], d_by
    sr(@c, 2, attributes: { 'eth1' => { affinity: [RED] } })
    assert @lab.run_until(10) { @a.spf.pending? }, "c's LSA asked a for SPF"
    seen = @lab.loop.clock.now
    @lab.advance(25)
    assert_equal ['eth1'], d_by, '128 still by c, SPF has not run'
    assert @kernel.labels.key?(16_104)
    assert @lab.run_until(30) { d_by.nil? }, 'SPF ran: d is cut off in 128'
    assert_operator @lab.loop.clock.now - seen, :>=, 25
    assert @lab.run_until(10) { !@kernel.labels.key?(16_104) }
  end

  # BFD Down on a's link to c, no TI-LFA: algorithm 0 and 128 both wait
  # for SPF. 128's tree keeps its route by c, whose label route goes as
  # c's neighbor does; SPF finds d cut off in 128.
  def test_bfd_down_waits_for_spf
    build(spf: HELD)
    converge(timeout: 300)
    assert @lab.run_until(120) { @a.spf.pending? == false }
    @segs[1].drop_if { true }
    @a.interfaces['eth1'].neighbors.each_value.first.kill(Bfd::EVENT)
    @lab.advance(25)
    assert @a.spf.pending?
    assert_equal ['eth1'], d_by, '128 still by c'
    assert @lab.run_until(30) { d_by.nil? }
  end
end
