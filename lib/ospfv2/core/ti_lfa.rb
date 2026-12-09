# frozen_string_literal: true

require_relative 'ti_lfa/graph'

module OSPFv2
  module Core
    # TI-LFA, RFC 9855: for a failure next to this router, the Point of
    # Local Repair, a repair path to each destination it cuts, computed
    # before the failure. Pure calculation over a Graph; which interfaces
    # are protected, and installing the repairs, come later
    # (docs/design/ti-lfa.md, "Pull requests", steps 2 and 3). Ported from
    # isisd's Spf::TiLfa.
    #
    # The repair follows the post-convergence path, "SPT_new(R, X)"
    # (section 3), as a list of segments (section 5). The first node of
    # that path in both the P-space of the path's first router and Q(D, X)
    # is a PQ node, and the shortest repair. Without one, P is the last
    # node of the path in that P-space, and Q the first node after P in
    # Q(D, X); the destination is always in Q(D, X), so there is one. Then,
    # as section 5 lists:
    #
    # * 5.1, P is the first router and in Q: no segment.
    # * 5.2, P is in Q: a node segment to P.
    # * 5.3, Q follows P on the path: a node segment to P, then the
    #   Adj-SID from P to Q.
    # * 5.4, Q further on: a node segment to P, then the Adj-SIDs along
    #   the path from P to Q. Section 3 allows "Adjacency SIDs only"; a
    #   shorter list is left for later.
    #
    # When P is the first router, the packet goes to it directly and the
    # node segment to P is left out.
    #
    # P-space is the first router's own: section 4.1 excludes "neighbors
    # that are not on the post-convergence path". A network is never P or
    # Q; when the path's first step is onto a broadcast network, the first
    # router is the one past it. An Adj-SID across a network is the LAN
    # Adj-SID of the router past it.
    #
    # OSPF's own (docs/design/ti-lfa.md, "From repair to route"): a repair
    # whose path uses a link at +max_metric+, RFC 6987's MaxLinkMetric
    # 0xFFFF, is unprotected, :costed_out, as RFC 5286 section 3.5 asks of
    # a costed-out link.
    class TiLfa
      # Labels a push may carry: Linux refuses 31 (isis's measurement,
      # routescope docs/design/ti-lfa.md, "What exists"). The repair
      # list's segments and the destination's own.
      MAX_DEPTH = 30

      # RFC 6987 section 2: "MaxLinkMetric", 0xFFFF, the router-LSA
      # metric that keeps a link out of transit unless nothing else is.
      MAX_LINK_METRIC = 0xFFFF

      # A primary first hop: the router +node+ the packet goes to, through
      # the network +via+ or directly (nil), over our link +key+.
      Hop = Struct.new(:node, :via, :key) do
        def to_s = [node, via && "via #{via}", key].compact.join(' ')
      end

      # A repair: the router the packet leaves for (+first_hop+), through
      # the network +via+ or not, over our link +key+; the segments in
      # order (each { node: } or { adj: [from, to], key: }); the case of
      # section 5; P and Q; and the post-convergence path.
      Repair = Struct.new(:destination, :failure, :first_hop, :via, :key, :segments, :case, :p, :q, :path) do
        def protected? = true

        def to_s
          list = segments.map { |s| s[:node] ? "Node-SID(#{s[:node]})" : "Adj-SID(#{s[:adj].join('-')})" }
          "#{destination}: via #{first_hop}, <#{list.join(', ')}> (#{self.case})"
        end
      end

      # No repair, and why: :no_path (the failure cuts the destination
      # off), :no_sid (a segment's node or adjacency has no SID),
      # :too_deep (more than max_depth labels), :neighbor (node protection
      # of the neighbor's own address, which nothing can), :costed_out (the
      # only path left uses a link at max_metric).
      Unprotected = Struct.new(:destination, :failure, :reason) do
        def protected? = false

        def to_s = "#{destination}: unprotected, #{reason}"
      end

      # Another primary first hop survives the failure: ECMP, no repair.
      Ecmp = Struct.new(:destination, :failure, :next_hops) do
        def protected? = true

        def to_s = "#{destination}: another primary next hop, #{next_hops.join(', ')}"
      end

      attr_reader :graph, :root, :primary

      def initialize(graph, root:, max_depth: MAX_DEPTH, max_metric: MAX_LINK_METRIC)
        @graph = graph
        @root = root
        @max_depth = max_depth
        @max_metric = max_metric
        @primary = graph.tree(root)
        @first_hops = {}
        @post = {}.compare_by_identity
      end

      # The post-convergence tree, SPT_new(R, X) (section 3), for
      # +failure+: one per failure. An inter-area or external route reads
      # its exits' distances in it (docs/design/ti-lfa-inter-area.md).
      def post(failure) = @post[failure] ||= @graph.tree(@root, failure: failure)

      # The failure of our link to +neighbor+, a router over a
      # point-to-point link or a network we are on; +key+, our address on
      # that link, picks one of parallel links.
      def link(neighbor, key = :all) = @graph.link_failure(@root, neighbor, key)

      # The failure of the router +neighbor+. Reached over a broadcast
      # network, +via+ it with our link +key+: our edges to the network
      # fail too, since RFC 5286 section 3.3 says a node-protecting
      # alternate "is not automatically link-protecting" there.
      def node(neighbor, via: nil, key: :all)
        edges = via ? @graph.link_failure(@root, via, key).edges : []
        @graph.node_failure(@root, neighbor, edges: edges)
      end

      # Each destination with a primary first hop the failure takes, with
      # what protects it. A destination with another primary first hop
      # left is Ecmp. Networks are not destinations: a transit network's
      # prefix is repaired toward the router that advertises it.
      def protect(failure)
        @graph.nodes.reject { |d| d == @root || @graph.pseudonode?(d) }.sort_by(&:to_s).filter_map do |d|
          hops = first_hops(d)
          cut, left = hops.partition { hit?(failure, _1) }
          next if cut.empty?
          next [d, Ecmp.new(d, failure, left)] unless left.empty?

          [d, repair(d, failure)]
        end.to_h
      end

      # The primary first hops toward +destination+, every equal-cost one,
      # as Hops.
      def first_hops(destination)
        return [] unless @primary.reached?(destination)

        @first_hops[destination] ||= @primary.parents[destination].flat_map do |p|
          if p == @root
            @primary.step_keys(p, destination).map { Hop.new(destination, nil, _1) }
          elsif @graph.pseudonode?(p)
            first_hops(p).map { |h| h.node == p ? Hop.new(destination, p, h.key) : h }
          else
            first_hops(p)
          end
        end.uniq
      end

      # The repair toward +destination+ against +failure+.
      def repair(destination, failure)
        return Unprotected.new(destination, failure, :neighbor) if failure.node? && destination == failure.b

        post = post(failure)
        return Unprotected.new(destination, failure, :no_path) unless post.reached?(destination)

        path = post.path(destination)
        f = @graph.pseudonode?(path[1]) ? 2 : 1
        p_space = @graph.avoiding(@graph.tree(path[f]), failure)
        q_space = @graph.avoiding(@graph.tree(destination, reverse: true), failure)
        real = ->(k) { !@graph.pseudonode?(path[k]) }
        pq = (f...path.size).find { |k| real.(k) && p_space.include?(path[k]) && q_space.include?(path[k]) }
        i = pq || (f...path.size).select { |k| real.(k) && p_space.include?(path[k]) }.max
        j = pq || (i...path.size).find { |k| real.(k) && q_space.include?(path[k]) }
        segments = i == f ? [] : [{ node: path[i] }]
        segments += adjacencies(path[i..j], post)
        kind = if j == i then i == f ? :neighbor : :pq_node
               elsif adjacent?(path, i, j) then :p_and_q_adjacent
               else :p_and_q_apart
               end
        reason = check(segments) || costed_out(path, post)
        return Unprotected.new(destination, failure, reason) if reason

        Repair.new(destination, failure, path[f], f == 2 ? path[1] : nil, post.step_keys(@root, path[1]).first,
                   segments, kind, path[i], path[j], path)
      end

      private

      def hit?(failure, hop)
        return true if failure.node? && hop.node == failure.b

        failure.crossed?(@root, hop.via || hop.node, hop.key)
      end

      # The Adj-SIDs along +nodes+, router to router, each over the link
      # of least metric the post-convergence tree takes; across a network,
      # the LAN Adj-SID of the router past it, keyed nil.
      def adjacencies(nodes, post)
        nodes.each_with_index.filter_map do |n, k|
          next if k.zero? || @graph.pseudonode?(n)

          prev = nodes[k - 1]
          if @graph.pseudonode?(prev)
            { adj: [nodes[k - 2], n], key: nil }
          else
            { adj: [prev, n], key: post.step_keys(prev, n).first }
          end
        end
      end

      # Q follows P with only a network, or nothing, between.
      def adjacent?(path, i, j)
        path[(i + 1)...j].all? { |n| @graph.pseudonode?(n) }
      end

      def check(segments)
        segments.each do |s|
          return :no_sid if s[:node] && !@graph.node_sids.key?(s[:node])
          return :no_sid if s[:adj] && !@graph.adj_sid(*s[:adj], s[:key])
        end
        return :too_deep if segments.size + 1 > @max_depth

        nil
      end

      def costed_out(path, post)
        return nil unless @max_metric

        path.each_cons(2).any? { |a, b| (@graph.metric(a, b, post.step_keys(a, b).first) || 0) >= @max_metric } ? :costed_out : nil
      end
    end
  end
end

require_relative 'ti_lfa/backups'
require_relative 'ti_lfa/hold'
