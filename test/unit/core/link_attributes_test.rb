# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'support/core_lab'

# Link attributes for flex-algo (docs/design/flex-algo.md, step 2):
# reading them (Core::LinkAttributes, RFC 9492 section 5), the findings
# under each policy, and sending them in extended link LSAs.
class TestCoreLinkAttributes < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  XL = ExtendedLink
  V = Validation
  LA = LinkAttributes
  SR = { srgb: [16_000, 8_000], srlb: [15_000, 1_000] }.freeze

  def link(*subs) = XL::Link.new(link_type: 1, link_id: '10.255.0.2', link_data: '10.0.12.1', subs: subs)
  def asla(*subs, apps: %w[X], **more) = XL::Asla.new(applications: apps, subs: subs, **more)
  def te(metric) = XL::TeMetric.new(metric: metric)
  def read(l, policy = :rfc) = LA.read(l, action: ->(r) { V.rule(r).actions.fetch(policy) })

  # ---- reading, RFC 9492 section 5

  def test_each_attribute_from_asla_with_x
    l = link(asla(XL::Srlg.new(srlgs: [10, 5]), XL::LinkDelay.new(delay: 900),
                  XL::MinMaxLinkDelay.new(min: 800, max: 1000), XL::ExtendedAdminGroup.new(groups: [1, 40]), te(100)))
    assert_equal({ affinity: [1, 40], te_metric: 100, delay: { min: 800, max: 1000, average: 900 }, srlg: [10, 5] },
                 read(l))
  end

  def test_zero_length_masks_when_x_has_none
    l = link(asla(te(5), apps: []), asla(XL::ExtendedAdminGroup.new(groups: [2])))
    assert_equal({ affinity: [2], te_metric: 5 }, read(l), 'zero-length for the TE metric, X for the affinity')
    l = link(asla(te(5), apps: []), asla(te(7)))
    assert_equal({ te_metric: 7 }, read(l), 'X wins over zero-length')
  end

  def test_other_applications_are_not_read
    assert_equal({}, read(link(asla(te(5), apps: %w[R S F]))))
    assert_equal({}, read(link(asla(te(5), apps: [], udabm: [3]))), 'a user-defined bit alone is not zero-length')
  end

  def test_outside_asla_and_bad_masks_are_not_read
    assert_equal({}, read(link(te(5))), 'directly under the Extended Link TLV')
    bad = XL::Asla.new(XL::Asla.new(applications: %w[X], subs: [te(5)]).encode.tap { _1.setbyte(4, 3) }
                         .then { _1.byteslice(0, 8) + _1.byteslice(9..) }.tap { _1.setbyte(3, 7) })
    assert_equal 3, bad.sabm_length
    assert_equal({}, read(link(bad)))
    assert_equal({}, read(link(asla(XL::TeMetric.new(value: '0064')))), 'a TE metric of 2 octets')
  end

  def test_the_first_of_two
    l = link(asla(te(5)), asla(te(7)))
    assert_equal({ te_metric: 5 }, read(l))
    assert_equal({ te_metric: 5 }, read(l, :lenient))
    assert_equal({}, read(l, :strict))
  end

  # RFC 7308 section 2.3.1: the AG for 0 to 31, the EAG past them.
  def test_admin_group_and_eag
    same = link(asla(XL::AdminGroup.new(groups: [1]), XL::ExtendedAdminGroup.new(groups: [1, 40])))
    assert_equal({ affinity: [1, 40] }, read(same, :strict))
    differ = link(asla(XL::AdminGroup.new(groups: [1]), XL::ExtendedAdminGroup.new(groups: [2, 40])))
    assert_equal({ affinity: [1, 40] }, read(differ))
    assert_equal({}, read(differ, :strict))
    assert_equal({ affinity: [3] }, read(link(asla(XL::AdminGroup.new(groups: [3])))))
  end

  # ---- findings

  def findings(name) = Fault.lsa(name).then { V.opaque(8, _1.body, 'r') }

  def test_each_finding_and_its_actions
    { asla_mask_length: %i[ignore_subtlv ignore_subtlv ignore_subtlv],
      asla_attribute_twice: %i[use_first ignore_attribute use_first],
      link_attribute_outside_asla: %i[ignore_subtlv ignore_subtlv ignore_subtlv],
      admin_group_mismatch: %i[use_ag ignore_attribute use_ag] }.each do |name, actions|
      f = findings(name)
      assert_equal [name], f.map(&:name)
      assert_equal :flex_algo, f.first.group
      assert_equal actions, V::POLICIES.map { V.action(f.first, _1) }, name.to_s
      assert_match(/\Ar link 10\.255\.0\.7 data 10\.0\.0\.1\z/, f.first.subject)
    end
  end

  def test_one_attribute_twice_in_one_asla_and_per_application
    f = V.opaque(8, XL::Body.new(tlvs: [link(asla(te(5), te(6)))]).encode, 'r')
    assert_equal ['sub-TLV 22 2 times for X'], f.map(&:detail)
    f = V.opaque(8, XL::Body.new(tlvs: [link(asla(te(5), apps: %w[R]), asla(te(6), apps: %w[X]))]).encode, 'r')
    assert_equal [], f, 'once for R, once for X'
    f = V.opaque(8, XL::Body.new(tlvs: [link(asla(te(5), apps: []), asla(te(6), apps: []))]).encode, 'r')
    assert_equal ['sub-TLV 22 2 times for zero-length masks'], f.map(&:detail)
  end

  def test_correct_attributes_find_nothing
    l = link(XL::AdjSid.new(flags: 0x60, sid: 15_000), Area.asla(affinity: [1], delay: 9, te_metric: 3, srlg: [4]))
    assert_equal [], V.opaque(8, XL::Body.new(tlvs: [l]).encode, 'r')
  end

  # ---- sending, docs/design/flex-algo.md "Origination"

  def test_the_asla_ospfd_sends
    a = Area.asla(affinity: [1, 40], delay: 5000, te_metric: 100, srlg: [10])
    assert_equal [%w[X], [], 4, 0], [a.applications, a.udabm_bits, a.sabm_length, a.udabm_length]
    assert_equal [11, 12, 13, 20, 22], a.subs.map(&:type), 'type order; an EAG, no Admin Group'
    assert_equal({ affinity: [1, 40], te_metric: 100, delay: { min: 5000, max: 5000, average: 5000 }, srlg: [10] },
                 read(link(a)))
    assert_nil Area.asla({})
    assert_nil Area.asla(nil)
  end

  def setup
    @lab = CoreLab.new
  end

  def sr(r, **more)
    r.opaque = true
    r.segment_routing = SR.merge(**more)
  end

  def attrs(r, of) = r.link_attributes(0).dig(of, :links) || {}

  def test_sent_on_a_point_to_point_link_without_adj_sid
    seg = @lab.segment
    a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    b = @lab.router('2.2.2.2', [seg, '10.0.12.2/30', { type: :p2p }])
    sr(a, no_adj_sid: ['eth0'], link_attributes: { 'eth0' => { te_metric: 100, affinity: [1] } })
    sr(b)
    @lab.start
    assert @lab.run_until(60) { @lab.full?(a, b) && attrs(b, '1.1.1.1').any? }
    key = [1, Addr.to_i('2.2.2.2'), Addr.to_i('10.0.12.1')]
    assert_equal({ key => { affinity: [1], te_metric: 100 } }, attrs(b, '1.1.1.1'))
    l = b.extended_links(0)['1.1.1.1'][:links].first
    assert_equal [[], []], l.values_at(:adj_sids, :lan_adj_sids), 'no-adjacency-sid: the ASLA alone'
    assert_equal({}, attrs(b, '2.2.2.2'), 'b sends no attributes')

    # A commit changes them while ospfd runs; taking them away leaves no LSA.
    @lab.advance(OSPFv2::MinLSInterval)
    sr(a, no_adj_sid: ['eth0'], link_attributes: { 'eth0' => { te_metric: 200 } })
    assert @lab.run_until(60) { attrs(b, '1.1.1.1')[key] == { te_metric: 200 } }
    @lab.advance(OSPFv2::MinLSInterval)
    sr(a, no_adj_sid: ['eth0'])
    assert @lab.run_until(60) { b.extended_links(0).dig('1.1.1.1', :links).to_a.empty? }
  end

  def test_with_adj_sids_in_one_lsa
    seg = @lab.segment
    a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    b = @lab.router('2.2.2.2', [seg, '10.0.12.2/30', { type: :p2p }])
    sr(a, link_attributes: { 'eth0' => { delay: 700 } })
    sr(b)
    @lab.start
    assert @lab.run_until(60) { @lab.full?(a, b) && attrs(b, '1.1.1.1').any? }
    l = b.extended_links(0)['1.1.1.1'][:links]
    assert_equal [[15_000]], l.map { |x| x[:adj_sids].map { _1[:sid] } }
    assert_equal [{ delay: { min: 700, max: 700, average: 700 } }], attrs(b, '1.1.1.1').values
  end

  # On a transit link, on the router's link to the network (type 2, the
  # DR's address, our own).
  def test_on_a_transit_link
    lan = @lab.segment
    a = @lab.router('1.1.1.1', [lan, '10.0.0.1/24', { priority: 1 }])
    b = @lab.router('2.2.2.2', [lan, '10.0.0.2/24', { priority: 2 }])
    sr(a, no_adj_sid: ['eth0'], link_attributes: { 'eth0' => { srlg: [7] } })
    sr(b)
    @lab.start
    assert @lab.run_until(90) { attrs(b, '1.1.1.1').any? }
    assert_equal({ [2, Addr.to_i('10.0.0.2'), Addr.to_i('10.0.0.1')] => { srlg: [7] } }, attrs(b, '1.1.1.1'))
  end

  def test_findings_reach_link_attributes
    seg = @lab.segment
    a = @lab.router('1.1.1.1', [seg, '10.0.12.1/30', { type: :p2p }])
    b = Instance.new(router_id: '2.2.2.2', loop: @lab.loop, receive_policy: :strict)
    b.add_interface(name: 'eth0', address: '10.0.12.2/30', type: :p2p, transport: Transport::Loopback.new(seg, '10.0.12.2'))
    [a, b].each { _1.opaque = true }
    @lab.start
    b.start
    assert @lab.run_until(60) { @lab.full?(a, b) }
    b.receive_update(@lab.neighbor(b, '1.1.1.1'),
                     Wire::LinkStateUpdate.new(lsas: [Fault.lsa(:asla_attribute_twice, router_id: '9.9.9.9')]))
    r = b.link_attributes(0)['9.9.9.9']
    assert_equal({}, r[:links], 'strict: the TE metric is not used')
    assert_equal ['asla_attribute_twice'], r[:findings].map { _1[:name] }
    assert_equal [15_000], b.extended_links(0)['9.9.9.9'][:links].first[:adj_sids].map { _1[:sid] }, 'the Adj-SID stays'
  end
end
