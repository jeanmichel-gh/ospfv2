# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'support/core_lab'

# The extended prefix and extended link LSAs (RFC 7684; docs/design/
# sr-ospf.md, step 3): their codec and reading other routers'.
class TestCoreExtended < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  XP = Core::ExtendedPrefix
  XL = Core::ExtendedLink

  # Each built four ways, against octets worked out from RFC 7684
  # sections 2.1 and 3.1 and RFC 8665 sections 5, 6.1 and 6.2.
  CASES = [
    [XP::PrefixSid, { flags: 0, algorithm: 0, sid: 3 }, '0002000800000000' + '00000003'],
    [XP::PrefixSid, { flags: 0x0c, algorithm: 0, sid: 16_003 }, '000200070c000000' + '003e8300'],
    [XP::Prefix, { route_type: 1, prefix: '10.255.0.3/32', flags: XP::N_FLAG, subs: [{ type: 2, flags: 0, sid: 3 }] },
     '00010014012000400aff0003' + '000200080000000000000003'],
    [XL::AdjSid, { flags: 0x60, weight: 0, sid: 15_001 }, '0002000760000000' + '003a9900'],
    [XL::LanAdjSid, { flags: 0x60, weight: 0, neighbor: '10.255.0.2', sid: 15_000 },
     '0003000b600000000aff0002' + '003a9800'],
    [XL::Link, { link_type: 1, link_id: '10.255.0.2', link_data: '10.0.12.1', subs: [{ type: 2, flags: 0x60, sid: 15_001 }] },
     '000100180100000' + '00aff00020a000c01' + '0002000760000000003a9900']
  ].freeze

  # The link attributes (docs/design/flex-algo.md, PR 1), against octets
  # worked out from RFC 9492 sections 5 and 6, RFC 4203 1.3, RFC 7471
  # 4.1 and 4.2, RFC 3630 2.5.5 and 2.5.9, and RFC 7308 2.1 and 2.2.
  ATTRIBUTE_CASES = [
    [XL::Srlg, { srlgs: [10, 20] }, '000b0008' + '0000000a00000014'],
    [XL::LinkDelay, { flags: 0, delay: 5000 }, '000c0004' + '00001388'],
    [XL::LinkDelay, { flags: XL::LinkDelay::A, delay: 0xffffff }, '000c0004' + '80ffffff'],
    [XL::MinMaxLinkDelay, { flags: 0x80, min: 1000, max: 3000 }, '000d0008' + '800003e8' + '00000bb8'],
    [XL::AdminGroup, { groups: [0, 5, 31] }, '00130004' + '80000021'],
    # Group 32 is the low bit of the second word (RFC 7308 section 2.2).
    [XL::ExtendedAdminGroup, { groups: [0, 32] }, '00140008' + '0000000100000001'],
    [XL::ExtendedAdminGroup, { groups: [1], words: 2 }, '00140008' + '0000000200000000'],
    [XL::TeMetric, { metric: 100 }, '00160004' + '00000064'],
    # X is bit 3 of the SABM (RFC 9350 section 12): 0x10.
    [XL::Asla, { applications: %w[X], subs: [{ type: 22, metric: 100 }] },
     '000a0010' + '04000000' + '10000000' + '0016000400000064'],
    # Zero-length masks: for every application (RFC 9492 section 5).
    [XL::Asla, { subs: [{ type: 19, groups: [0, 5] }] }, '000a000c' + '00000000' + '0013000400000021'],
    [XL::Asla, { applications: %w[R X], udabm: [0], subs: [{ type: 12, delay: 5000 }] },
     '000a0014' + '04040000' + '90000000' + '80000000' + '000c000400001388'],
    [XL::Link, { link_type: 1, link_id: '10.255.0.2', link_data: '10.0.12.1',
                 subs: [{ type: 10, applications: %w[X], subs: [{ type: 22, metric: 100 }] }] },
     '00010020' + '01000000' + '0aff0002' + '0a000c01' + '000a0010040000001000000000160004' + '00000064']
  ].freeze

  # The FAPM (RFC 9350 section 9): algorithm, flags (E, 0x80), 2
  # reserved octets, a 4-octet metric.
  FAPM_CASES = [
    [XP::Fapm, { algorithm: 128, flags: XP::Fapm::E, metric: 20 }, '00030008' + '80800000' + '00000014'],
    [XP::Fapm, { algorithm: 129, metric: 0xffff_ffff }, '00030008' + '81000000' + 'ffffffff'],
    [XP::Prefix, { route_type: 3, prefix: '10.255.0.9/32', subs: [{ type: 3, algorithm: 128, flags: 0x80, metric: 20 }] },
     '00010014' + '03200000' + '0aff0009' + '000300088080000000000014']
  ].freeze

  def test_each_tlv_four_ways
    (CASES + ATTRIBUTE_CASES + FAPM_CASES).each do |klass, fields, hex|
      a = klass.new(**fields)
      assert_equal hex, a.to_shex, klass.name
      assert_equal [a.encode] * 3, [klass.new(a.to_hash), klass.new([hex].pack('H*')), klass.new(a)].map(&:encode), klass.name
    end
  end

  def test_what_they_say
    p = XP::Prefix.new([CASES[2][2]].pack('H*'))
    assert_equal ['10.255.0.3/32', 3, false], [p.prefix_s, p.sids.first.sid, p.sids.first.label?]
    l = XL::Link.new([CASES[5][2]].pack('H*'))
    assert_equal [[1, Addr.to_i('10.255.0.2'), Addr.to_i('10.0.12.1')], [15_001], []],
                 [l.key, l.adj_sids.map(&:sid), l.lan_adj_sids]
    assert XL::AdjSid.new(flags: 0xe0, sid: 1).backup?
  end

  def test_what_link_attributes_say
    hex = ->(i) { [ATTRIBUTE_CASES[i][2]].pack('H*') }
    a = XL::Asla.new(hex.call(10))
    assert_equal [%w[R X], [0], true, 5000], [a.applications, a.udabm_bits, a.flex_algo?, a.attribute(XL::LinkDelay).delay]
    assert_nil a.attribute(XL::TeMetric)
    assert_equal [[0, 5, 31], 0x80000021], XL::AdminGroup.new(hex.call(4)).then { [_1.groups, _1.bits] }
    assert_equal [0, 32], XL::ExtendedAdminGroup.new(hex.call(5)).groups
    assert XL::LinkDelay.new(hex.call(2)).anomalous?
    assert_equal [1000, 3000, true], XL::MinMaxLinkDelay.new(hex.call(3)).then { [_1.min, _1.max, _1.anomalous?] }
    l = XL::Link.new(hex.call(11))
    assert_equal [100], l.aslas.map { _1.attribute(XL::TeMetric).metric }
    assert_equal XL::Asla::SUB_TLVS.keys.sort, [11, 12, 13, 19, 20, 22]
  end

  def test_what_a_fapm_says
    p = XP::Prefix.new([FAPM_CASES[2][2]].pack('H*'))
    f = p.fapms.first
    assert_equal [128, true, 20], [f.algorithm, f.e?, f.metric]
    refute XP::Fapm.new(algorithm: 128, metric: 1).e?
    assert_equal [], p.sids
    # Reserved bits and octets are kept: "ignored at reception" (section 9).
    odd = XP::Fapm.new(['000300088041abcd00000001'].pack('H*'))
    assert_equal({ type: 3, algorithm: 128, flags: 0x41, metric: 1, reserved: 0xabcd }, odd.to_hash)
    assert_equal '000300088041abcd00000001', XP::Fapm.new(odd.to_hash).to_shex
    short = XP::Fapm.new(['0003000480000000'].pack('H*'))
    assert_equal [true, { type: 3, value: '80000000' }], [short.wrong_size?, short.to_hash]
    assert_equal '0003000480000000', XP::Fapm.new(short.to_hash).to_shex
  end

  # Building never validates, and a wrong value goes back as it came:
  # masks of 3 octets (RFC 9492 section 5 says 0, 4 or 8), masks longer
  # than the value, a TE metric of 2 octets, an SRLG with 2 octets left,
  # an attribute ospfd does not read (14, delay variation), an attribute
  # outside ASLA.
  def test_wrong_ones_are_kept
    [
      [XL::Asla, '000a000f' + '03000000' + '100000' + '0016000400000064' + '00'],
      [XL::Asla, '000a0008' + '08000000' + '10000000'],
      [XL::TeMetric, '00160002' + '0064' + '0000'],
      [XL::Srlg, '000b0006' + '0000000a' + '0001' + '0000'],
      [XL::Asla, '000a0010' + '04000000' + '10000000' + '000e0004' + '00000064'],
      [XL::Link, '00010014' + '01000000' + '0aff0002' + '0a000c01' + '0016000400000064']
    ].each do |klass, hex|
      t = klass.new([hex].pack('H*'))
      assert_equal hex, t.to_shex, hex
      assert_equal hex, klass.new(t.to_hash).to_shex, hex
    end
    short = XL::Asla.new(['000a0008' + '08000000' + '10000000'].pack('H*'))
    assert_equal [{ type: 10, short: '0800000010000000' }, []], [short.to_hash, short.subs]
    assert_equal({ type: 22, value: '0064' }, XL::TeMetric.new(['001600020064'].pack('H*')).to_hash)
    assert_instance_of Tlv::Unknown, XL::Asla.new(['000a0010' + '04000000' + '10000000' + '000e0004' + '00000064'].pack('H*')).subs.first
    assert_instance_of XL::TeMetric, XL::Link.new(['00010014010000000aff00020a000c010016000400000064'].pack('H*')).subs.first
    assert_equal({ type: 10, sabm_length: 3, subs: [] }, XL::Asla.new(['000a0007' + '03000000' + '000000' + '00'].pack('H*')).to_hash)
  end

  # FRR 10.5.1's, from CI's interop job (2026-11-27): its loopback with
  # index 2, and its transit link to ospfd, where FRR is the DR and sends
  # LAN Adj-SIDs to 1.1.1.1: 14000 with B (0xe0), 14001 without.
  FRR_PREFIX = '000100140120004002020202000200080000000000000002'
  FRR_LINK = '0001002c020000000a000c020a000c020003000be0000000010101010036b0000003000b60000000010101010036b100'

  def test_frr_s_octets_unchanged
    p = XP::Body.new([FRR_PREFIX].pack('H*'))
    assert_equal [FRR_PREFIX], [p.to_shex]
    assert_equal [['2.2.2.2/32', XP::N_FLAG, 2]], p.prefixes.map { [_1.prefix_s, _1.flags, _1.sids.first.sid] }
    l = XL::Body.new([FRR_LINK].pack('H*'))
    assert_equal FRR_LINK, l.to_shex
    link = l.links.first
    assert_equal [2, '10.0.12.2', '10.0.12.2'], [link.link_type, Addr.to_s(link.link_id), Addr.to_s(link.link_data)]
    assert_equal [[14_000, true, '1.1.1.1'], [14_001, false, '1.1.1.1']],
                 link.lan_adj_sids.map { [_1.sid, _1.backup?, Addr.to_s(_1.neighbor)] }
  end

  # One of RFC 7684's experimental sub-TLV types (32768); it was the
  # FAPM (3) until flex-algo's step 3 decoded it.
  def test_an_unknown_sub_tlv_is_kept
    other = [32_768, 8, 128, 0, 0, 0, 10].pack('nnC4N')
    octets = XP::Body.new(tlvs: [XP::Prefix.new(prefix: '10.255.0.3/32', subs: [])]).encode
    raw = [1, 8 + other.bytesize].pack('nn') + octets.byteslice(4, 8) + other
    b = XP::Body.new(raw)
    assert_equal raw, b.encode
    assert_instance_of Tlv::Unknown, b.prefixes.first.subs.first
    assert_equal raw, XP::Body.new(b.to_hash).encode
  end

  # ---- reading

  def pair(policy: :rfc)
    @lab = CoreLab.new
    seg = @lab.segment
    @a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    @b = Instance.new(router_id: '2.2.2.2', loop: @lab.loop, receive_policy: policy)
    @b.add_interface(name: 'eth0', address: '10.0.12.2/30', type: :p2p, transport: Transport::Loopback.new(seg, '10.0.12.2'))
    [@a, @b].each { _1.opaque = true }
    @lab.start
    @b.start
    assert @lab.run_until(60) { @lab.full?(@a, @b) }
  end

  # LSAs from 9.9.9.9, a router behind a, received by b.
  def receive(*lsas)
    @b.receive_update(@lab.neighbor(@b, '1.1.1.1'), Wire::LinkStateUpdate.new(lsas: lsas))
  end

  def prefix_lsa(oid, index, flags: 0)
    body = XP::Body.new(tlvs: [XP::Prefix.new(prefix: '9.9.9.9/32', flags: XP::N_FLAG,
                                              subs: [XP::PrefixSid.new(flags: flags, sid: index)])]).encode
    Lsa.build(type: 10, ls_id: (7 << 24) | oid, advr: '9.9.9.9', seq: Lsa::INITIAL_SEQ, body: body, options: 0x42)
  end

  def test_the_lowest_opaque_id_wins
    pair
    receive(prefix_lsa(5, 50), prefix_lsa(2, 20))
    r = @b.extended_prefixes(0)['9.9.9.9']
    assert_equal [2, [20]], r[:prefixes]['9.9.9.9/32'].values_at(:opaque_id).push(r[:prefixes]['9.9.9.9/32'][:sids].map { _1[:sid] })
    assert_equal [], r[:findings]
  end

  def test_a_sid_with_v_and_l_unequal_is_left_out
    pair
    receive(prefix_lsa(1, 9, flags: XP::PrefixSid::V))
    r = @b.extended_prefixes(0)['9.9.9.9']
    assert_equal [], r[:prefixes]['9.9.9.9/32'][:sids]
    assert_equal ['prefix_sid_vl_invalid'], r[:findings].map { _1[:name] }
  end

  def test_one_prefix_twice_in_one_lsa
    pair
    receive(Fault.lsa(:prefix_tlv_twice, router_id: '9.9.9.9'))
    r = @b.extended_prefixes(0)['9.9.9.9']
    assert_equal [9], r[:prefixes]['9.9.9.9/32'][:sids].map { _1[:sid] }, 'the first is used'
    assert_equal ['prefix_tlv_twice'], r[:findings].map { _1[:name] }
  end

  def test_two_link_tlvs_in_one_lsa
    pair
    receive(Fault.lsa(:link_tlv_twice, router_id: '9.9.9.9'))
    r = @b.extended_links(0)['9.9.9.9']
    assert_equal [['10.255.0.7', [15_000]]], r[:links].map { [_1[:link_id], _1[:adj_sids].map { |s| s[:sid] }] }
    assert_equal ['link_tlv_twice'], r[:findings].map { _1[:name] }
  end

  def test_two_link_tlvs_under_strict
    pair(policy: :strict)
    receive(Fault.lsa(:link_tlv_twice, router_id: '9.9.9.9'))
    assert_equal [], @b.extended_links(0)['9.9.9.9'][:links], 'strict: the LSA is ignored'
  end

  def test_detail_decodes_them
    pair
    receive(prefix_lsa(1, 9))
    l = @b.areas[0].lsdb[[10, (7 << 24) | 1, Addr.to_i('9.9.9.9')]]
    d = l.detail
    assert_equal [7, 1, '9.9.9.9/32', 9], [d[:opaque_type], d[:opaque_id], d[:tlvs][0][:prefix], d[:tlvs][0][:sub_tlvs][0][:index]]
  end
end
