# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/core/ti_lfa'
require 'ospfv2/fault'

# The catalog's TI-LFA topologies (OSPFv2::Fault::TI_LFA_TOPOLOGIES;
# docs/design/ti-lfa.md, step 4a): each built as the routers in it would
# flood it, router-LSAs, network-LSAs and extended link Adj-SIDs; read
# back as ospfd reads an area (TiLfa::Graph.from_area, read_adj_sids);
# and TI-LFA computed at the entry's PLR must give what the entry
# expects, which was written from the RFCs by hand.
class TestFaultTiLfa < Test::Unit::TestCase
  include OSPFv2
  T = Core::TiLfa
  F = Fault

  def setup_area(name)
    @e = F.ti_lfa_topology(name)
    @area = F.ti_lfa_area(name)
    lsas = @area[:lsas]
    @graph = T::Graph.from_area(lsas, node_sids: @area[:node_sids],
                                      adj_sids: T::Graph.read_adj_sids(@area[:extended_links], lsas))
    @ids = @area[:ids]
    @names = @ids.invert
    @ti = T.new(@graph, root: @ids.fetch(@e[:plr]))
  end

  def failure
    kind, neighbor, more = @e[:failure]
    if kind == :node
      return @ti.node(@ids.fetch(neighbor)) unless more

      net = @ids.fetch(more)
      key = @graph.keys(@ids.fetch(@e[:plr]), net).first
      return @ti.node(@ids.fetch(neighbor), via: net, key: key)
    end
    key = more ? plr_links(neighbor).fetch(more - 1) : :all
    @ti.link(@ids.fetch(neighbor), key)
  end

  # The PLR's addresses on its links to +neighbor+, in the order the
  # topology lists them.
  def plr_links(neighbor)
    n = 0
    @e[:topology][:links].each_with_object([]) do |(a, b), out|
      next unless [a, b].include?(@e[:plr])

      n += 1
      out << @area[:addresses].fetch([@e[:plr], n]) if [a, b].include?(neighbor)
    end
  end

  def computed
    got = @ti.protect(failure)[@ids.fetch(@e[:destination])]
    describe(got)
  end

  def describe(got)
    case got
    when T::Repair
      out = { case: got.case, first_hop: @names[got.first_hop], p: @names[got.p], q: @names[got.q],
              segments: got.segments.map { |s| s[:node] ? [:node, @names[s[:node]]] : [:adj, *s[:adj].map { @names[_1] }] } }
      return out unless @e[:expect].key?(:link)

      out.merge(link: plr_links(@e[:expect][:first_hop]).index(got.key)&.+(1))
    when T::Unprotected then { unprotected: got.reason }
    when T::Ecmp then { ecmp: got.next_hops.map { @names[_1.node] }.uniq }
    else { none: got }
    end
  end

  F.ti_lfa_names.each do |name|
    define_method(:"test_#{name}") do
      setup_area(name)
      assert_equal @e[:expect], computed, @e[:description]
    end
  end

  # The repair over two Adj-SIDs takes the one with B clear (RFC 9855
  # section 9): B's own label, not its B-set one at + 80.
  def test_two_adj_sids_the_label_is_b_clear
    setup_area(:ti_lfa_two_adj_sids)
    b = @ids['B']
    d = @ids['D']
    label = @graph.adj_sid(b, d, @graph.keys(b, d).first)
    flags = @area[:extended_links].dig(Core::Addr.to_s(b[1]), :links).find { _1[:link_type] == 1 && _1[:link_id] == Core::Addr.to_s(d[1]) }[:adj_sids]
    assert_equal [0xe0, 0x60], flags.map { _1[:flags] }, 'B set first'
    assert_equal flags.last[:sid], label
  end

  # A LAN Adj-SID, to D past the network, not the one to its DR.
  def test_lan_adj_sid_is_the_one_to_d
    setup_area(:ti_lfa_lan_adj_sid)
    b = @ids['B']
    lan = @area[:extended_links].dig(Core::Addr.to_s(b[1]), :links).find { _1[:link_type] == 2 }
    to_d = lan[:lan_adj_sids].find { _1[:neighbor] == Core::Addr.to_s(@ids['D'][1]) }
    assert_equal to_d[:sid], @graph.adj_sid(b, @ids['D'], nil)
  end

  def test_every_entry_names_its_section_and_its_systems
    F.ti_lfa_topologies.each do |e|
      assert_match(/\ARFC 9855 \d+(\.\d+)?/, e[:rfc], e[:name])
      systems = F.ti_lfa_systems(e[:name])
      assert_include systems, e[:plr]
      assert_include systems, e[:destination]
      assert_include systems + (e[:topology][:lans] || {}).keys, e[:failure][1]
    end
  end

  # Distinct SRGBs, so a label from the wrong block shows; and a Node-SID
  # index per system.
  def test_each_system_is_numbered
    a = F.ti_lfa_area(:ti_lfa_figure_1)
    assert_equal (1..8).to_a, a[:node_sids].values.sort
    assert_equal 8, (1..8).map { F.ti_lfa_srgb(_1).first }.uniq.size
  end

  def test_the_names_are_distinct_from_the_sr_catalog
    assert_empty F.ti_lfa_names & F.names
    assert_raise(ArgumentError) { F.ti_lfa_topology(:nope) }
  end
end
