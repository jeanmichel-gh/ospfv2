# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'

# What every TLV of the opaque LSAs does with its octets, whatever its
# class: the codec rules routescope's protocol repositories share.
class TestCoreTlv < Test::Unit::TestCase
  include OSPFv2::Core
  RI = RouterInformation
  XP = ExtendedPrefix
  XL = ExtendedLink

  # One of each class, in every registry.
  def self.samples
    [
      Tlv::Unknown.new(type: 999, value: '0102030405'),
      RI::Capabilities.new(bits: 1),
      RI::SrAlgorithm.new(algorithms: [0, 1]),
      RI::SidLabel.new(sid: 16_000),
      RI::SidLabelRange.new(first: 16_000, size: 8000),
      RI::Srlb.new(first: 15_000, size: 1000),
      RI::Fad.new(algorithm: 128, metric_type: 'te', subs: [RI::FadFlags.new(flags: ['M'])]),
      RI::FadFlags.new(flags: ['M']),
      RI::FadExcludeAdminGroup.new(groups: [1, 40]),
      RI::FadIncludeAnyAdminGroup.new(groups: [2]),
      RI::FadIncludeAllAdminGroup.new(groups: [3]),
      RI::FadExcludeSrlg.new(srlgs: [7]),
      XP::Prefix.new(prefix: '10.0.0.1/32', subs: [XP::PrefixSid.new(sid: 1)]),
      XP::PrefixSid.new(sid: 1),
      XP::Fapm.new(algorithm: 128, metric: 10),
      XL::Link.new(link_type: 1, link_id: '1.1.1.1', link_data: '10.0.0.1', subs: [XL::AdjSid.new(flags: 0x60, sid: 24_000)]),
      XL::AdjSid.new(flags: 0x60, sid: 24_000),
      XL::LanAdjSid.new(flags: 0x60, sid: 24_001, neighbor: '2.2.2.2'),
      XL::Asla.new(applications: ['X'], subs: [XL::TeMetric.new(metric: 5)]),
      XL::Srlg.new(srlgs: [1, 2]),
      XL::LinkDelay.new(delay: 100),
      XL::MinMaxLinkDelay.new(min: 1, max: 2),
      XL::AdminGroup.new(groups: [1]),
      XL::ExtendedAdminGroup.new(groups: [1, 40]),
      XL::TeMetric.new(metric: 5)
    ]
  end

  def test_the_samples_cover_every_registered_class
    registered = [RI::TLVS, RI::SUB_TLVS, RI::FAD_SUB_TLVS, XP::TLVS, XP::SUB_TLVS, XL::TLVS, XL::SUB_TLVS].flat_map(&:values)
    assert_empty registered.uniq - self.class.samples.map(&:class)
  end

  # Read alone, or copied, a TLV keeps the octets past its padding and
  # sends them back; its Hash shows them, so it round trips.
  def test_a_tlv_read_alone_keeps_every_octet
    self.class.samples.each do |t|
      name = t.class.name
      octets = t.encode + "\xab\xcd".b
      alone = t.class.new(octets)
      assert_equal octets, alone.encode, name
      assert_equal octets, t.class.new(alone).encode, "#{name}, copied"
      assert_equal 'abcd', alone.to_hash[:trailer], name
      assert_equal octets, t.class.new(alone.to_hash).encode, "#{name}, from its Hash"
      assert_not_include t.to_hash, :trailer, name
    end
  end

  # A length the codec works out must fit its field, or it raises: it
  # never wraps through pack.
  def test_a_computed_length_past_its_field_raises
    cases = {
      'Unknown' => -> { Tlv::Unknown.new(type: 999, value: 'ff' * 0x10000) },
      'SrAlgorithm' => -> { RI::SrAlgorithm.new(algorithms: [1] * 0x10000) },
      'Srlg' => -> { XL::Srlg.new(srlgs: [1] * 0x4000) },
      'Link, by its sub-TLVs' => -> { XL::Link.new(link_type: 1, link_id: 1, link_data: 1, subs: [XL::Srlg.new(srlgs: [1] * 0x3ffc)]) },
      'Fad, by its sub-TLVs' => -> { RI::Fad.new(algorithm: 128, subs: [RI::FadExcludeSrlg.new(srlgs: [1] * 0x3ffe)]) }
    }
    cases.each do |name, build|
      e = assert_raise(ArgumentError, name) { build.().encode }
      assert_match(/TLV length would be \d+, past its field's 65535/, e.message, name)
    end
    assert_equal 0xffff, Tlv::Unknown.new(type: 999, value: 'ff' * 0xffff).encode.unpack1('@2n')
    # The ASLA's mask lengths, whole words, are one octet each.
    assert_raise(ArgumentError) { XL::Asla.new(sabm_bits: [2016]) }
    assert_raise(ArgumentError) { XL::Asla.new(udabm: [2016]) }
    assert_equal 252, XL::Asla.new(sabm_bits: [2015]).encode.getbyte(4)
  end

  # A list hands each TLV only the octets its length and padding give it.
  def test_a_list_hands_each_tlv_its_own_octets
    a = RI::SrAlgorithm.new(algorithms: [0])
    b = RI::Capabilities.new(bits: 1)
    body = RI::Body.new(a.encode + b.encode)
    assert_equal [a.encode, b.encode], body.tlvs.map(&:encode)
    assert(body.tlvs.all? { _1.trailer.empty? })
  end
end
