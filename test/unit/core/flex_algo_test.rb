# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'support/core_lab'

# Flex-algo selection and participation (docs/design/flex-algo.md, step
# 4, "Selection", "Participation while ospfd runs", "Origination"): the
# winning FAD per area (RFC 9350 section 5.3), whether ospfd takes part,
# SR-Algorithm and the Prefix-SIDs it sends for it. On the fake clock.
#
#   1.1.1.1 --p2p-- 2.2.2.2, each with its router ID on a passive /32
class TestCoreFlexAlgo < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  RI = RouterInformation
  XP = ExtendedPrefix
  SR = { srgb: [16_000, 8_000], srlb: [15_000, 1_000] }.freeze
  DEF = { metric_type: 1, priority: 10, exclude_any: [1], include_any: [], include_all: [], exclude_srlg: [] }.freeze

  def setup
    @lab = CoreLab.new
    seg = @lab.segment
    @a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }], [:passive, '1.1.1.1/32'])
    @b = @lab.router('2.2.2.2', [seg, '10.0.12.2/30', { type: :p2p }], [:passive, '2.2.2.2/32'])
    [@a, @b].each { _1.opaque = true }
  end

  def sr(r, index, flex_algo = {}) = r.segment_routing = SR.merge(index: index, flex_algo: flex_algo)

  def up
    @lab.start
    assert @lab.run_until(60) { @lab.full?(@a, @b) }
    settle
  end

  def settle = @lab.advance(OSPFv2::MinLSInterval + 1)

  # What +r+ holds of +of+'s RI LSA: its SR-Algorithm and FAD algorithms.
  def ri_of(r, of)
    l = r.areas[0].lsdb[[10, Instance::RI_ID, Addr.to_i(of)]] or return nil
    b = RI::Body.new(l.body)
    [b.algorithms, b.fads.map(&:algorithm)]
  end

  # The Prefix-SIDs +r+ holds on +of+'s /32: [algorithm, index].
  def sids_of(r, of) = r.extended_prefixes(0).dig(of, :prefixes, "#{of}/32", :sids).to_a.map { [_1[:algorithm], _1[:sid]] }

  def row(r, n, area = 0) = r.flex_algo(area)[n]

  # RFC 9350 section 5.3: one FAD, from a; both take part and pick it.
  def test_both_take_part_in_the_one_definition
    sr(@a, 1, { 128 => { participate: true, index: 101, definition: DEF } })
    sr(@b, 2, { 128 => { participate: true, index: 102, definition: nil } })
    up
    [@a, @b].each do |r|
      x = row(r, 128)
      assert_equal [true, nil, '1.1.1.1'], [x[:participating], x[:reason], x[:winner][:router_id]], r.router_id_s
      assert_equal({ router_id: '1.1.1.1', self: r.equal?(@a), scope: 'area', priority: 10, metric_type: 'delay', calc_type: 0,
                     exclude_any: [1], include_any: [], include_all: [], exclude_srlg: [], flags: [] }, x[:winner])
      assert_equal [{ router_id: '1.1.1.1', priority: 10 }], x[:candidates]
    end
    assert_equal [[0, 128], [128]], ri_of(@b, '1.1.1.1'), 'a sends SR-Algorithm with 128, and its FAD'
    assert_equal [[0, 128], []], ri_of(@a, '2.2.2.2'), 'b takes part with no FAD of its own'
    assert_equal [[0, 1], [128, 101]], sids_of(@b, '1.1.1.1')
    assert_equal [[0, 2], [128, 102]], sids_of(@a, '2.2.2.2')
  end

  # Highest priority wins, then highest router ID; the winner first among
  # the candidates.
  def test_priority_then_router_id
    sr(@a, 1, { 128 => { participate: true, index: nil, definition: DEF.merge(priority: 20) } })
    sr(@b, 2, { 128 => { participate: true, index: nil, definition: DEF.merge(priority: 10, metric_type: 2) } })
    up
    assert_equal [['1.1.1.1', 20], ['1.1.1.1', 20]], [@a, @b].map { [row(_1, 128)[:winner][:router_id], row(_1, 128)[:winner][:priority]] }
    assert_equal [{ router_id: '1.1.1.1', priority: 20 }, { router_id: '2.2.2.2', priority: 10 }], row(@b, 128)[:candidates]
    settle
    sr(@a, 1, { 128 => { participate: true, index: nil, definition: DEF.merge(priority: 10) } })
    assert @lab.run_until(30) { row(@a, 128)[:winner][:router_id] == '2.2.2.2' && row(@b, 128)[:winner][:router_id] == '2.2.2.2' },
           'a tie: the highest router ID'
    assert_equal 'te', row(@a, 128)[:winner][:metric_type]
  end

  # Section 5.3: a winner ospfd does not support, or none: it stops taking
  # part, and says why. Here a third router's FAD, priority 255, with M
  # (decision 5: no M until step 9).
  def test_an_unsupported_winner_stops_participation
    sr(@a, 1, { 128 => { participate: true, index: 101, definition: DEF } })
    sr(@b, 2, { 128 => { participate: true, index: 102, definition: nil } })
    up
    m = RI::Fad.new(algorithm: 128, priority: 255, subs: [RI::FadFlags.new(flags: %w[M])])
    inject(m)
    assert @lab.run_until(30) { !row(@b, 128)[:participating] && ri_of(@a, '2.2.2.2')&.first == [0] }
    x = row(@b, 128)
    assert_equal ['M flag', '9.9.9.9', ['M']], [x[:reason], x[:winner][:router_id], x[:winner][:flags]]
    assert_equal ['fad_unsupported'], x[:findings].map { _1[:name] }
    assert_equal [[0, 2]], sids_of(@a, '2.2.2.2'), 'its Prefix-SID for 128 withdrawn'
    assert @lab.run_until(30) { ri_of(@b, '1.1.1.1') == [[0], [128]] }, 'a stops too, and still sends its FAD'
    assert_equal [[0, 1]], sids_of(@b, '1.1.1.1')
    ev = @b.events.select { _1.kind == :flex_algo }.last
    assert_equal({ area: '0.0.0.0', algorithm: 128, participating: false, winner: '9.9.9.9', reason: 'M flag' }, ev.data)

    { RI::Fad.new(algorithm: 128, priority: 255, calc_type: 1) => 'unsupported definition: calculation type 1',
      RI::Fad.new(algorithm: 128, priority: 255, metric_type: 3) => 'unsupported definition: metric type 3',
      RI::Fad.new(algorithm: 128, priority: 255, subs: [RI::FadFlags.new(bits: [9])]) => 'unsupported definition: flag bit 9',
      RI::Fad.new(algorithm: 128, priority: 255, subs: [Tlv::Unknown.new(type: 9, value: '00000000')]) =>
        'unsupported definition: sub-TLV 9' }.each do |fad, why|
      inject(fad)
      assert @lab.run_until(30) { row(@b, 128)[:reason] == why }, why
    end
    inject(RI::Fad.new(algorithm: 128, priority: 255))
    assert @lab.run_until(30) { row(@b, 128)[:participating] && ri_of(@a, '2.2.2.2')&.first == [0, 128] }, 'a fixed winner: back'
    assert_equal [[0, 2], [128, 102]], sids_of(@a, '2.2.2.2')
  end

  def test_no_definition_anywhere
    sr(@a, 1, { 129 => { participate: true, index: 101, definition: nil } })
    sr(@b, 2)
    up
    x = row(@a, 129)
    assert_equal [false, 'no FAD', nil, []], x.values_at(:participating, :reason, :winner, :candidates)
    assert_equal [[0], []], ri_of(@b, '1.1.1.1')
    assert_equal [[0, 1]], sids_of(@b, '1.1.1.1')
    assert_equal({}, @b.flex_algo(0), 'a router not configured for N lists nothing for it')
  end

  # "Participation while ospfd runs": no-participate drops N from
  # SR-Algorithm and its SIDs, ignores the FADs received, and still sends
  # our own; taking it away brings it all back.
  def test_no_participate_while_running
    sr(@a, 1, { 128 => { participate: true, index: 101, definition: DEF } })
    sr(@b, 2, { 128 => { participate: true, index: 102, definition: nil } })
    up
    sr(@a, 1, { 128 => { participate: false, index: 101, definition: DEF } })
    assert @lab.run_until(30) { ri_of(@b, '1.1.1.1')&.first == [0] }
    x = row(@a, 128)
    assert_equal [false, 'not configured to participate'], x.values_at(:participating, :reason)
    refute x.key?(:winner), 'no winner without participation (isis P2)'
    assert_equal [128], ri_of(@b, '1.1.1.1')[1], 'its FAD is still sent'
    assert_equal [[0, 1]], sids_of(@b, '1.1.1.1')
    assert row(@b, 128)[:participating], 'b still takes part, on a\'s FAD'
    settle
    sr(@a, 1, { 128 => { participate: true, index: 101, definition: DEF } })
    assert @lab.run_until(30) { ri_of(@b, '1.1.1.1')&.first == [0, 128] && sids_of(@b, '1.1.1.1').size == 2 }
    settle
    sr(@a, 1)
    assert @lab.run_until(30) { ri_of(@b, '1.1.1.1') == [[0], []] }, 'flex-algorithm removed: no FAD, no 128'
    assert_equal({}, @a.flex_algo(0))
    ev = @a.events.select { _1.kind == :flex_algo }.last
    assert_equal [128, false, 'not configured'], ev.data.values_at(:algorithm, :participating, :reason)
  end

  # Section 5.2: of one router's FADs for N, area scope before AS scope,
  # then the smallest opaque ID; a type 11's originator must be reachable.
  # 3.3.3.3, behind b, has opaque off: SPF reaches it, and the RI LSAs
  # sent in its name never reach it to be flushed.
  def test_scope_and_opaque_id
    seg = @lab.segment
    @b.add_interface(name: 'eth9', address: '10.0.23.1/30', type: :p2p, transport: Transport::Loopback.new(seg, '10.0.23.1'))
    c = @lab.router('3.3.3.3', [seg, '10.0.23.2/30', { type: :p2p }])
    sr(@a, 1, { 128 => { participate: true, index: nil, definition: nil } })
    sr(@b, 2)
    up
    assert @lab.run_until(60) { @lab.full?(@b, c) && @a.routes.key?([Addr.to_i('10.0.23.0'), 30]) }
    inject(RI::Fad.new(algorithm: 128, priority: 50), type: 11, advr: '3.3.3.3', oid: 0)
    assert @lab.run_until(30) { row(@a, 128)[:winner]&.dig(:scope) == 'as' }, 'an AS-scoped FAD from a reachable router'
    assert_equal 50, row(@a, 128)[:winner][:priority]
    inject(RI::Fad.new(algorithm: 128, priority: 40), type: 10, advr: '3.3.3.3', oid: 7)
    assert @lab.run_until(30) { row(@a, 128)[:winner]&.dig(:scope) == 'area' }
    assert_equal 40, row(@a, 128)[:winner][:priority], 'area scope first, whatever the priority'
    inject(RI::Fad.new(algorithm: 128, priority: 30), type: 10, advr: '3.3.3.3', oid: 5)
    assert @lab.run_until(30) { row(@a, 128)[:winner][:priority] == 30 }, 'the smallest opaque ID'
    inject(RI::Fad.new(algorithm: 128, priority: 90), type: 11, advr: '9.9.9.9', oid: 0)
    @lab.advance(5)
    assert_equal ['3.3.3.3', 30], row(@a, 128)[:winner].values_at(:router_id, :priority), '9.9.9.9 is not reachable'
  end

  # The findings act under the receive policy: a FAD a finding ignores is
  # no candidate.
  def test_findings_under_the_policy
    sr(@a, 1, { 128 => { participate: true, index: nil, definition: DEF } })
    sr(@b, 2)
    up
    two = [RI::Fad.new(algorithm: 128, priority: 99), RI::Fad.new(algorithm: 128, priority: 1)]
    inject(*two)
    assert @lab.run_until(30) { row(@a, 128)[:winner][:router_id] == '9.9.9.9' }
    assert_equal 99, row(@a, 128)[:winner][:priority], 'the first of two (5.2)'
    assert_include row(@a, 128)[:findings].map { _1[:name] }, 'fad_twice'
    ragged = RI::Fad.new(algorithm: 128, priority: 99, subs: [RI::FadExcludeSrlg.new(srlgs: [1], rest: '0001')])
    inject(ragged)
    assert @lab.run_until(30) { row(@a, 128)[:winner][:router_id] == '1.1.1.1' }, 'rfc: fad_length ignores it'
    assert_equal ['fad_length'], row(@a, 128)[:findings].map { _1[:name] }
  end

  def test_strict_ignores_both_and_lenient_reads_the_words
    { strict: ['1.1.1.1', [RI::Fad.new(algorithm: 128, priority: 99), RI::Fad.new(algorithm: 128, priority: 1)]],
      lenient: ['9.9.9.9', [RI::Fad.new(algorithm: 128, priority: 99, subs: [RI::FadExcludeSrlg.new(srlgs: [1], rest: '0001')])]] }
      .each do |policy, (winner, fads)|
      lab = CoreLab.new
      seg = lab.segment
      a = Instance.new(router_id: '1.1.1.1', loop: lab.loop, receive_policy: policy)
      a.add_interface(name: 'eth0', address: '10.0.12.1/30', type: :p2p, transport: Transport::Loopback.new(seg, '10.0.12.1'))
      b = lab.router('2.2.2.2', [seg, '10.0.12.2/30', { type: :p2p }])
      [a, b].each { _1.opaque = true }
      a.segment_routing = SR.merge(flex_algo: { 128 => { participate: true, index: nil, definition: DEF } })
      a.start
      lab.start
      assert lab.run_until(60) { lab.full?(a, b) }
      body = RI::Body.new(tlvs: [RI::Capabilities.new(bits: 0), RI::SrAlgorithm.new(algorithms: [0])] + fads).encode
      lsa = Lsa.build(type: 10, ls_id: '4.0.0.0', advr: '9.9.9.9', seq: 0x8000_0001, body: body, options: 0x42)
      a.receive_update(lab.neighbor(a, '2.2.2.2'), Wire::LinkStateUpdate.new(lsas: [lsa]))
      # The selection waits for SPF (flex-algo.md, "8. Time"): at most
      # RFC 8405's long delay, 5 s.
      lab.advance(6)
      assert_equal winner, a.flex_algo(0)[128][:winner][:router_id], policy.to_s
    end
  end

  private

  # An RI LSA from +advr+ (9.9.9.9 by default, unreachable), sent to a
  # and b through each other, with +fads+; each call a newer instance,
  # past MinLSArrival (RFC 2328 13 (5a)).
  def inject(*fads, type: 10, advr: '9.9.9.9', oid: 0)
    @lab.advance(OSPFv2::MinLSArrival)
    @seq = (@seq || 0x8000_0001) + 1
    body = RI::Body.new(tlvs: [RI::Capabilities.new(bits: 0), RI::SrAlgorithm.new(algorithms: [0, 128])] + fads).encode
    lsa = Lsa.build(type: type, ls_id: Addr.to_s((4 << 24) | oid), advr: advr, seq: @seq, body: body, options: 0x42)
    [@a, @b].each { |r| r.receive_update(@lab.neighbor(r, r.equal?(@a) ? '2.2.2.2' : '1.1.1.1'), Wire::LinkStateUpdate.new(lsas: [lsa])) }
  end
end
