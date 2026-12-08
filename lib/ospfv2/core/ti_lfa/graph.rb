# frozen_string_literal: true

require_relative '../addr'
require_relative '../spf'
require_relative '../extended'

module OSPFv2
  module Core
    class TiLfa
      # One area's topology as a graph, for the trees SPF does not make:
      # rooted at any node, run backward toward a node, run with a link or
      # a node removed, keeping every equal-cost parent. TI-LFA needs all
      # four (RFC 9855 sections 2.1 and 3). Ported from isisd's
      # Spf::Graph (docs/design/ti-lfa.md, "The graph").
      #
      # A node is any value. Read from an area (Graph.from_area) it is a
      # vertex as Spf names it: [:router, id] or [:network, DR address].
      # A network is a pseudonode: its links to its routers cost 0, and it
      # is never P or Q.
      #
      # A link has a metric each way and a key, which tells parallel
      # links between the same two nodes apart: the router-LSA link data,
      # the interface address, out of a router; nil out of a network. A
      # direction counts only when the other end reports a link back.
      #
      # The SIDs a repair list needs ride along: +node_sids+, node =>
      # index, and +adj_sids+, [from, to, key] => label. Across a network,
      # a LAN Adj-SID is keyed [router, router, nil].
      class Graph
        # A shortest path tree: each node's distance and every parent at
        # that distance. Forward, a parent is the node before; backward
        # toward +root+, the next node toward it. +keys+ gives, for each
        # step [from, to] of the tree, the keys of the links of least
        # metric between them.
        Tree = Struct.new(:root, :dist, :parents, :keys, :reverse) do
          def reached?(node) = dist.key?(node)

          # One path from the root to +node+, forward, or from +node+ to
          # the root, backward; at each equal-cost split the parent that
          # sorts first, so the same graph always gives the same path.
          def path(node)
            return nil unless reached?(node)

            list = [node]
            list << parents[list.last].min_by(&:to_s) until list.last == root
            reverse ? list : list.reverse
          end

          # The keys of the step from +from+ to +to+, least first.
          def step_keys(from, to) = (keys[[from, to]] || []).sort_by(&:to_s)
        end

        # What is removed: with +kind+ :node, the node +b+ beside +a+, the
        # root; with :link, the links in +edges+, each [from, to, key],
        # both directions. A node failure on a broadcast network also
        # carries our edges to that network (RFC 5286 section 3.3).
        Failure = Struct.new(:kind, :a, :b, :edges) do
          def node? = kind == :node

          def link? = kind == :link

          # True when going from +from+ to +to+ over the link +key+ uses
          # what failed.
          def crossed?(from, to, key)
            return true if node? && (from == b || to == b)

            edges.include?([from, to, key])
          end

          def to_s = node? ? "node #{b}" : "link #{a}-#{b}"
        end

        attr_reader :node_sids, :adj_sids, :pseudonodes

        # How many trees were computed, for a reader that times the work.
        attr_reader :trees

        # +links+: [from, to, metric, key], one per direction. +pairs+:
        # { [from, to, key] => [to, from, key] }, which direction of a
        # parallel link is the other's; with one link each way, none is
        # needed. +directed+: take each direction as given, with no check
        # that the other is there. A flexible algorithm's graph is so: SPF
        # did the two-way check on the unpruned LSAs, and its rules may
        # prune one direction of a link and keep the other
        # (docs/design/ti-lfa-flex-algo.md, rule 1).
        def initialize(links, pseudonodes: [], node_sids: {}, adj_sids: {}, pairs: {}, directed: false)
          all = {}
          links.each { |from, to, metric, key| ((all[from] ||= {})[to] ||= {})[key] = metric }
          @edges = {}
          @incoming = {}
          all.each do |from, tos|
            tos.each do |to, keys|
              next unless directed || all[to]&.key?(from)

              (@edges[from] ||= {})[to] = keys
              (@incoming[to] ||= {})[from] = keys
            end
          end
          @pseudonodes = pseudonodes.to_a
          @node_sids = node_sids
          @adj_sids = adj_sids
          @pairs = pairs
          @trees = 0
        end

        # A graph from links given once each, { [a, b] => metric }, both
        # directions at that metric, with no keys. For tests.
        def self.symmetric(links, **opts)
          new(links.flat_map { |(a, b), m| [[a, b, m, nil], [b, a, m, nil]] }, **opts)
        end

        # One area's graph from its live LSAs, read as Spf reads them
        # (Spf.links). A virtual link is left out: it is not a link of
        # this area. Parallel point-to-point links are paired by the stub
        # subnet both ends advertise (RFC 2328 12.4.1.1, option 1). With
        # an +algorithm+ (Spf::Algorithm), its graph: its routers, its
        # links and its metric, each direction as SPF gives it.
        def self.from_area(lsas, node_sids: {}, adj_sids: {}, algorithm: nil)
          links = Spf.links(lsas, algorithm: algorithm).reject { |_, _, _, l| l&.type == 4 }
          list = links.map { |from, to, metric, l| [from, to, metric, l&.data] }
          stubs = lsas.select { _1.type == 1 && _1.ls_id == _1.advr && !_1.max_age? }.to_h do |l|
            body = begin
              l.router_body
            rescue Lsa::Error
              nil
            end
            [[:router, l.advr], (body&.last || []).select { _1.type == 3 }.map { [_1.id, _1.data] }]
          end
          pseudo = list.flat_map { [_1[0], _1[1]] }.uniq.select { _1[0] == :network }
          new(list, pseudonodes: pseudo, node_sids: node_sids, adj_sids: adj_sids, pairs: pair(list, stubs),
                    directed: !algorithm.nil?)
        end

        # The other direction of each parallel point-to-point link: the
        # far end's link on a stub subnet that holds this end's address.
        def self.pair(list, stubs)
          by = list.group_by { |from, to, _, _| [from, to] }
          out = {}
          by.each do |(from, to), mine|
            next if mine.size < 2 || from[0] != :router || to[0] != :router

            back = by[[to, from]] or next
            mine.each do |_, _, _, key|
              net = stubs.fetch(from, []).find { |id, mask| (key & mask) == id } or next
              other = back.find { |_, _, _, k| (k & net[1]) == net[0] } or next
              out[[from, to, key]] = [to, from, other[3]]
            end
          end
          out
        end

        # The Adj-SIDs of an area, from Instance#extended_links: for each
        # router, each link's Adj-SID with V and L set (a label) and B
        # clear, RFC 9855 section 9's unprotected one. A point-to-point
        # link's is keyed by its link data; a transit link's Adj-SID goes
        # to the DR, which the network-LSA names, and each LAN Adj-SID to
        # its neighbor, keyed nil.
        def self.read_adj_sids(extended_links, lsas)
          dr = lsas.select { _1.type == 2 && !_1.max_age? }.to_h { [_1.ls_id, _1.advr] }
          unprotected = lambda do |sids|
            sids.find { |s| s[:flags].anybits?(ExtendedLink::AdjSid::V) && !s[:flags].anybits?(ExtendedLink::AdjSid::B) }
          end
          out = {}
          extended_links.each do |rid, r|
            from = [:router, Addr.to_i(rid)]
            r[:links].each do |l|
              id = Addr.to_i(l[:link_id])
              case l[:link_type]
              when 1
                s = unprotected.(l[:adj_sids]) and out[[from, [:router, id], Addr.to_i(l[:link_data])]] ||= s[:sid]
              when 2
                s = unprotected.(l[:adj_sids])
                out[[from, [:router, dr[id]], nil]] ||= s[:sid] if s && dr[id] && dr[id] != from[1]
                l[:lan_adj_sids].group_by { _1[:neighbor] }.each do |nbr, sids|
                  s = unprotected.(sids) and out[[from, [:router, Addr.to_i(nbr)], nil]] ||= s[:sid]
                end
              end
            end
          end
          out
        end

        # The graph of +area+ (an id) in a running Instance: its LSAs, each
        # SR router's Node-SID from the label table, the Adj-SIDs others
        # send, and ours from the instance itself, which may be newer than
        # our LSAs.
        #
        # With +algorithm+ N, not 0: N's graph, built with the
        # Spf::Algorithm N's tree was (Instance#flex_calculations), and
        # each router's Node-SID for N (docs/design/ti-lfa-flex-algo.md,
        # rules 1 and 2). The Adj-SIDs are algorithm 0's, B clear, which
        # RFC 9855 section 8 allows; only N's edges have one to give, so
        # a pruned link's is never used (RFC 9350 section 14.1).
        #
        # +calculation+: N's Spf::Algorithm to use instead, as the LSDB has
        # it now (Instance#flex_now), to check a held backup.
        def self.from_instance(instance, area, algorithm: 0, calculation: nil)
          a = instance.areas[area] or return new([])
          lsas = a.lsdb.live
          calc = nil
          unless algorithm.zero?
            calc = calculation || instance.flex_calculations[[area, algorithm]] or return new([], directed: true)
          end
          labels = instance.sr_labels
          node_sids = (labels&.nodes || {}).each_value.select { _1.area == Addr.to_s(area) }.filter_map do |n|
            i = labels.node_index(n.router_id, area, algorithm) and [[:router, Addr.to_i(n.router_id)], i]
          end.to_h
          adj = read_adj_sids(instance.extended_links(a), lsas)
          me = [:router, instance.router_id]
          adj.delete_if { |(from, _, _), _| from == me }
          instance.adj_labels.each do |(ifname, rid), label|
            i = instance.interfaces[ifname] or next
            adj[[me, [:router, rid], i.p2p? ? i.address : nil]] = label
          end
          from_area(lsas, node_sids: node_sids, adj_sids: adj, algorithm: calc)
        end

        def nodes = (@edges.keys + @incoming.keys).uniq

        def neighbors(node) = (@edges[node] || {}).keys

        def pseudonode?(node) = @pseudonodes.include?(node)

        # The metric from +from+ to +to+ over +key+, or the least of the
        # parallel links with no key.
        def metric(from, to, key = :any)
          keys = @edges.dig(from, to) or return nil
          key == :any ? keys.values.min : keys[key]
        end

        # The keys of the links from +from+ to +to+.
        def keys(from, to) = (@edges.dig(from, to) || {}).keys

        def adj_sid(from, to, key) = @adj_sids[[from, to, key]]

        # The failure of the link from +a+ to +b+ with +key+, or of every
        # link between them without one, both directions.
        def link_failure(a, b, key = :all)
          mine = key == :all ? keys(a, b) : [key]
          edges = mine.flat_map { |k| [[a, b, k], *reverse_of(a, b, k)] }
          Failure.new(:link, a, b, edges)
        end

        # The failure of the node +b+ beside +a+; with +edges+, those too.
        def node_failure(a, b, edges: [])
          Failure.new(:node, a, b, edges)
        end

        # Dijkstra from +root+, or with +reverse+ toward it, without
        # +failure+ when given. Every equal-cost parent is kept, and the
        # keys of each step's least links.
        def tree(root, failure: nil, reverse: false)
          @trees += 1
          dist = { root => 0 }
          parents = { root => [] }
          keys = {}
          tent = { root => 0 }
          done = {}
          until tent.empty?
            node, d = tent.min_by { |n, v| [v, n.to_s] }
            tent.delete(node)
            done[node] = true
            (reverse ? @incoming : @edges).fetch(node, {}).each do |other, links|
              from, to = reverse ? [other, node] : [node, other]
              usable = failure ? links.reject { |k, _| failure.crossed?(from, to, k) } : links
              next if usable.empty?

              m = usable.values.min
              least = usable.select { |_, v| v == m }.keys
              nd = d + m
              # A node already settled can still gain an equal-cost parent
              # over a link of cost 0: a network's to its routers.
              next if done[other] && (nd != dist[other] || other == root)
              if !dist.key?(other) || nd < dist[other]
                dist[other] = nd
                parents[other] = [node]
                tent[other] = nd
              elsif nd == dist[other]
                parents[other] |= [node]
              else
                next
              end
              keys[[from, to]] = least
            end
          end
          Tree.new(root, dist, parents, keys, reverse)
        end

        # The nodes of +tree+ that no equal-cost path of it takes through
        # +failure+: P-space for a forward tree, Q-space for a backward one
        # (RFC 9855 section 2.1, "including equal-cost path splits"). The
        # failed node itself is never in it.
        #
        # Each node is decided after all its parents, by recursion over
        # them. Sorting by distance is not enough: a network's links to its
        # routers cost 0, so a router and the network before it share a
        # distance.
        def avoiding(tree, failure)
          crossed = {}
          decide = lambda do |node|
            return crossed[node] if crossed.key?(node)

            crossed[node] = (failure.node? && node == failure.b) || tree.parents[node].any? do |p|
              from, to = tree.reverse ? [node, p] : [p, node]
              tree.step_keys(from, to).any? { failure.crossed?(from, to, _1) } || decide.(p)
            end
          end
          tree.dist.keys.sort_by(&:to_s).reject { decide.(_1) }
        end

        private

        # The other direction of the link from +a+ to +b+ with +key+: the
        # pair the reader found, the one link back, or, when it cannot
        # tell, every link back (the pessimistic answer).
        def reverse_of(a, b, key)
          return [@pairs[[a, b, key]]] if @pairs.key?([a, b, key])

          keys(b, a).map { [b, a, _1] }
        end
      end
    end
  end
end
