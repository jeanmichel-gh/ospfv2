# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/core/ti_lfa'

# Core::TiLfa, RFC 9855, on graphs written by hand (docs/design/ti-lfa.md,
# step 1): the RFC's two figures with the answers it gives, each case of
# its section 5, what leaves a destination unprotected, and what OSPF adds:
# broadcast networks, parallel links and costed-out links. Then a
# property: on random topologies, every repair, forwarded hop by hop
# through every router's tables from before the failure, reaches its
# destination without crossing the failure; and with every SID present,
# every destination still reachable is protected.
class TestCoreTiLfa < Test::Unit::TestCase
  G = OSPFv2::Core::TiLfa::Graph
  T = OSPFv2::Core::TiLfa

  # A graph of +links+, { [a, b] => metric } both ways, with a Node-SID
  # for every node and an Adj-SID for every adjacency unless told.
  def graph(links, node_sids: nil)
    nodes = links.keys.flatten.uniq
    adj = links.keys.flat_map { |a, b| [[a, b, nil], [b, a, nil]] }.each_with_index.to_h { |k, i| [k, 15_000 + i] }
    sids = node_sids || nodes.each_with_index.to_h { |n, i| [n, i + 1] }
    G.symmetric(links, node_sids: sids, adj_sids: adj)
  end

  def segments(r) = r.segments.map { |s| s[:node] ? [:node, s[:node]] : [:adj, *s[:adj]] }

  # RFC 9855 section 5, Figure 1: "1k" on the starred links, 1 on the
  # others.
  FIGURE1 = { %w[S N1] => 1, %w[N1 D] => 1, %w[S N2] => 1, %w[S N3] => 1000, %w[N1 R1] => 1, %w[N1 R2] => 1,
              %w[D R3] => 1, %w[N2 R1] => 1, %w[R1 R2] => 1000, %w[R2 R3] => 1000, %w[N3 R1] => 1000 }.freeze

  # "the TI-LFA RL of S for destination D considering the failure of node
  # N1 is: <Node-SID(R1), Adj-SID(R1-R2), Adj-SID(R2-R3)>", leaving for N2.
  def test_rfc_figure_1
    t = T.new(graph(FIGURE1), root: 'S')
    r = t.repair('D', t.node('N1'))
    assert_equal [[:node, 'R1'], [:adj, 'R1', 'R2'], [:adj, 'R2', 'R3']], segments(r)
    assert_equal ['N2', 'R1', 'R3', :p_and_q_apart], [r.first_hop, r.p, r.q, r.case]
    assert_equal %w[S N2 R1 R2 R3 D], r.path
    assert_nil r.via
  end

  # Section 9, Figure 2: "all the metrics are equal to 1 except
  # R2-R7,R7-R8,R8-R4,R7-R9, which have a metric of 1000"; R2 protects
  # against node R3: "the RL computed by R2 will be [adj-sid(R7-R8),
  # adj-sid(R8-R4)], and the outgoing interface will be to R7".
  FIGURE2 = { %w[S R2] => 1, %w[R2 R3] => 1, %w[R3 R4] => 1, %w[R4 R5] => 1, %w[R5 D] => 1,
              %w[R2 R7] => 1000, %w[R3 R7] => 1, %w[R3 R8] => 1, %w[R7 R8] => 1000, %w[R8 R4] => 1000,
              %w[R7 R9] => 1000, %w[R8 R10] => 1, %w[R9 R10] => 1 }.freeze

  def test_rfc_figure_2
    t = T.new(graph(FIGURE2), root: 'R2')
    r = t.repair('D', t.node('R3'))
    assert_equal [[:adj, 'R7', 'R8'], [:adj, 'R8', 'R4']], segments(r)
    assert_equal %w[R7 R7 R4], [r.first_hop, r.p, r.q]
  end

  # 5.1: the neighbor on the post-convergence path is in P and Q.
  def test_a_neighbor
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S N] => 2, %w[N D] => 1 }), root: 'S')
    r = t.repair('D', t.link('F'))
    assert_equal ['N', [], :neighbor], [r.first_hop, segments(r), r.case]
  end

  # 5.2: B is in A's P-space and in Q(D), A is not in Q(D).
  def test_a_pq_node
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S A] => 1, %w[A B] => 1, %w[B D] => 3 }), root: 'S')
    r = t.repair('D', t.link('F'))
    assert_equal ['A', [[:node, 'B']], :pq_node], [r.first_hop, segments(r), r.case]
  end

  # 5.3: P is B, Q is D, adjacent.
  def test_p_and_q_adjacent
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S A] => 1, %w[A B] => 1, %w[B D] => 5 }), root: 'S')
    r = t.repair('D', t.link('F'))
    assert_equal [[:node, 'B'], [:adj, 'B', 'D']], segments(r)
    assert_equal :p_and_q_adjacent, r.case
  end

  def test_ecmp
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S A] => 1, %w[A D] => 1 }), root: 'S')
    e = t.protect(t.link('F'))['D']
    assert_instance_of T::Ecmp, e
    assert_equal ['A'], e.next_hops.map(&:node)
  end

  # R1 is reached at 2 through N1 and through N2, so N2 still serves it.
  def test_protect_lists_what_the_failure_cuts
    t = T.new(graph(FIGURE1), root: 'S')
    got = t.protect(t.link('N1'))
    assert_equal %w[D N1 R1 R2 R3], got.keys.sort
    assert_instance_of T::Ecmp, got['R1']
    assert(got.values_at('D', 'N1', 'R2', 'R3').all? { _1.is_a?(T::Repair) })
  end

  def test_no_path
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1 }), root: 'S')
    assert_equal :no_path, t.repair('D', t.link('F')).reason
  end

  def test_no_sid
    t = T.new(graph(FIGURE1, node_sids: { 'D' => 9 }), root: 'S')
    assert_equal :no_sid, t.repair('D', t.node('N1')).reason
  end

  def test_too_deep
    t = T.new(graph(FIGURE1), root: 'S', max_depth: 3)
    assert_equal :too_deep, t.repair('D', t.node('N1')).reason
  end

  def test_the_neighbor_itself
    t = T.new(graph(FIGURE1), root: 'S')
    assert_equal :neighbor, t.repair('N1', t.node('N1')).reason
  end

  # RFC 6987's MaxLinkMetric: the only way left is a link costed out, so
  # RFC 5286 section 3.5 says no alternate.
  def test_costed_out
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S A] => 1, %w[A D] => 0xFFFF }), root: 'S')
    assert_equal :costed_out, t.repair('D', t.link('F')).reason
    t = T.new(graph({ %w[S F] => 1, %w[F D] => 1, %w[S A] => 1, %w[A D] => 0xFFFE }), root: 'S')
    assert_instance_of T::Repair, t.repair('D', t.link('F'))
  end

  # A direction counts only when the other end reports a link back.
  def test_one_way_links_do_not_count
    g = G.new([['S', 'A', 1, nil], ['A', 'S', 1, nil], ['A', 'B', 1, nil]])
    assert_equal %w[A S], g.nodes.sort
  end

  # ---- broadcast networks ----

  # S and F on the network N (S's link to it at 1, as each router's);
  # F reaches D at 1; S has A at 2, and A reaches D at 1.
  #
  #   S --1-- [N] --1-- F --1-- D
  #    \--2-- A ------1--------/
  def lan
    links = [['S', 'N', 1, 's'], ['N', 'S', 0, nil], ['F', 'N', 1, 'f'], ['N', 'F', 0, nil],
             ['F', 'D', 1, nil], ['D', 'F', 1, nil], ['S', 'A', 2, nil], ['A', 'S', 2, nil],
             ['A', 'D', 1, nil], ['D', 'A', 1, nil]]
    adj = { %w[S F] => 15_001, %w[F S] => 15_002, %w[S A] => 15_003, %w[A D] => 15_004, %w[F D] => 15_005 }
    G.new(links, pseudonodes: ['N'], node_sids: { 'S' => 1, 'F' => 2, 'A' => 3, 'D' => 4 },
                 adj_sids: adj.to_h { |(a, b), l| [[a, b, nil], l] })
  end

  # The first hop over a network is the router past it, via the network,
  # over our link to it.
  def test_a_first_hop_across_a_network
    t = T.new(lan, root: 'S')
    assert_equal [T::Hop.new('F', 'N', 's')], t.first_hops('D')
  end

  # Link protection on a network is our link to it (RFC 5286 3.3).
  def test_link_protection_on_a_network
    t = T.new(lan, root: 'S')
    got = t.protect(t.link('N', 's'))
    assert_equal %w[D F], got.keys.sort
    r = got['D']
    assert_equal ['A', nil, [], :neighbor], [r.first_hop, r.via, segments(r), r.case]
  end

  # Node protection of F, reached over the network, also leaves the
  # network: S's way to A is not through it here, so A repairs both.
  def test_node_protection_on_a_network_avoids_it
    t = T.new(lan, root: 'S')
    f = t.node('F', via: 'N', key: 's')
    assert f.crossed?('S', 'N', 's')
    r = t.repair('D', f)
    assert_equal ['A', []], [r.first_hop, segments(r)]
  end

  # A repair that leaves over a network names the router past it, and a
  # repair that crosses a network uses the LAN Adj-SID of the router past
  # it.
  #
  #   S --1-- F --1-- D           the primary
  #   S --5-- [N] --- B --9-- D   B's Adj-SID to D: P and Q adjacent
  def test_a_repair_across_a_network
    links = [['S', 'F', 1, nil], ['F', 'S', 1, nil], ['F', 'D', 1, nil], ['D', 'F', 1, nil],
             ['S', 'N', 5, 's'], ['N', 'S', 0, nil], ['B', 'N', 5, 'b'], ['N', 'B', 0, nil],
             ['B', 'D', 9, nil], ['D', 'B', 9, nil]]
    g = G.new(links, pseudonodes: ['N'], node_sids: { 'S' => 1, 'F' => 2, 'B' => 3, 'D' => 4 },
                     adj_sids: { ['B', 'D', nil] => 15_009 })
    t = T.new(g, root: 'S')
    r = t.repair('D', t.link('F'))
    assert_equal ['B', 'N', 's'], [r.first_hop, r.via, r.key]
    assert_equal [[:adj, 'B', 'D']], segments(r), 'B is the first router: no Node-SID for it'
    assert_equal :p_and_q_adjacent, r.case
  end

  # P and Q on one network: the LAN Adj-SID from P to Q.
  def test_a_lan_adj_sid_between_p_and_q
    links = [['S', 'F', 1, nil], ['F', 'S', 1, nil], ['F', 'D', 1, nil], ['D', 'F', 1, nil],
             ['S', 'A', 1, nil], ['A', 'S', 1, nil], ['A', 'B', 1, nil], ['B', 'A', 1, nil],
             ['B', 'N', 5, 'b'], ['N', 'B', 0, nil], ['D', 'N', 5, 'd'], ['N', 'D', 0, nil]]
    g = G.new(links, pseudonodes: ['N'], node_sids: { 'S' => 1, 'F' => 2, 'A' => 3, 'B' => 4, 'D' => 5 },
                     adj_sids: { ['B', 'D', nil] => 15_100 })
    t = T.new(g, root: 'S')
    r = t.repair('D', t.link('F'))
    assert_equal [[:node, 'B'], [:adj, 'B', 'D']], segments(r)
    assert_equal [nil], r.segments.select { _1[:adj] }.map { _1[:key] }
    assert_equal :p_and_q_adjacent, r.case, 'only the network between P and Q'
  end

  # ---- parallel links ----

  # Two links from S to F, a at 1 and b at 1. Each one's failure leaves
  # the other: ECMP.
  def test_parallel_links_at_one_metric
    g = G.new([['S', 'F', 1, 'a'], ['F', 'S', 1, 'fa'], ['S', 'F', 1, 'b'], ['F', 'S', 1, 'fb'],
               ['F', 'D', 1, nil], ['D', 'F', 1, nil]],
              pairs: { %w[S F a] => %w[F S fa], %w[S F b] => %w[F S fb] })
    t = T.new(g, root: 'S')
    e = t.protect(t.link('F', 'a'))['D']
    assert_instance_of T::Ecmp, e
    assert_equal ['b'], e.next_hops.map(&:key)
  end

  # a at 1, b at 5: a's failure repairs over b, keyed, with b's Adj-SID
  # when the path needs one. Only a's other direction fails.
  def test_parallel_links_at_two_metrics
    g = G.new([['S', 'F', 1, 'a'], ['F', 'S', 1, 'fa'], ['S', 'F', 5, 'b'], ['F', 'S', 5, 'fb'],
               ['F', 'D', 1, nil], ['D', 'F', 1, nil]],
              pairs: { %w[S F a] => %w[F S fa], %w[S F b] => %w[F S fb] }, node_sids: { 'F' => 2, 'D' => 4 })
    t = T.new(g, root: 'S')
    f = t.link('F', 'a')
    assert_equal [%w[S F a], %w[F S fa]], f.edges
    r = t.protect(f)['D']
    assert_equal ['F', 'b', []], [r.first_hop, r.key, segments(r)]
  end

  # ---- the property ----

  # Every equal-cost path from +from+ to +to+, as the routers' tables
  # before the failure have them, reaches +to+ and never crosses it.
  def avoids?(g, from, to, failure)
    tree = g.tree(to, reverse: true)
    return false unless tree.reached?(from)

    stack = [from]
    seen = {}
    while (v = stack.pop)
      next if v == to || seen[v]

      seen[v] = true
      tree.parents[v].each do |u|
        return false if tree.step_keys(v, u).any? { failure.crossed?(v, u, _1) }

        stack << u
      end
    end
    true
  end

  # The repair, followed hop by hop: our link out, the network if any, to
  # the first router, through each segment, then to the destination.
  def delivers?(g, root, r)
    f = r.failure
    out = r.via || r.first_hop
    return false if f.crossed?(root, out, r.key) || g.metric(root, out, r.key).nil?
    return false if r.via && (f.crossed?(r.via, r.first_hop, nil) || g.metric(r.via, r.first_hop, nil).nil?)

    at = r.first_hop
    r.segments.each do |s|
      if s[:node]
        return false unless avoids?(g, at, s[:node], f)

        at = s[:node]
      else
        a, b = s[:adj]
        return false unless at == a
        return false unless s[:key].nil? ? across?(g, a, b, f) : g.metric(a, b, s[:key]) && !f.crossed?(a, b, s[:key])

        at = b
      end
    end
    avoids?(g, at, r.destination, f)
  end

  # A LAN Adj-SID: a and b on one network, neither link failed.
  def across?(g, a, b, f)
    g.neighbors(a).select { g.pseudonode?(_1) }.any? do |n|
      g.neighbors(n).include?(b) && g.keys(a, n).any? { !f.crossed?(a, n, _1) } && !f.crossed?(n, b, nil)
    end
  end

  # A connected graph of +n+ routers: a random tree, then more links, each
  # direction its own metric a third of the time, a parallel link now and
  # then, and up to two broadcast networks of two to four routers.
  def random_graph(rng, n)
    names = (0...n).map { "n#{_1}" }
    links = []
    pairs = {}
    seen = {}
    key = 0
    add = lambda do |a, b|
      m = rng.rand(1..10)
      ka = (key += 1)
      kb = (key += 1)
      links << [a, b, m, ka] << [b, a, rng.rand(3).zero? ? rng.rand(1..10) : m, kb]
      pairs[[a, b, ka]] = [b, a, kb]
      pairs[[b, a, kb]] = [a, b, ka]
      seen[[a, b].sort] = true
    end
    (1...n).each { |i| add.(names[i], names[rng.rand(i)]) }
    rng.rand(n).times do
      a, b = names.sample(2, random: rng)
      add.(a, b) if !seen[[a, b].sort] || rng.rand(4).zero?
    end
    nets = Array.new(rng.rand(0..2)) { |i| "net#{i}" }
    nets.each do |net|
      names.sample(rng.rand(2..[4, n].min), random: rng).each do |r|
        links << [r, net, rng.rand(1..10), (key += 1)] << [net, r, 0, nil]
      end
    end
    routers = names.each_with_index.to_h { |x, i| [x, i] }
    adj = {}
    links.each { |a, b, _, k| adj[[a, b, k]] = 15_000 + adj.size unless nets.include?(a) || nets.include?(b) }
    nets.each do |net|
      on = links.select { _1[0] == net }.map { _1[1] }
      on.permutation(2).each { |a, b| adj[[a, b, nil]] ||= 15_000 + adj.size }
    end
    G.new(links, pseudonodes: nets, node_sids: routers, adj_sids: adj, pairs: pairs)
  end

  # The failures S can protect: each link out as a link, and each router
  # beside it as a node, over a network with that network's link too.
  def failures(t, g, root)
    g.neighbors(root).flat_map do |nb|
      links = g.keys(root, nb).map { t.link(nb, _1) }
      nodes = if g.pseudonode?(nb)
                g.keys(root, nb).flat_map { |k| (g.neighbors(nb) - [root]).map { t.node(_1, via: nb, key: k) } }
              else
                [t.node(nb)]
              end
      links + nodes
    end
  end

  def test_every_repair_delivers_and_every_reachable_destination_is_protected
    rng = Random.new(9855)
    repairs = 0
    across = 0
    300.times do
      g = random_graph(rng, rng.rand(4..12))
      t = T.new(g, root: 'n0', max_depth: 100)
      failures(t, g, 'n0').each do |f|
        t.protect(f).each_value do |r|
          case r
          when T::Repair
            assert delivers?(g, 'n0', r), "#{r} does not deliver, #{f}"
            repairs += 1
            across += 1 if r.via || r.segments.any? { _1[:adj] && _1[:key].nil? }
          when T::Unprotected
            assert_includes %i[no_path neighbor], r.reason, "#{r}, #{f}"
            refute g.tree('n0', failure: f).reached?(r.destination), "#{r} has a path" if r.reason == :no_path
          end
        end
      end
    end
    assert_operator repairs, :>, 500, 'the property ran on enough repairs'
    assert_operator across, :>, 20, 'and on enough repairs across a network'
  end
end
