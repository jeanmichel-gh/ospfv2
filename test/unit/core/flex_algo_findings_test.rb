# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'

# The FAD and FAPM findings (docs/design/flex-algo.md, step 3; RFC 9350
# sections 5.2, 5.3, 7, 9 and 13.1), each under :rfc, :strict and
# :lenient. Selection acts on them in step 4; here they are found.
class TestCoreFlexAlgoFindings < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  V = Validation
  RI = RouterInformation
  XP = ExtendedPrefix

  ACTIONS = {
    fad_algorithm_range: %i[ignore_fad ignore_fad ignore_fad],
    fad_twice: %i[use_first ignore_fads use_first],
    fad_subtlv_twice: %i[ignore_fad ignore_fad ignore_fad],
    fad_length: %i[ignore_fad ignore_fad use],
    fapm_algorithm_range: %i[ignore_fapm ignore_fapm ignore_fapm],
    fapm_twice: %i[use_first ignore_lsa use_first],
    fapm_intra_area: %i[ignore_fapm ignore_fapm ignore_fapm]
  }.freeze

  def test_each_finding_and_its_actions
    ACTIONS.each do |name, actions|
      l = Fault.lsa(name)
      f = V.opaque(l.ls_id >> 24, l.body, 'r')
      assert_equal [name], f.map(&:name), name.to_s
      assert_equal :flex_algo, f.first.group
      assert_equal actions, V::POLICIES.map { V.action(f.first, _1) }, name.to_s
      assert_match(/\ARFC 9350 section/, f.first.clause, name.to_s)
    end
  end

  def ri(*tlvs) = RI::Body.new(tlvs: [RI::Capabilities.new(bits: 0), RI::SrAlgorithm.new(algorithms: [0, 128])] + tlvs).encode
  def fad(algorithm = 128, *subs, **more) = RI::Fad.new(algorithm: algorithm, subs: subs, **more)
  def found(body, type = 4) = V.opaque(type, body, 'r').map { [_1.name, _1.subject, _1.detail] }

  def test_correct_fads_find_nothing
    full = fad(128, RI::FadExcludeAdminGroup.new(groups: [1]), RI::FadIncludeAnyAdminGroup.new(groups: [2, 40]),
               RI::FadIncludeAllAdminGroup.new(groups: [3]), RI::FadFlags.new(flags: %w[M]),
               RI::FadExcludeSrlg.new(srlgs: [10]), metric_type: 'te', priority: 255)
    assert_equal [], found(ri(full, fad(129), fad(255)))
    assert_equal [], found(ri(fad(128, RI::FadFlags.new(length: 0)))), 'flags of no octets: every bit 0 (7.4)'
    assert_equal [], found(ri(fad(128, Tlv::Unknown.new(type: 9, value: '01'), Tlv::Unknown.new(type: 9, value: '01')))),
                 'section 7 limits sub-TLVs 1 to 5, and its length rule is theirs'
  end

  def test_the_algorithm_range
    assert_equal [[:fad_algorithm_range, 'r flex-algo 127', 'algorithm 127, outside 128 to 255']], found(ri(fad(127)))
    assert_equal [:fad_algorithm_range], found(ri(fad(0))).map(&:first)
  end

  # Section 5.2: one router, one algorithm, two FADs in one RI LSA.
  def test_two_fads_for_one_algorithm
    assert_equal [[:fad_twice, 'r flex-algo 128', '2 FAD TLVs']], found(ri(fad(128, priority: 1), fad(129), fad(128)))
  end

  # Sections 7.1 to 7.5, each sub-TLV.
  def test_a_sub_tlv_twice
    [RI::FadExcludeAdminGroup.new(groups: [1]), RI::FadIncludeAnyAdminGroup.new(groups: [1]),
     RI::FadIncludeAllAdminGroup.new(groups: [1]), RI::FadFlags.new, RI::FadExcludeSrlg.new(srlgs: [1])].each do |s|
      assert_equal [[:fad_subtlv_twice, 'r flex-algo 128', "sub-TLV #{s.type} 2 times"]], found(ri(fad(128, s, s))), s.name
    end
  end

  def test_a_length_not_a_multiple_of_4
    assert_equal [[:fad_length, 'r flex-algo 128', 'sub-TLV 4 of length 1, not a multiple of 4']],
                 found(ri(fad(128, RI::FadFlags.new(flags: %w[M], length: 1))))
    assert_equal [[:fad_length, 'r flex-algo 128', 'sub-TLV 1 of length 6, not a multiple of 4'],
                  [:fad_length, 'r flex-algo 128', 'sub-TLV 5 of length 6, not a multiple of 4']],
                 found(ri(fad(128, RI::FadExcludeAdminGroup.new(groups: [1], rest: '0001'), RI::FadExcludeSrlg.new(srlgs: [1], rest: '0001'))))
  end

  # The FAD's four fixed octets are missing: the rest cannot be read, as
  # for a SID/Label Range of fewer than 4 (RFC 8665 section 9).
  def test_a_fad_too_short_is_an_overrun
    assert_equal [:tlv_overrun], found(ri(RI::Fad.new(short: '8000'))).map(&:first)
    assert_match(/TLV 16 of length 2, less than its 4 fixed octets/, found(ri(RI::Fad.new(short: '8000'))).first.last)
  end

  # ---- the FAPM

  def prefix(route_type, *fapms) = XP::Body.new(tlvs: [XP::Prefix.new(route_type: route_type, prefix: '192.0.2.0/24', subs: fapms)]).encode
  def fapm(algorithm, metric = 10, **more) = XP::Fapm.new(algorithm: algorithm, metric: metric, **more)

  def test_correct_fapms_find_nothing
    [0, 3, 5, 7].each { assert_equal [], found(prefix(_1, fapm(128), fapm(129, flags: XP::Fapm::E)), 7), "route type #{_1}" }
  end

  def test_the_fapm_algorithm_range
    assert_equal [[:fapm_algorithm_range, 'r prefix 192.0.2.0/24', 'FAPM for algorithm 0, outside 128 to 255']],
                 found(prefix(3, fapm(0), fapm(128)), 7)
  end

  def test_two_fapms_for_one_algorithm
    assert_equal [[:fapm_twice, 'r prefix 192.0.2.0/24', '2 FAPMs for algorithm 128']],
                 found(prefix(5, fapm(128, 1), fapm(129), fapm(128, 2)), 7)
  end

  # Section 13.1: not on an intra-area route, route type 1 (RFC 7684
  # section 2.1).
  def test_a_fapm_on_an_intra_area_prefix
    assert_equal [[:fapm_intra_area, 'r prefix 192.0.2.0/24', 'FAPM for algorithm 128 on an intra-area prefix']],
                 found(prefix(1, fapm(128)), 7)
  end

  # A FAPM of another length cannot be read. RFC 9350 gives no rule for
  # it, so it is no finding: nothing reads it.
  def test_a_fapm_of_the_wrong_size_is_not_read
    assert_equal [], found(prefix(1, XP::Fapm.new(value: '80000000')), 7)
  end
end
