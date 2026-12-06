# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'

# show.database's detail for opaque LSAs, in the shape
# docs/design/sr-ospf.md's "Answers for routescope", answer 2, gives.
class TestCoreOpaqueDetail < Test::Unit::TestCase
  include OSPFv2::Core
  D = OpaqueDetail

  # FRR 10.5.1's RI (router_information_test.rb): TE support set, bit 3.
  FRR_RI = '00010004100000000008000100ffffff0009000c001f40000001000300465000000e000c0003e800000100030036b000'

  def test_router_information
    assert_equal({ tlvs: [
                   { type: 1, name: 'informational-capabilities', bits: ['traffic-engineering'] },
                   { type: 8, name: 'sr-algorithm', algorithms: [0] },
                   { type: 9, name: 'sid-label-range', size: 8000, label: 18_000 },
                   { type: 14, name: 'srlb', size: 1000, label: 14_000 }
                 ] }, D.of(4, [FRR_RI].pack('H*')))
  end

  # As answer 2's example: 10.255.0.1/32, N, index 1.
  def test_extended_prefix
    body = ExtendedPrefix::Body.new(tlvs: [ExtendedPrefix::Prefix.new(
      prefix: '10.255.0.1/32', flags: ExtendedPrefix::N_FLAG, subs: [ExtendedPrefix::PrefixSid.new(sid: 1)]
    )]).encode
    assert_equal({ tlvs: [{ type: 1, name: 'extended-prefix', route_type: 1, prefix: '10.255.0.1/32', af: 0, flags: ['N'],
                            sub_tlvs: [{ type: 2, name: 'prefix-sid', flags: [], mt_id: 0, algorithm: 0, index: 1 }] }] },
                 D.of(7, body))
  end

  # As answer 2's example: p2p, V and L, label 15000; and a LAN Adj-SID.
  def test_extended_link
    link = ExtendedLink::Link.new(link_type: 1, link_id: '10.255.0.2', link_data: '10.0.12.1', subs: [
                                    ExtendedLink::AdjSid.new(flags: 0x60, sid: 15_000),
                                    ExtendedLink::LanAdjSid.new(flags: 0xe0, sid: 15_001, neighbor: '10.255.0.4')
                                  ])
    assert_equal({ tlvs: [{ type: 1, name: 'extended-link', link_type: 'p2p', link_id: '10.255.0.2', link_data: '10.0.12.1',
                            sub_tlvs: [
                              { type: 2, name: 'adj-sid', flags: %w[V L], mt_id: 0, weight: 0, label: 15_000 },
                              { type: 3, name: 'lan-adj-sid', flags: %w[B V L], mt_id: 0, weight: 0, neighbor: '10.255.0.4',
                                label: 15_001 }
                            ] }] }, D.of(8, ExtendedLink::Body.new(tlvs: [link]).encode))
  end

  # The link attributes (docs/design/flex-algo.md, "Wire format"), each
  # under its registry name.
  def test_link_attributes
    xl = ExtendedLink
    asla = xl::Asla.new(applications: %w[X], udabm: [1], subs: [
                          xl::Srlg.new(srlgs: [10]), xl::LinkDelay.new(flags: xl::LinkDelay::A, delay: 5000),
                          xl::MinMaxLinkDelay.new(min: 1, max: 9), xl::AdminGroup.new(groups: [1]),
                          xl::ExtendedAdminGroup.new(groups: [33]), xl::TeMetric.new(metric: 100)
                        ])
    assert_equal({ type: 10, name: 'asla', applications: %w[X], udabm: [1], sabm_length: 4, udabm_length: 4, sub_tlvs: [
                   { type: 11, name: 'srlg', srlgs: [10] },
                   { type: 12, name: 'link-delay', flags: ['A'], delay: 5000 },
                   { type: 13, name: 'min-max-link-delay', flags: [], min: 1, max: 9 },
                   { type: 19, name: 'admin-group', groups: [1] },
                   { type: 20, name: 'extended-admin-group', groups: [33] },
                   { type: 22, name: 'te-metric', metric: 100 }
                 ] }, D.sub(asla))
    link = xl::Link.new(link_type: 1, link_id: '10.255.0.2', link_data: '10.0.12.1', subs: [asla])
    assert_equal 'asla', D.of(8, xl::Body.new(tlvs: [link]).encode)[:tlvs][0][:sub_tlvs][0][:name]
  end

  # The FAD (RFC 9350 section 5.2) and its sub-TLVs, by registry name.
  def test_flex_algo_definition
    ri = RouterInformation
    fad = ri::Fad.new(algorithm: 128, metric_type: 'delay', priority: 200, subs: [
                        ri::FadExcludeAdminGroup.new(groups: [1]), ri::FadIncludeAnyAdminGroup.new(groups: [2, 40]),
                        ri::FadIncludeAllAdminGroup.new(groups: [3]), ri::FadFlags.new(flags: %w[M], bits: [5]),
                        ri::FadExcludeSrlg.new(srlgs: [10])
                      ])
    assert_equal({ type: 16, name: 'flex-algo-definition', algorithm: 128, metric_type: 'delay', calc_type: 0, priority: 200,
                   sub_tlvs: [
                     { type: 1, name: 'exclude-admin-group', groups: [1] },
                     { type: 2, name: 'include-any-admin-group', groups: [2, 40] },
                     { type: 3, name: 'include-all-admin-group', groups: [3] },
                     { type: 4, name: 'flex-algo-definition-flags', flags: ['M'], bits: [5] },
                     { type: 5, name: 'exclude-srlg', srlgs: [10] }
                   ] }, D.tlv(fad))
    assert_equal 'flex-algo-definition', D.of(4, ri::Body.new(tlvs: [fad]).encode)[:tlvs][0][:name]
    assert_equal({ type: 16, name: 'flex-algo-definition', algorithm: 129, metric_type: 7, calc_type: 1, priority: 0,
                   sub_tlvs: [] }, D.tlv(ri::Fad.new(algorithm: 129, metric_type: 7, calc_type: 1)), 'an unknown metric type by number')
    assert_equal({ type: 16, name: 'flex-algo-definition', hex: '8000' }, D.tlv(ri::Fad.new(short: '8000')))
    assert_equal({ type: 4, name: 'flex-algo-definition-flags', flags: [], length: 1 },
                 D.sub(ri::FadFlags.new(length: 1)))
    assert_equal({ type: 5, name: 'exclude-srlg', srlgs: [10], rest: '0001' }, D.sub(ri::FadExcludeSrlg.new(srlgs: [10], rest: '0001')))
  end

  # The FAPM (RFC 9350 section 9) under its Extended Prefix TLV.
  def test_fapm
    xp = ExtendedPrefix
    p = xp::Prefix.new(route_type: 5, prefix: '192.0.2.0/24', subs: [xp::Fapm.new(algorithm: 128, flags: xp::Fapm::E, metric: 20),
                                                                     xp::Fapm.new(algorithm: 129, metric: 7)])
    assert_equal [{ type: 3, name: 'fapm', algorithm: 128, flags: ['E'], metric: 20 },
                  { type: 3, name: 'fapm', algorithm: 129, flags: [], metric: 7 }],
                 D.of(7, xp::Body.new(tlvs: [p]).encode)[:tlvs][0][:sub_tlvs]
    assert_equal({ type: 3, name: 'fapm', hex: '80000000' }, D.sub(xp::Fapm.new(value: '80000000')))
  end

  def test_wrong_link_attributes_give_hex
    xl = ExtendedLink
    assert_equal({ type: 22, name: 'te-metric', hex: '0064' }, D.sub(xl::TeMetric.new(value: '0064')))
    assert_equal({ type: 10, name: 'asla', hex: '08000000' }, D.sub(xl::Asla.new(short: '08000000')))
    assert_equal({ type: 11, name: 'srlg', srlgs: [10], rest: '0001' }, D.sub(xl::Srlg.new(srlgs: [10], rest: '0001')))
  end

  def test_an_invalid_pair_gives_value_and_finding
    sid = ExtendedPrefix::PrefixSid.new(flags: ExtendedPrefix::PrefixSid::V, sid: 9)
    assert_equal({ value: 9, finding: 'prefix_sid_vl_invalid' }, D.sub(sid).slice(:value, :finding, :index, :label))
    adj = ExtendedLink::AdjSid.new(flags: ExtendedLink::AdjSid::V, sid: 9, octets: 3)
    assert_equal({ value: 9, finding: 'adj_sid_vl_invalid' }, D.sub(adj).slice(:value, :finding, :index, :label))
  end

  def test_unknown_ones_give_hex
    other = [32_768, 4, 128, 0, 0, 0].pack('nnC4')
    assert_equal({ type: 32_768, hex: '80000000' }, D.of(4, other)[:tlvs].first)
    assert_equal({ hex: 'abcd' }, D.of(1, "\xab\xcd".b), 'TE is not decoded')
  end

  def test_two_sid_labels_in_a_range
    r = RouterInformation::SidLabelRange.new(size: 100, subs: [{ type: 1, sid: 100 }, { type: 1, sid: 200 }])
    assert_equal({ type: 9, name: 'sid-label-range', size: 100, label: 100, finding: 'range_two_sid_labels' }, D.tlv(r))
  end
end
