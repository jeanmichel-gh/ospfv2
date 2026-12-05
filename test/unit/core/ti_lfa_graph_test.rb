# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/core/ti_lfa'
require 'support/core_lab'

# TiLfa::Graph read from OSPF (docs/design/ti-lfa.md, "The graph"): an
# area's LSAs as Spf reads them, network vertices, parallel links paired
# by their stub subnet, a virtual link and a one-way link left out; the
# Adj-SIDs of extended link LSAs, B clear; and the graph of a running
# instance, with its SIDs, protecting a ring.
class TestCoreTiLfaGraph < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  G = TiLfa::Graph
  A = ->(s) { Addr.to_i(s) }
  R = ->(s) { [:router, A[s]] }
  P2P = { type: :p2p }.freeze

  def rtr(id, links)
    Lsa.router(advr: id, seq: 1, links: links.map do |type, lid, data, metric|
      { type: { p2p: 1, transit: 2, stub: 3, virtual: 4 }.fetch(type), id: lid, data: data, metric: metric }
    end)
  end

  def net(dr_address, advr, len, attached)
    Lsa.network(dr_address: dr_address, advr: advr, mask: Addr.mask(len), attached: attached, seq: 1)
  end

  #   R1 ==== R2      two point-to-point links: 10.12.0.0/30 at 10, 10.12.1.0/30 at 20
  #   |
  #  [N] 10.0.134.0/24, DR R3 at .3: R1 at 5, R3 at 5, R4 at 7
  #   R1 - - R4       a virtual link, left out
  #   R4 --> R5       R4 lists R5, R5 does not list R4: left out
  def lsas
    [
      rtr('1.1.1.1', [[:p2p, '2.2.2.2', '10.12.0.1', 10], [:stub, '10.12.0.0', '255.255.255.252', 10],
                      [:p2p, '2.2.2.2', '10.12.1.1', 20], [:stub, '10.12.1.0', '255.255.255.252', 20],
                      [:transit, '10.0.134.3', '10.0.134.1', 5], [:virtual, '4.4.4.4', '10.0.134.1', 5]]),
      rtr('2.2.2.2', [[:p2p, '1.1.1.1', '10.12.1.2', 20], [:stub, '10.12.1.0', '255.255.255.252', 20],
                      [:p2p, '1.1.1.1', '10.12.0.2', 10], [:stub, '10.12.0.0', '255.255.255.252', 10]]),
      rtr('3.3.3.3', [[:transit, '10.0.134.3', '10.0.134.3', 5]]),
      rtr('4.4.4.4', [[:transit, '10.0.134.3', '10.0.134.4', 7], [:p2p, '5.5.5.5', '10.45.0.1', 1]]),
      rtr('5.5.5.5', []),
      net('10.0.134.3', '3.3.3.3', 24, %w[3.3.3.3 1.1.1.1 4.4.4.4])
    ]
  end

  def test_an_area_as_spf_reads_it
    g = G.from_area(lsas)
    n = [:network, A['10.0.134.3']]
    assert_equal [R['1.1.1.1'], R['2.2.2.2'], R['3.3.3.3'], R['4.4.4.4'], n].sort_by(&:to_s), g.nodes.sort_by(&:to_s)
    assert_equal [n], g.pseudonodes
    assert_equal 5, g.metric(R['1.1.1.1'], n)
    assert_equal 0, g.metric(n, R['4.4.4.4'])
    assert_equal [n], g.neighbors(R['4.4.4.4']), 'no virtual link, no one-way link'
  end

  def test_parallel_links_keep_their_keys_and_pair_by_subnet
    g = G.from_area(lsas)
    r1 = R['1.1.1.1']
    r2 = R['2.2.2.2']
    assert_equal [A['10.12.0.1'], A['10.12.1.1']], g.keys(r1, r2).sort
    assert_equal 10, g.metric(r1, r2)
    assert_equal 20, g.metric(r1, r2, A['10.12.1.1'])
    f = g.link_failure(r1, r2, A['10.12.0.1'])
    assert_equal [[r1, r2, A['10.12.0.1']], [r2, r1, A['10.12.0.2']]], f.edges, 'the /30 both ends hold'
    t = g.tree(r1, failure: f)
    assert_equal 20, t.dist[r2], 'the other link is left'
  end

  def test_one_link_each_way_needs_no_pairing
    g = G.from_area(lsas)
    n = [:network, A['10.0.134.3']]
    f = g.link_failure(R['1.1.1.1'], n)
    assert_equal [[R['1.1.1.1'], n, A['10.0.134.1']], [n, R['1.1.1.1'], nil]], f.edges
  end

  # FRR sends two Adj-SIDs per adjacency, B set and clear: the clear one,
  # RFC 9855 section 9's unprotected. With B set only, none.
  def test_adj_sids_from_extended_links
    ext = {
      '2.2.2.2' => { links: [
        { link_type: 1, link_id: '1.1.1.1', link_data: '10.12.0.2',
          adj_sids: [{ flags: 0xe0, sid: 15_000 }, { flags: 0x60, sid: 15_001 }], lan_adj_sids: [] },
        { link_type: 1, link_id: '1.1.1.1', link_data: '10.12.1.2',
          adj_sids: [{ flags: 0xe0, sid: 15_002 }], lan_adj_sids: [] }
      ] },
      '4.4.4.4' => { links: [
        { link_type: 2, link_id: '10.0.134.3', link_data: '10.0.134.4',
          adj_sids: [{ flags: 0x60, sid: 16_000 }],
          lan_adj_sids: [{ flags: 0xe0, sid: 16_001, neighbor: '1.1.1.1' }, { flags: 0x60, sid: 16_002, neighbor: '1.1.1.1' }] }
      ] }
    }
    adj = G.read_adj_sids(ext, lsas)
    assert_equal({ [R['2.2.2.2'], R['1.1.1.1'], A['10.12.0.2']] => 15_001,
                   [R['4.4.4.4'], R['3.3.3.3'], nil] => 16_000,
                   [R['4.4.4.4'], R['1.1.1.1'], nil] => 16_002 }, adj)
  end

  # ---- a running instance ----

  def sr(r, start, index)
    r.opaque = true
    r.segment_routing = { srgb: [start, 8_000], srlb: [15_000, 1_000], index: index }
  end

  #   a --10-- b --10-- c
  #   |                 |
  #   30                10
  #   +------- d -------+
  #
  # a reaches c through b at 20, and d at 30 both ways (ECMP). With a-b
  # down, a goes a-d-c at 40; d
  # reaches c directly, and is in both spaces: a 5.1 repair through d.
  # And b, at 50 through d and c: d's own way to b is d-c-b at 20, not
  # through a, so d is in both spaces for b too.
  def test_the_graph_of_a_running_instance
    lab = CoreLab.new
    s = Array.new(4) { lab.segment }
    a = lab.router('1.1.1.1', [s[0], '10.0.12.1/30', P2P.merge(cost: 10)], [s[3], '10.0.14.1/30', P2P.merge(cost: 30)],
                   [:passive, '1.1.1.1/32'])
    b = lab.router('2.2.2.2', [s[0], '10.0.12.2/30', P2P.merge(cost: 10)], [s[1], '10.0.23.1/30', P2P.merge(cost: 10)],
                   [:passive, '2.2.2.2/32'])
    c = lab.router('3.3.3.3', [s[1], '10.0.23.2/30', P2P.merge(cost: 10)], [s[2], '10.0.34.1/30', P2P.merge(cost: 10)],
                   [:passive, '3.3.3.3/32'])
    d = lab.router('4.4.4.4', [s[2], '10.0.34.2/30', P2P.merge(cost: 10)], [s[3], '10.0.14.2/30', P2P.merge(cost: 30)],
                   [:passive, '4.4.4.4/32'])
    [a, b, c, d].each_with_index { |r, i| sr(r, 16_000 + (1000 * i), i + 1) }
    lab.start
    assert lab.run_until(120) { lab.full?(a, b) && lab.full?(b, c) && lab.full?(c, d) && lab.full?(d, a) }
    assert lab.run_until(60) { lab.synced?(a, b, c, d) && lab.quiet?(a, b, c, d) && a.sr_labels&.nodes&.size == 4 && a.extended_links(a.areas[0]).size == 4 }

    g = G.from_instance(a, 0)
    assert_equal({ R['1.1.1.1'] => 1, R['2.2.2.2'] => 2, R['3.3.3.3'] => 3, R['4.4.4.4'] => 4 }, g.node_sids)
    assert_equal a.adj_labels[['eth0', A['2.2.2.2']]], g.adj_sid(R['1.1.1.1'], R['2.2.2.2'], A['10.0.12.1']), 'ours'
    assert g.adj_sid(R['3.3.3.3'], R['2.2.2.2'], A['10.0.23.2']), "c's, from its extended link LSA"

    t = TiLfa.new(g, root: R['1.1.1.1'])
    got = t.protect(t.link(R['2.2.2.2']))
    assert_equal [R['2.2.2.2'], R['3.3.3.3'], R['4.4.4.4']], got.keys
    assert_instance_of TiLfa::Ecmp, got[R['4.4.4.4']], 'd at 30 both ways'
    to_c = got[R['3.3.3.3']]
    assert_equal [R['4.4.4.4'], [], :neighbor], [to_c.first_hop, to_c.segments, to_c.case]
    assert_equal A['10.0.14.1'], to_c.key
    to_b = got[R['2.2.2.2']]
    assert_equal R['4.4.4.4'], to_b.first_hop
    assert_equal [[], :neighbor], [to_b.segments, to_b.case], 'd reaches b by c at 20, not through a'
  end
end
