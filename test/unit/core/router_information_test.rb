# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'support/core_lab'

# The Router Information LSA (RFC 7770; docs/design/sr-ospf.md, step 2):
# its codec, ospfd's own in each area, and reading other routers'.
class TestCoreRouterInformation < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  RI = Core::RouterInformation
  A = ->(s) { Addr.to_i(s) }

  # ---- the codec

  # Each TLV built four ways, and its octets, worked out from RFC 8665
  # sections 2.1, 3.1 to 3.3 and RFC 7770 section 2.4.
  CASES = [
    [RI::Capabilities, { bits: 0x1000_0000 }, '0001000410000000'],
    [RI::SrAlgorithm, { algorithms: [0] }, '0008000100000000'],
    [RI::SrAlgorithm, { algorithms: [0, 1] }, '0008000200010000'],
    [RI::SidLabelRange, { first: 16_000, size: 8_000 }, '0009000c001f4000000100030' + '03e8000'],
    [RI::Srlb, { first: 15_000, size: 1_000 }, '000e000c0003e8000001000300' + '3a9800'],
    [RI::SidLabel, { sid: 16_000 }, '0001000300' + '3e8000']
  ].freeze

  def test_each_tlv_four_ways
    CASES.each do |klass, fields, hex|
      a = klass.new(**fields)
      assert_equal hex, a.to_shex, klass.name
      b = klass.new(a.to_hash)
      c = klass.new([hex].pack('H*'))
      d = klass.new(a)
      assert_equal [a.encode] * 3, [b, c, d].map(&:encode), klass.name
      assert_equal a, c
    end
  end

  # The FAD (RFC 9350 section 5.2) and its sub-TLVs (section 7), against
  # octets worked out from the RFC's figures. Admin groups are numbered
  # as RFC 7308 section 2.2 numbers them; M is bit 0, 0x80 of the first
  # octet (7.4).
  FAD_CASES = [
    [RI::Fad, { algorithm: 129, priority: 128 }, '00100004' + '81000080'],
    [RI::Fad, { algorithm: 128, metric_type: 'delay', priority: 200,
                subs: [{ type: 1, groups: [1] }, { type: 4, flags: %w[M] }, { type: 5, srlgs: [10] }] },
     '0010001c' + '800100c8' + '0001000400000002' + '0004000480000000' + '000500040000000a'],
    [RI::Fad, { algorithm: 130, metric_type: 'te', calc_type: 0, priority: 0 }, '00100004' + '82020000'],
    [RI::FadExcludeAdminGroup, { groups: [0, 32] }, '00010008' + '0000000100000001'],
    [RI::FadIncludeAnyAdminGroup, { groups: [0, 32] }, '00020008' + '0000000100000001'],
    [RI::FadIncludeAllAdminGroup, { groups: [5] }, '00030004' + '00000020'],
    [RI::FadFlags, { flags: %w[M] }, '00040004' + '80000000'],
    [RI::FadFlags, {}, '00040004' + '00000000'],
    [RI::FadFlags, { bits: [33] }, '00040008' + '00000000' + '40000000'],
    [RI::FadExcludeSrlg, { srlgs: [10, 20] }, '00050008' + '0000000a00000014']
  ].freeze

  def test_each_fad_tlv_four_ways
    FAD_CASES.each do |klass, fields, hex|
      a = klass.new(**fields)
      assert_equal hex, a.to_shex, "#{klass.name} #{fields}"
      assert_equal [a.encode] * 3, [klass.new(a.to_hash), klass.new([hex].pack('H*')), klass.new(a)].map(&:encode), klass.name
    end
  end

  def test_what_a_fad_says
    f = RI::Fad.new([FAD_CASES[1][2]].pack('H*'))
    assert_equal [128, 1, 'delay', 0, 200, true], [f.algorithm, f.metric_type, f.metric_name, f.calc_type, f.priority, f.m?]
    assert_equal [[1], [10]], [f.sub(RI::FadExcludeAdminGroup).groups, f.sub(RI::FadExcludeSrlg).srlgs]
    assert_nil f.sub(RI::FadIncludeAnyAdminGroup)
    assert_equal({ type: 16, algorithm: 128, metric_type: 'delay', calc_type: 0, priority: 200,
                   subs: [{ type: 1, groups: [1] }, { type: 4, flags: ['M'] }, { type: 5, srlgs: [10] }] }, f.to_hash)
    refute RI::Fad.new(algorithm: 128).m?, 'no flags sub-TLV: every bit 0 (7.4)'
    assert_equal 'unknown metric 9', RI::Fad.new(algorithm: 128, metric_type: 9).then { "unknown metric #{_1.metric_name}" }
    assert_equal [0, 33], RI::FadFlags.new(bits: [0, 33]).bits
    body = RI::Body.new(RI.build(algorithms: [0, 128]).encode + f.encode + RI::Fad.new(algorithm: 129).encode)
    assert_equal [128, 129], body.fads.map(&:algorithm)
  end

  # Building never validates, and a wrong one goes back as it came: a FAD
  # of 2 octets, flags of 1 octet and of 4 with bit 9 (unknown), an SRLG
  # list of 6 octets, an exclude admin group twice, an unknown sub-TLV.
  def test_wrong_fads_are_kept
    [
      '00100002' + '8000' + '0000',
      '0010000c' + '80000080' + '00040001' + '80000000',
      '0010000c' + '80000080' + '00040004' + '00400000',
      '00100010' + '80000080' + '00050006' + '0000000a0001' + '0000',
      '00100014' + '80000080' + '0001000400000002' + '0001000400000004',
      '0010000c' + '80000080' + '00090004' + '01020304'
    ].each do |hex|
      t = RI::Fad.new([hex].pack('H*'))
      assert_equal hex, t.to_shex, hex
      assert_equal hex, RI::Fad.new(t.to_hash).to_shex, hex
    end
    assert_equal({ type: 16, short: '8000' }, RI::Fad.new(['001000028000' + '0000'].pack('H*')).to_hash)
    assert_equal({ type: 4, flags: ['M'], length: 1 }, RI::FadFlags.new(['0004000180000000'].pack('H*')).to_hash)
    assert_equal({ type: 4, flags: [], bits: [9] }, RI::FadFlags.new(['0004000400400000'].pack('H*')).to_hash)
    assert_instance_of Tlv::Unknown, RI::Fad.new(['0010000c800000800009000401020304'].pack('H*')).subs.first
  end

  def test_a_range_keeps_its_sub_tlvs
    r = RI::SidLabelRange.new(size: 100, subs: [{ type: 1, sid: 100 }, { type: 1, sid: 200 }])
    assert_equal [100, 2], [r.first, r.sid_labels]
    assert_equal r, RI::SidLabelRange.new(r.encode)
  end

  # An unknown TLV, one of RFC 7770's experimental types (32768) here,
  # is kept and sent back unchanged (RFC 7770 section 2.3). It was the
  # FAD (16) until flex-algo's step 3 decoded it.
  def test_an_unknown_tlv_is_kept
    other = [32_768, 4, 128, 0, 0, 0].pack('nnC4')
    body = RI.build(algorithms: [0]).encode + other
    b = RI::Body.new(body)
    assert_equal body, b.encode
    u = b.tlvs.last
    assert_instance_of Tlv::Unknown, u
    assert_equal({ type: 32_768, value: '80000000' }, u.to_hash)
    assert_equal body, RI::Body.new(b.to_hash).encode
    assert_equal body, RI::Body.new(b).encode
  end

  # FRR 10.5.1's RI octets, from CI's interop job (2026-11-27): its
  # SR-Algorithm TLV is padded with 0xff, which RFC 7770 section 2.3
  # allows ("undefined bits"). They go through the codec unchanged.
  FRR_RI = '00010004100000000008000100ffffff0009000c001f40000001000300465000000e000c0003e800000100030036b000'

  def test_frr_s_octets_unchanged
    octets = [FRR_RI].pack('H*')
    b = RI::Body.new(octets)
    assert_equal octets, b.encode
    assert_equal octets, RI::Body.new(b).encode
    assert_equal [0x1000_0000, [0], [18_000, 8_000], [14_000, 1_000]],
                 [b.capabilities, b.algorithms, *[RI::SidLabelRange, RI::Srlb].map { |k| b.ranges(k).map { [_1.first, _1.size] }.first }]
    assert_equal '0008000100000000', RI::SrAlgorithm.new(algorithms: [0]).to_shex, 'built: zeros'
  end

  # RFC 8665 section 3.2's example: three ranges, kept in their order.
  def test_ranges_keep_their_order
    b = RI.build(algorithms: [0], srgb: [[100, 100], [1000, 100], [500, 100]])
    assert_equal [[100, 100], [1000, 100], [500, 100]], RI::Body.new(b.encode).ranges(RI::SidLabelRange).map { [_1.first, _1.size] }
  end

  def test_a_tlv_past_its_end
    assert_raise(Tlv::Error) { RI::Body.new([8, 9, 0].pack('nnC')) }
  end

  # ---- ours, in each area

  def pair
    @lab = CoreLab.new
    seg = @lab.segment
    @a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    @b = @lab.router('2.2.2.2', [seg, '10.0.12.2/30', { type: :p2p }])
    [@a, @b].each { _1.opaque = true }
    @lab.start
    assert @lab.run_until(60) { @lab.full?(@a, @b) }
  end

  def ri_of(r, advr) = r.areas[0].lsdb[[10, Instance::RI_ID, A[advr]]]

  def test_one_per_area_while_opaque_is_on
    pair
    assert @lab.run_until(30) { ri_of(@b, '1.1.1.1') }
    l = ri_of(@b, '1.1.1.1')
    assert_equal [{ type: 1, bits: 0 }], RI::Body.new(l.body).to_hash[:tlvs], 'no capability bits, no SR yet'
    assert_equal({ opaque_type: 4, opaque_id: 0, tlvs: [{ type: 1, name: 'informational-capabilities', bits: [] }] }, l.detail)
    # The flush must come MinLSArrival after the LSA, or b discards it
    # (RFC 2328 13 (5a)) and keeps the LSA until MaxAge.
    @lab.advance(OSPFv2::MinLSArrival)
    @a.opaque = false
    assert @lab.run_until(60) { ri_of(@b, '1.1.1.1').nil? }
  end

  def test_sr_capabilities_are_sent_and_read
    pair
    @a.sr_capabilities = { algorithms: [0], srgb: [[16_000, 8_000]], srlb: [[15_000, 1_000]] }
    assert @lab.run_until(30) { @b.router_information(0).dig('1.1.1.1', :algorithms) }
    assert_equal({ router_id: '1.1.1.1', capabilities: 0, algorithms: [0], srgb: [[16_000, 8_000]], srlb: [[15_000, 1_000]],
                   findings: [] }, @b.router_information(0)['1.1.1.1'])
    assert_nil @b.router_information(0).dig('2.2.2.2', :algorithms), 'b has no SR: not SR capable'
  end

  # An RI as the catalog builds it, from 9.9.9.9, a router behind a,
  # received by b. Not from a itself: a would put its own back.
  def receive(name, **ctx)
    lsa = Fault.lsa(name, router_id: '9.9.9.9', seq: Lsa::INITIAL_SEQ + 5, **ctx)
    @b.receive_update(@lab.neighbor(@b, '1.1.1.1'), Wire::LinkStateUpdate.new(lsas: [lsa]))
    @b.router_information(0)['9.9.9.9']
  end

  def test_two_sr_algorithm_tlvs_the_first_is_used
    pair
    r = receive(:sr_algorithm_twice)
    assert_equal [0], r[:algorithms]
    assert_equal ['sr_algorithm_twice'], r[:findings].map { _1[:name] }
  end

  def test_two_sr_algorithm_tlvs_under_strict
    @lab = CoreLab.new
    seg = @lab.segment
    @a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    @b = Instance.new(router_id: '2.2.2.2', loop: @lab.loop, receive_policy: :strict)
    @b.add_interface(name: 'eth0', address: '10.0.12.2/30', type: :p2p, transport: Transport::Loopback.new(seg, '10.0.12.2'))
    [@a, @b].each { _1.opaque = true }
    @lab.start
    @b.start
    assert @lab.run_until(60) { @lab.full?(@a, @b) }
    assert_nil receive(:sr_algorithm_twice)[:algorithms], 'strict: the router is left out of SR'
  end

  def test_ranges_a_finding_ignores_are_left_out
    pair
    assert_equal [], receive(:sid_label_range_zero)[:srgb]
    assert_equal [[15_000, 1_000]], @b.router_information(0)['9.9.9.9'][:srlb]
    @lab.advance(OSPFv2::MinLSArrival)
    assert_equal [], receive(:range_two_sid_labels, seq: Lsa::INITIAL_SEQ + 6)[:srgb]
    @lab.advance(OSPFv2::MinLSArrival)
    assert_equal [], receive(:srlb_range_zero, seq: Lsa::INITIAL_SEQ + 7)[:srlb]
  end

  # RFC 7684 section 5 and RFC 8665 section 9: not stored, counted.
  def test_a_malformed_one_is_dropped
    pair
    stored = ri_of(@b, '1.1.1.1')
    lsa = Fault.lsa(:tlv_overrun, router_id: '1.1.1.1')
    @b.receive_update(@lab.neighbor(@b, '1.1.1.1'), Wire::LinkStateUpdate.new(lsas: [lsa]))
    assert_equal 1, @b.interfaces['eth0'].stats[:finding_tlv_overrun]
    assert_nil @b.areas[0].lsdb[lsa.key]
    assert_equal stored, ri_of(@b, '1.1.1.1')
  end

  def test_ours_is_not_set_by_hand
    pair
    e = assert_raise(ArgumentError) { @a.opaque_lsas = [{ type: 10, area: '0.0.0.0', opaque_type: 4, opaque_id: 0, body: '' }] }
    assert_match(/ospfd's own/, e.message)
  end
end
