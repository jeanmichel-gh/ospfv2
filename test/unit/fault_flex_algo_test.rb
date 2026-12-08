# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'

# The catalog's flex-algo topologies (OSPFv2::Fault::FLEX_ALGO_TOPOLOGIES;
# docs/design/flex-algo.md, step 5): each built as its routers would
# flood it, read back as ospfd reads an area (FlexAlgo's selection,
# SR-Algorithm, LinkAttributes), and the algorithm's tree computed at S
# must give what the entry expects, written from RFC 9350 by hand. Then
# the rules' order, the metric's clamp, a virtual link, and a property:
# an IGP FAD with no rules, every router taking part, gives algorithm
# 0's next hops.
class TestFaultFlexAlgo < Test::Unit::TestCase
  include OSPFv2
  K = Fault::FLEX_ALGO
  RI = Core::RouterInformation
  XL = Core::ExtendedLink
  CFG = { K => { participate: true, index: nil, definition: nil } }.freeze

  def opaque(lsas, type) = lsas.select { _1.type == 10 && (_1.ls_id >> 24) == type }

  # What S reads of the area: its selection row and winning FAD, the
  # algorithm, and the Spf::Area.
  def read(name)
    @name = name
    @built = Fault.flex_algo_area(name)
    lsas = @built[:lsas]
    @s = Core::Addr.to_i(Fault.flex_algo_rid(name, 'S'))
    fa = Core::FlexAlgo.new(area: 0, config: CFG, lsas: opaque(lsas, RI::OPAQUE_TYPE), me: @s, policy: :rfc)
    @row = fa.rows.fetch(K)
    fad = fa.definitions[K]
    participants = opaque(lsas, RI::OPAQUE_TYPE).select { RI::Body.new(_1.body).algorithms.include?(K) }.map(&:advr)
    attributes = Hash.new { |h, k| h[k] = {} }
    opaque(lsas, XL::OPAQUE_TYPE).each do |l|
      t = XL::Body.new(l.body).links.first
      attributes[l.advr][t.key] = Core::LinkAttributes.read(t)
    end
    @algorithm = fad && Core::FlexAlgo.algorithm(K, fad, participants: participants, attributes: attributes)
    links = @built[:interfaces].map { Core::Spf::Link.new(**_1) }
    @area = Core::Spf::Area.new(id: 0, lsas: lsas.select { [1, 2].include?(_1.type) }, interfaces: links)
  end

  def flex = Core::Spf.flex(router_id: @s, area: @area, algorithm: @algorithm)
  def loopback(router) = "#{Fault.flex_algo_rid(@name, router)}/32"
  def first_hops(route) = route.next_hops.map { @built[:gateways].fetch(_1.gateway) }

  Fault.flex_algo_topologies.each do |t|
    define_method("test_#{t[:name]}") do
      read(t[:name])
      expect = t[:expect]
      if expect[:taking_part] == false
        refute @row[:participating], t[:description]
        assert_nil @algorithm
        next
      end
      assert @row[:participating], t[:description]
      assert_equal Fault.flex_algo_rid(t[:name], expect[:winner]), @row[:winner][:router_id], t[:description]
      route = flex.routes.values.find { _1.dest_s == loopback('D') }
      if expect[:unreachable]
        assert_nil route, t[:description]
        next
      end
      assert_equal [expect[:first_hops], expect[:metric]], [first_hops(route), route.cost], t[:description]
    end
  end

  # isis's fifteen but its TI-LFA one, with one OSPF adds; then TI-LFA's
  # seven (docs/design/ti-lfa-flex-algo.md), each with its repair.
  def test_the_catalog_is_isis_but_ti_lfa_and_one_more
    assert_equal 22, Fault.flex_algo_names.size
    assert_include Fault.flex_algo_names, :fa_transit_network
    ti = Fault.flex_algo_topologies.select { _1[:name].start_with?('ti_lfa_fa_') }
    assert_equal 7, ti.size
    ti.each { assert ti_lfa_ok?(_1[:expect][:ti_lfa]), _1[:name].to_s }
    Fault.flex_algo_topologies.each { assert_match(/\ARFC \d+ section/, _1[:rfc]) }
  end

  def ti_lfa_ok?(t) = t && %i[link node].include?(t[:mode]) && t[:failure] && t[:flex] && t[:zero]

  # Section 13's rules apply in order: a link both red and without a
  # delay is pruned by the first, exclude, and says so.
  def test_rules_in_order
    read(:fa_link_no_metric)
    @algorithm.exclude_any = [Fault::RED]
    a = Core::Addr.to_i(Fault.flex_algo_rid(@name, 'A'))
    d = Core::Addr.to_i(Fault.flex_algo_rid(@name, 'D'))
    to_d = @area.lsas.find { _1.type == 1 && _1.advr == a }.router_body.last.find { _1.type == 1 && _1.id == d }
    assert_nil @algorithm.attributes[a][[1, d, to_d.data]], 'A to D sends no attributes, so no delay'
    assert_include flex.pruned.map { [_1.first, _1[1].id, _1.last] }, [a, d, :no_metric], 'rule 5 says so'
    @algorithm.attributes[a][[1, d, to_d.data]] = { affinity: [Fault::RED] }
    pruned = flex.pruned.select { _1.first == a && _1[1].type == 1 }.map { [Core::Addr.to_s(_1[1].id), _1.last] }
    assert_include pruned, [Fault.flex_algo_rid(@name, 'D'), :exclude_any]
    refute pruned.any? { _1.last == :no_metric }, 'pruned once, by the first rule'
  end

  # A TE metric of 2^32 - 1 is a last resort (section 15.3): used, not
  # pruned. Two of them make a path past 32 bits, which is 0xFFFFFFFF
  # (section 13.1), not a wrapped Integer.
  def test_te_last_resort_and_the_clamp
    read(:fa_te_metric)
    @algorithm.attributes.each_value { |links| links.transform_values! { _1.merge(te_metric: 0xFFFF_FFFF) } }
    route = flex.routes.values.find { _1.dest_s == loopback('D') }
    assert_equal 0xFFFF_FFFF, route.cost
    assert_empty flex.pruned
  end

  # A virtual link has no extended link LSA: under a rule or a metric
  # other than the IGP's it is pruned; IGP with no rule keeps it.
  def test_a_virtual_link
    read(:fa_exclude_any)
    link = Core::Lsa::RouterLink.new(4, 1, 2, 7)
    calc = ->(alg) { Core::Spf::Calculation.new(@s, [], [], 1, algorithm: alg) }
    v = Core::Spf::Calculation::Vertex.new([:router, @s], nil, 0, [], [])
    assert_nil calc.(@algorithm).send(:flex_cost, v, link)
    plain = @algorithm.dup.tap { _1.exclude_any = [] }
    assert_equal 7, calc.(plain).send(:flex_cost, v, link)
    assert_nil calc.(plain.dup.tap { _1.metric_type = 1 }).send(:flex_cost, v, link)
    c = calc.(@algorithm)
    c.send(:flex_cost, v, link)
    assert_equal :virtual_link, c.instance_variable_get(:@pruned).last.last
  end

  # isisd's property: an IGP FAD with no rules, every router taking
  # part, gives the same next hops and costs as algorithm 0, on random
  # areas of point-to-point links and networks.
  def test_igp_and_no_rules_is_algorithm_0
    rng = Random.new(9350)
    300.times do |i|
      lsas, links, s = random_area(rng)
      area = Core::Spf::Area.new(id: 0, lsas: lsas, interfaces: links)
      base = Core::Spf.run(router_id: s, areas: [area]).routes
      every = lsas.select { _1.type == 1 }.map(&:advr)
      alg = Core::Spf::Algorithm.new(number: K, metric_type: 0, exclude_any: [], include_any: [], include_all: [],
                                     exclude_srlg: [], participants: every, attributes: {})
      mine = Core::Spf.flex(router_id: s, area: area, algorithm: alg).routes
      assert_equal base.keys.sort, mine.keys.sort, "area #{i}"
      base.each do |k, r|
        assert_equal [r.cost, r.next_hops.sort_by(&:sort_key)], [mine[k].cost, mine[k].next_hops.sort_by(&:sort_key)],
                     "area #{i}, #{r.dest_s}"
      end
    end
  end

  # 3 to 8 routers, a spanning chain plus random links, some over one
  # network; random metrics; router 1 is S.
  def random_area(rng)
    n = rng.rand(3..8)
    rid = ->(x) { "10.255.0.#{x}" }
    pairs = (2..n).map { [rng.rand(1...(_1)), _1] }
    rng.rand(0..n).times do
      a, b = rng.rand(1..n), rng.rand(1..n)
      pairs << [a, b] unless a == b
    end
    links = Hash.new { |h, k| h[k] = [] }
    ifaces = []
    pairs.each_with_index do |(a, b), i|
      m = rng.rand(1..20)
      base = Core::Addr.to_i('10.1.0.0') + (4 * i)
      [[a, b, base + 1], [b, a, base + 2]].each do |from, to, mine|
        links[from] << { type: 1, id: rid.(to), data: Core::Addr.to_s(mine), metric: m }
        links[from] << { type: 3, id: Core::Addr.to_s(base), data: '255.255.255.252', metric: m }
        ifaces << Core::Spf::Link.new(name: "p#{i}", address: Core::Addr.to_s(mine), prefix_len: 30) if from == 1
      end
    end
    nets = []
    members = (1..n).to_a.sample(rng.rand(0..3), random: rng).sort
    if members.size >= 2
      dr = "10.200.0.#{members.first}"
      members.each do |x|
        links[x] << { type: 2, id: dr, data: "10.200.0.#{x}", metric: rng.rand(1..20) }
        ifaces << Core::Spf::Link.new(name: 'lan', address: "10.200.0.#{x}", prefix_len: 24) if x == 1
      end
      nets << Core::Lsa.network(dr_address: dr, advr: rid.(members.first), mask: Core::Addr.mask(24),
                                attached: members.map { rid.(_1) }, seq: 1)
    end
    routers = (1..n).map do |x|
      Core::Lsa.router(advr: rid.(x), seq: 1, links: links[x] + [{ type: 3, id: rid.(x), data: '255.255.255.255', metric: 0 }])
    end
    [routers + nets, ifaces, rid.(1)]
  end
end
