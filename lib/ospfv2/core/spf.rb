# frozen_string_literal: true

require_relative 'addr'
require_relative 'lsa'

module OSPFv2
  module Core
    # The routing table calculation of RFC 2328 section 16, as a pure
    # function: link state databases in, routes out. It touches no socket,
    # timer or kernel, so it can run on any database, from any root.
    #
    #   table = Spf.run(
    #     router_id: '1.1.1.1',
    #     areas: [Spf::Area.new(id: 0, lsas: [...],
    #                           interfaces: [Spf::Link.new(name: 'eth1', address: '10.0.12.1', prefix_len: 24)])],
    #     externals: [...]
    #   )
    #   table.routes   # => { [prefix, len] => Spf::Route }
    #   table.routers  # => ABRs and ASBRs, { [router_id, area] => Spf::Route }
    #   table.reached  # => { area => { routers: [ids], networks: [DR addresses] } }
    #
    # Covered: intra-area routes (16.1) with the two-way check, next hops
    # (16.1.1) and equal-cost multipath; inter-area routes (16.2);
    # AS external routes (16.4), type 1 and type 2, with forwarding
    # addresses. Not yet: virtual links (16.3), NSSA type 7 LSAs, area
    # address ranges, and the RFC 2328 16.4.1 preference rules (we behave
    # as RFC1583Compatibility enabled, the RFC 2328 default).
    module Spf
      LS_INFINITY = 0xff_ffff
      PATH_TYPES = %i[intra inter ext1 ext2].freeze

      # An OSPF interface of the calculating router: its name and address,
      # and optionally its neighbors' addresses by router id, used for a
      # point-to-point next hop when the neighbor's router-LSA does not
      # say its address on our subnet (an unnumbered link, say).
      # +virtual+: [neighbor router id, transit area id] for a virtual link.
      Link = Struct.new(:name, :address, :prefix_len, :neighbors, :virtual, keyword_init: true) do
        def initialize(name:, address:, prefix_len:, neighbors: {}, virtual: nil)
          super(name: name, address: Addr.to_i(address), prefix_len: prefix_len,
                neighbors: neighbors.to_h { |rid, ip| [Addr.to_i(rid), Addr.to_i(ip)] }, virtual: virtual)
        end

        def mask = Addr.mask(prefix_len)
        def network = address & mask
        def on?(ip) = (ip & mask) == network
      end

      # +nssa+: the area is not-so-stubby (RFC 3101); its type 7 LSAs count.
      # +no_summaries+: its border routers send it only a default.
      Area = Struct.new(:id, :lsas, :interfaces, :nssa, :no_summaries, keyword_init: true) do
        def initialize(id:, lsas:, interfaces: [], nssa: false, no_summaries: false)
          super(id: Addr.to_i(id), lsas: lsas, interfaces: interfaces, nssa: nssa, no_summaries: no_summaries)
        end
      end

      # Where traffic leaves: an interface, and the next router's address
      # (nil when the destination is on that interface's network).
      NextHop = Struct.new(:interface, :gateway) do
        def to_s = gateway ? "via #{Addr.to_s(gateway)} #{interface}" : "direct #{interface}"
        def sort_key = [interface.to_s, gateway || 0]
      end

      # One destination. +cost+ is the internal cost (for type 2 external
      # routes, the cost to the ASBR or forwarding address); +type2_cost+
      # is the type 2 metric. +advr+ is the router that advertised it.
      # External routes also carry the LSA they come from: +lsa_type+ (5,
      # or 7 with +area+ the NSSA), +lsa_metric+ and the type 7 +p_bit+.
      # Router entries also carry +address+: the router's own address on
      # the link toward us in the tree, where a virtual link sends to it.
      Route = Struct.new(:prefix, :prefix_len, :path_type, :cost, :type2_cost, :area, :next_hops,
                         :advr, :tag, :forwarding, :lsa_type, :lsa_metric, :p_bit, :address, keyword_init: true) do
        def dest_s = "#{Addr.to_s(prefix)}/#{prefix_len}"
        def area_s = area && Addr.to_s(area)

        # Same destination, same way to get there, same LSA behind it (what
        # a translation or a summary copies).
        def same_as?(o)
          o && path_type == o.path_type && cost == o.cost && type2_cost == o.type2_cost &&
            area == o.area && next_hops.sort_by(&:sort_key) == o.next_hops.sort_by(&:sort_key) &&
            tag == o.tag && forwarding == o.forwarding && lsa_type == o.lsa_type && p_bit == o.p_bit &&
            lsa_metric == o.lsa_metric
        end

        def to_s
          c = path_type == :ext2 ? "#{cost}/#{type2_cost}" : cost.to_s
          "#{dest_s} #{path_type} [#{c}] #{next_hops.map(&:to_s).join(', ')}"
        end
      end

      # +reached+: for each area whose tree was built, the vertices in it,
      # the root included: router ids, and network-LSAs by the DR's
      # interface address (their LS ID). A BGP-LS Producer withdraws what
      # SPF did not reach (RFC 9552 section 5.9).
      Table = Struct.new(:routes, :routers, :stats, :reached, keyword_init: true) do
        def initialize(routes:, routers:, stats:, reached: {})
          super
        end

        def self.empty = new(routes: {}, routers: {}, stats: { vertices: 0, areas: 0, skipped: [] }, reached: {})

        # Whether the last run reached router +id+ (Integer) in +area+.
        def reached?(area, id) = reached.dig(area, :routers)&.include?(id) == true
      end

      # What changed between two route tables: Routes added and removed,
      # and [old, new] pairs for routes that changed.
      Diff = Struct.new(:added, :changed, :removed) do
        def empty? = added.empty? && changed.empty? && removed.empty?
        def to_s = "+#{added.size} ~#{changed.size} -#{removed.size}"
      end

      def self.diff(old, new)
        added = new.reject { |k, _| old.key?(k) }.values
        removed = old.reject { |k, _| new.key?(k) }.values
        changed = new.filter_map { |k, r| (o = old[k]) && !r.same_as?(o) ? [o, r] : nil }
        Diff.new(added, changed, removed)
      end

      # Runs the whole calculation. +max_paths+ caps equal-cost next hops.
      # Each two-way link of one area's LSAs, as the shortest-path tree
      # reads them (RFC 2328 16.1): [from, to, metric, link] with vertices
      # [:router, id] and [:network, DR address], and the router-LSA link
      # (nil out of a network, whose links to its routers cost 0). TI-LFA
      # builds its graph from these, so its trees are SPF's
      # (docs/design/ti-lfa.md, "The graph"). With an +algorithm+, its
      # links only, at its metric, each direction as its originator's
      # attributes leave it (docs/design/ti-lfa-flex-algo.md, rule 1).
      def self.links(lsas, algorithm: nil)
        Calculation.new(0, [], [], 1, algorithm: algorithm).links(Area.new(id: 0, lsas: lsas))
      end

      def self.run(router_id:, areas:, externals: [], max_paths: 16)
        Calculation.new(Addr.to_i(router_id), areas, externals, max_paths).run
      end

      # A flexible algorithm's tree in one area (RFC 9350 section 13;
      # docs/design/flex-algo.md, "Calculation"): the winning FAD's
      # metric type and rules, the routers that list +number+ in
      # SR-Algorithm (+participants+, router IDs as Integers), and each
      # router's link attributes, { router ID => { [link type, link ID,
      # link data] => { affinity:, srlg:, delay: { min: }, te_metric: } } }
      # as LinkAttributes reads them.
      Algorithm = Struct.new(:number, :metric_type, :exclude_any, :include_any, :include_all, :exclude_srlg,
                             :participants, :attributes, keyword_init: true) do
        def constrained? = [exclude_any, include_any, include_all, exclude_srlg].any? { !_1.empty? }
      end

      # What Spf.flex gives: the intra-area routes of the tree, the links
      # pruned, [router ID, RouterLink, rule], and the vertices reached.
      FlexTable = Struct.new(:routes, :pruned, :reached, keyword_init: true)

      # RFC 9350 section 13.1: a path metric past 32 bits is 0xFFFFFFFF.
      MAX_FLEX_METRIC = 0xFFFF_FFFF

      # Only intra-area routes: inter-area and external prefixes wait for
      # the M flag (step 9). The routes feed the label table only.
      def self.flex(router_id:, area:, algorithm:, max_paths: 16)
        Calculation.new(Addr.to_i(router_id), [area], [], max_paths, algorithm: algorithm).run_flex
      end

      # A binary heap of [key, value], smallest key first.
      class Heap
        def initialize
          @a = []
        end

        def empty? = @a.empty?

        def push(key, value)
          @a << [key, value]
          i = @a.size - 1
          while i.positive?
            parent = (i - 1) / 2
            break if (@a.at(parent).first <=> @a.at(i).first) <= 0
            @a[parent], @a[i] = @a.at(i), @a.at(parent)
            i = parent
          end
        end

        def pop
          top = @a.first
          last = @a.pop
          unless @a.empty?
            @a[0] = last
            i = 0
            loop do
              l = 2 * i + 1
              r = l + 1
              m = i
              m = l if l < @a.size && (@a.at(l).first <=> @a.at(m).first).negative?
              m = r if r < @a.size && (@a.at(r).first <=> @a.at(m).first).negative?
              break if m == i
              @a[m], @a[i] = @a.at(i), @a.at(m)
              i = m
            end
          end
          top
        end
      end

      # One run. Vertices are [:router, id] or [:network, ls_id].
      class Calculation
        Vertex = Struct.new(:id, :lsa, :dist, :next_hops, :parents)

        def initialize(root, areas, externals, max_paths, algorithm: nil)
          @algorithm = algorithm
          @pruned = []
          @root = root
          @areas = areas
          @externals = externals
          @max_paths = max_paths
          @routes = {}
          @routers = {}
          @stats = { vertices: 0, areas: areas.size, skipped: [] }
          @bodies = {}.compare_by_identity
          @reached = {}
        end

        def run
          # Active attachments (16.2): an interface up in the area. An area
          # border router is attached to the backbone and another area
          # (RFC 3509).
          @attached = @areas.select { |a| a.interfaces.any? && a.lsas.any? { |l| l.key == [1, @root, @root] } }
          @abr = @attached.size > 1 && @attached.any? { |a| a.id.zero? }
          @backbone_routers = 0
          @transit_capable = {}
          # Transit areas before the backbone: a virtual link's next hops
          # come from the transit area's tree (16.1.1).
          @areas.sort_by { |a| a.id.zero? ? 1 : 0 }.each { |a| intra_area(a) }
          inter_area
          transit_areas
          external
          @routes.each_value { |r| finish(r) }
          @routers.each_value { |r| finish(r) }
          Table.new(routes: @routes, routers: @routers, stats: @stats, reached: @reached)
        end

        # See Spf.flex: one area's tree, under the algorithm.
        def run_flex
          @attached = []
          @backbone_routers = 0
          @transit_capable = {}
          @areas.each { |a| intra_area(a) }
          @routes.each_value { |r| finish(r) }
          FlexTable.new(routes: @routes, pruned: @pruned.uniq, reached: @reached)
        end

        # See Spf.links.
        def links(area)
          db = index(area)
          out = []
          vertices = db.routers.map { |id, lsa| Vertex.new([:router, id], lsa, 0, [], []) } +
                     db.networks.keys.filter_map { |a| (n = db.network(a)) && Vertex.new([:network, a], n, 0, [], []) }
          vertices.each do |v|
            # Under an algorithm, a router that does not take part is no
            # vertex: its own links are not edges either.
            next if v.id[0] == :router && !taking_part?(v.id[1])

            each_transit_link(db, v) { |w_id, _w, cost, link| out << [v.id, w_id, cost, link] }
          end
          out
        end

        private

        # ---- 16.1: the shortest-path tree of one area ----

        def intra_area(area)
          db = index(area)
          root_lsa = db.router(@root)
          return unless root_lsa

          tree = {}
          cand = {}
          heap = Heap.new
          v = Vertex.new([:router, @root], root_lsa, 0, [], [])
          loop do
            tree[v.id] = v
            transit_route(area, v) if v.id[0] == :network
            router_entry(area, v) if v.id[0] == :router && v.id[1] != @root
            each_transit_link(db, v) do |w_id, w_lsa, cost, link|
              next if tree.key?(w_id)
              d = add_cost(v.dist, cost)
              c = cand[w_id]
              next if c && d > c.dist
              hops = next_hops(area, v, w_id, w_lsa, link)
              # Our LSA can still list a link whose interface just went
              # down. No way out: not a path (other ways may still be).
              next if hops.empty?
              if c && d == c.dist
                c.next_hops |= hops
                c.parents << v.id
              else
                c = cand[w_id] = Vertex.new(w_id, w_lsa, d, hops, [v.id])
                # Ties: transit networks before routers (16.1 step 3).
                heap.push([d, w_id[0] == :network ? 0 : 1, w_id[1]], w_id)
              end
            end
            v = nil
            until heap.empty?
              key, id = heap.pop
              c = cand[id]
              next unless c && !tree.key?(id) && key[0] == c.dist
              v = cand.delete(id)
              break
            end
            break unless v
          end
          @stats[:vertices] += tree.size
          kinds = tree.keys.group_by(&:first)
          @reached[area.id] = { routers: kinds.fetch(:router, []).map(&:last).sort,
                                networks: kinds.fetch(:network, []).map(&:last).sort }
          @backbone_routers = tree.count { |id, _| id[0] == :router } - 1 if area.id.zero?
          # TransitCapability: a router in the tree sets the V bit (16.1).
          @transit_capable[area.id] = tree.each_value.any? do |x|
            x.id[0] == :router && (router_body(x.lsa)&.first.to_i & 4) == 4
          end
          stub_routes(area, tree)
        end

        # Router-LSAs by router id; network-LSAs by the DR's address (a
        # transit link names only the address, and after a DR change two
        # network-LSAs from different routers may share it for a while).
        Db = Struct.new(:routers, :networks, :links) do
          def router(id) = routers[id]

          def network(dr_address)
            list = networks[dr_address] or return nil
            return list.first if list.size == 1
            # The live one comes from the router that has the address.
            list.find do |n|
              r = routers[n.advr]
              links = (r && self.links.call(r)) || []
              links.any? { |l| l.type == 2 && l.id == dr_address && l.data == dr_address }
            end || list.max_by(&:advr)
          end
        end

        def index(area)
          db = Db.new({}, Hash.new { |h, k| h[k] = [] }, method(:router_links))
          area.lsas.each do |l|
            next if l.max_age?
            case l.type
            when 1 then db.routers[l.advr] = l if l.ls_id == l.advr
            when 2 then db.networks[l.ls_id] << l
            end
          end
          db
        end

        # Yields each vertex W that V links to and that links back to V
        # (the two-way check), with the cost and V's link. Under an
        # algorithm, a router that does not take part is no vertex, and a
        # link its rules prune is no edge (flex_cost).
        def each_transit_link(db, v)
          if v.id[0] == :router
            links = router_links(v.lsa) or return
            links.each do |link|
              case link.type
              when 1, 4 # point-to-point, virtual link
                w = db.router(link.id)
                next unless w && links_back?(w, v.id, link.type) && taking_part?(link.id)
                cost = flex_cost(v, link) or next
                yield [:router, link.id], w, cost, link
              when 2 # transit network; link id is the DR's address
                w = db.network(link.id)
                next unless w && links_back?(w, v.id)
                cost = flex_cost(v, link) or next
                yield [:network, link.id], w, cost, link
              end
            end
          else
            parts = network_body(v.lsa) or return
            _, attached = parts
            attached.uniq.each do |rid|
              w = db.router(rid)
              next unless w && links_back?(w, v.id) && taking_part?(rid)
              yield [:router, rid], w, 0, nil
            end
          end
        end

        # ---- RFC 9350 section 13: an algorithm's nodes and links ----

        # A router is a vertex of the algorithm's tree only if it lists the
        # algorithm: SR "MUST use such pruning". We always take part.
        def taking_part?(rid) = @algorithm.nil? || rid == @root || @algorithm.participants.include?(rid)

        # The cost of +link+ out of router V under the algorithm, or nil
        # when a rule prunes it. Section 13's rules, in order: exclude
        # admin groups, exclude SRLGs, include-any, include-all, then a
        # metric the FAD needs that the link does not send ("A metric of
        # value 0 MUST NOT be assumed"). A virtual link has no extended
        # link LSA, so no attributes: pruned under any rule or a metric
        # other than the IGP's. Without an algorithm, the router-LSA's.
        def flex_cost(v, link)
          a = @algorithm or return link.metric
          attrs = a.attributes.dig(v.id[1], [link.type, link.id, link.data]) || {}
          colors = attrs[:affinity] || []
          metric = case a.metric_type
                   when 0 then link.metric
                   when 1 then attrs.dig(:delay, :min)
                   when 2 then attrs[:te_metric]
                   end
          rule = if link.type == 4 && (a.constrained? || a.metric_type != 0) then :virtual_link
                 elsif colors.intersect?(a.exclude_any) then :exclude_any
                 elsif (attrs[:srlg] || []).intersect?(a.exclude_srlg) then :exclude_srlg
                 elsif !a.include_any.empty? && !colors.intersect?(a.include_any) then :include_any
                 elsif !(a.include_all - colors).empty? then :include_all
                 elsif metric.nil? then :no_metric
                 end
          return metric unless rule
          @pruned << [v.id[1], link, rule]
          nil
        end

        # Path costs: algorithm 0's as RFC 2328 adds them; an algorithm's
        # clamped at 0xFFFFFFFF (RFC 9350 section 13.1). A delay of 2^24 - 1
        # or a TE metric of 2^32 - 1 is still a cost: a last resort (15.3).
        def add_cost(a, b) = @algorithm ? [a + b, MAX_FLEX_METRIC].min : a + b

        def links_back?(w_lsa, v_id, type = 1)
          kind, id = v_id
          if w_lsa.type == 2
            return false unless kind == :router
            parts = network_body(w_lsa) or return false
            _, attached = parts
            attached.include?(id)
          else
            links = router_links(w_lsa) or return false
            if kind == :router
              links.any? { |l| l.type == type && l.id == id }
            else
              links.any? { |l| l.type == 2 && l.id == id }
            end
          end
        end

        # ---- 16.1.1: next hops ----

        def next_hops(area, parent, w_id, w_lsa, link)
          if parent.id == [:router, @root] && link.type == 4
            # Over a virtual link: the transit area's path to its other end.
            vl = area.interfaces.find { |i| i.virtual && i.virtual[0] == w_id[1] } or return []
            entry = @routers[[w_id[1], vl.virtual[1]]]
            entry && entry.path_type == :intra ? entry.next_hops.dup : []
          elsif parent.id == [:router, @root]
            iface = area.interfaces.reject(&:virtual).find { |i| i.address == link.data } ||
                    area.interfaces.reject(&:virtual).find { |i| i.on?(link.data) }
            return [] unless iface
            return [NextHop.new(iface.name, nil)] if w_id[0] == :network
            # The neighbor's address: its link back to us on this subnet.
            back = router_links(w_lsa).find { |l| l.type == 1 && l.id == @root && iface.on?(l.data) }
            [NextHop.new(iface.name, back&.data || iface.neighbors[w_id[1]])]
          elsif parent.id[0] == :network && parent.parents.include?([:router, @root])
            # The parent is a network we sit on. Out of the interface we
            # reach it by, the next hop is W's own address on it. Any hops
            # the network also inherited through another router stay.
            direct, via = parent.next_hops.partition { |h| h.gateway.nil? }
            addrs = router_links(w_lsa).select { |l| l.type == 2 && l.id == parent.id[1] }.map(&:data)
            direct.flat_map { |h| addrs.map { |a| NextHop.new(h.interface, a) } } + via
          else
            parent.next_hops.dup
          end
        end

        # ---- routes from the tree ----

        def transit_route(area, v)
          parts = network_body(v.lsa) or return
          mask, = parts
          return skip(v.lsa, 'network-LSA with mask 0.0.0.0') if mask.zero?
          len = prefix_len(mask, v.lsa) or return
          add_intra(area, v.id[1] & mask, len, v.dist, v.next_hops, v.lsa.advr)
        end

        # 16.1 stage 2: stub networks hang off the routers in the tree.
        def stub_routes(area, tree)
          tree.each_value do |v|
            next unless v.id[0] == :router
            links = router_links(v.lsa) or next
            links.each do |l|
              next unless l.type == 3
              len = prefix_len(l.data, v.lsa) or next
              hops = if v.id[1] == @root
                       iface = area.interfaces.reject(&:virtual).find { |i| i.on?(l.id) }
                       iface ? [NextHop.new(iface.name, nil)] : []
                     else
                       v.next_hops
                     end
              add_intra(area, l.id & l.data, len, add_cost(v.dist, l.metric), hops, v.id[1])
            end
          end
        end

        def add_intra(area, prefix, len, cost, hops, advr)
          key = [prefix, len]
          cur = @routes[key]
          # One area per entry (RFC 2328 11): of equal paths in two areas,
          # the lower area id's is kept, whatever order areas are computed.
          if cur.nil? || cur.path_type != :intra || cost < cur.cost || (cost == cur.cost && area.id < cur.area)
            @routes[key] = Route.new(prefix: prefix, prefix_len: len, path_type: :intra, cost: cost,
                                     area: area.id, next_hops: hops.dup, advr: advr)
          elsif cost == cur.cost && cur.area == area.id
            cur.next_hops |= hops
          end
        end

        # ABRs and ASBRs reached in this area (16.1 step 4).
        def router_entry(area, v)
          parts = router_body(v.lsa) or return
          flags, = parts
          return if (flags & 0x3).zero? # neither B nor E
          @routers[[v.id[1], area.id]] = Route.new(prefix: v.id[1], prefix_len: 32, path_type: :intra, cost: v.dist,
                                                    area: area.id, next_hops: v.next_hops.dup, advr: v.id[1],
                                                    tag: { abr: (flags & 1) == 1, asbr: (flags & 2) == 2,
                                                           nt: (flags & 0x10) == 0x10 },
                                                    address: parent_address(v))
        end

        # The router's address on its link to its parent in the tree (16.1
        # step 4: a virtual link's far end address). Of several parents,
        # the one our first next hop goes through.
        def parent_address(v)
          links = router_links(v.lsa) or return nil
          gw = v.next_hops.first&.gateway
          v.parents.each do |kind, id|
            cands = links.select { |l| l.type == (kind == :network ? 2 : 1) && l.id == id }
            l = cands.find { |x| x.data == gw } || cands.first
            return l.data if l
          end
          nil
        end

        # ---- 16.2: inter-area routes ----

        def inter_area
          backbone = @attached.find { |a| a.id.zero? }
          # An ABR with a live backbone (a neighbor there) looks at backbone
          # summaries only; otherwise, every attached area's (RFC 3509).
          examined = @abr && @backbone_routers.positive? ? [backbone] : @attached
          examined.each do |area|
            area.lsas.each do |l|
              next unless [3, 4].include?(l.type) && !l.max_age? && l.advr != @root
              next if l.type == 4 && l.ls_id == @root
              parts = summary_body(l) or next
              mask, metric = parts
              next if metric == LS_INFINITY
              br = @routers[[l.advr, area.id]]
              next unless br && br.tag[:abr]
              cost = br.cost + metric
              if l.type == 3
                len = prefix_len(mask, l) or next
                add_inter(@routes, [l.ls_id & mask, len], len, area, cost, br)
              else
                add_inter(@routers, [l.ls_id, area.id], 32, area, cost, br, asbr: true)
              end
            end
          end
        end

        # 16.3: an area border router attached to a transit area (one a
        # virtual link crosses, V bit set) checks that area's summaries for
        # shorter paths to backbone and inter-area destinations.
        def transit_areas
          return unless @abr
          @attached.each do |area|
            next if area.id.zero? || !transit_capable?(area)
            area.lsas.each do |l|
              next unless [3, 4].include?(l.type) && !l.max_age? && l.advr != @root
              parts = summary_body(l) or next
              mask, metric = parts
              next if metric == LS_INFINITY
              br = @routers[[l.advr, area.id]]
              next unless br && br.path_type == :intra && br.tag && br.tag[:abr]
              cur = if l.type == 3
                      len = prefix_len(mask, l) or next
                      @routes[[l.ls_id & mask, len]]
                    else
                      @routers[[l.ls_id, 0]]
                    end
              next unless cur && %i[intra inter].include?(cur.path_type) && cur.area.to_i.zero?
              cost = br.cost + metric
              if cost < cur.cost
                cur.cost = cost
                cur.next_hops = br.next_hops.dup
              elsif cost == cur.cost
                cur.next_hops |= br.next_hops
              end
            end
          end
        end

        def transit_capable?(area) = @transit_capable[area.id]

        def add_inter(table, key, len, area, cost, br, asbr: false)
          cur = table[key]
          return if cur && cur.path_type == :intra
          if cur.nil? || %i[ext1 ext2].include?(cur.path_type) || cost < cur.cost
            table[key] = Route.new(prefix: key[0], prefix_len: len, path_type: :inter, cost: cost, area: area.id,
                                   next_hops: br.next_hops.dup, advr: br.advr,
                                   tag: asbr ? { abr: false, asbr: true } : nil)
          elsif cost == cur.cost
            cur.next_hops |= br.next_hops
          end
        end

        # ---- 16.4: AS external routes ----

        def external
          index_internal
          own = @areas.flat_map { |a| a.interfaces.map(&:address) }.to_h { |x| [x, true] }
          @asbrs = Hash.new { |h, rid| h[rid] = find_asbr(rid) }
          @externals.each do |l|
            next unless l.type == 5 && !l.max_age? && l.advr != @root
            body = external_body(l) or next
            mask, e_bit, metric, fwd, tag = body
            next if metric == LS_INFINITY
            next if own[fwd] # the ASBR points back at us
            asbr = @asbrs[l.advr] or next
            if fwd.zero?
              base = asbr
              hops = asbr.next_hops
            else
              base = lookup(fwd)
              next unless base && %i[intra inter].include?(base.path_type)
              # A forwarding address on a network we sit on is the next hop.
              hops = base.next_hops.map { |h| h.gateway ? h : NextHop.new(h.interface, fwd) }
            end
            len = prefix_len(mask, l) or next
            route = Route.new(prefix: l.ls_id & mask, prefix_len: len, path_type: e_bit ? :ext2 : :ext1,
                              cost: e_bit ? base.cost : base.cost + metric, type2_cost: e_bit ? metric : nil,
                              area: nil, next_hops: hops.dup, advr: l.advr, tag: tag,
                              forwarding: fwd.zero? ? nil : fwd, lsa_type: 5, lsa_metric: metric)
            add_external([route.prefix, len], route)
          end
          @areas.select(&:nssa).each { |a| nssa_externals(a, own) }
        end

        # RFC 3101 2.5: type 7 LSAs, like type 5 but inside their NSSA: the
        # ASBR and any forwarding address must be reached within it.
        def nssa_externals(area, own)
          area.lsas.each do |l|
            next unless l.type == 7 && !l.max_age? && l.advr != @root
            body = external_body(l) or next
            mask, e_bit, metric, fwd, tag = body
            next if metric == LS_INFINITY || own[fwd]
            # A border router ignores another border router's default (P bit
            # clear), and every default in an NSSA it sends only a default
            # to; otherwise two of them route to each other (2.5 step 3).
            next if mask.zero? && @abr && (!(l.options & 0x08).positive? || area.no_summaries)
            # The originator: an ASBR, or the NSSA border router for its
            # default (2.5 step 3).
            asbr = @routers[[l.advr, area.id]]
            next unless asbr && asbr.path_type == :intra && asbr.tag && (asbr.tag[:asbr] || asbr.tag[:abr])
            if fwd.zero?
              base = asbr
              hops = asbr.next_hops
            else
              base = lookup(fwd, area: area.id) or next
              hops = base.next_hops.map { |h| h.gateway ? h : NextHop.new(h.interface, fwd) }
            end
            len = prefix_len(mask, l) or next
            route = Route.new(prefix: l.ls_id & mask, prefix_len: len, path_type: e_bit ? :ext2 : :ext1,
                              cost: e_bit ? base.cost : base.cost + metric, type2_cost: e_bit ? metric : nil,
                              area: area.id, next_hops: hops.dup, advr: l.advr, tag: tag,
                              forwarding: fwd.zero? ? nil : fwd, lsa_type: 7, lsa_metric: metric,
                              p_bit: (l.options & 0x08) != 0)
            add_external([route.prefix, len], route)
          end
        end

        def find_asbr(rid)
          @routers.select { |(id, _), r| id == rid && r.tag && r.tag[:asbr] }.values.min_by { |r| [r.cost, -r.area.to_i] }
        end

        def add_external(key, route)
          cur = @routes[key]
          if cur.nil?
            @routes[key] = route
            return
          end
          case compare_external(route, cur)
          when -1 then @routes[key] = route
          when 0 then cur.next_hops |= route.next_hops
          end
        end

        # -1 if +a+ is better than the current route +b+, 0 if as good.
        def compare_external(a, b)
          return 1 if %i[intra inter].include?(b.path_type)
          rank = { ext1: 0, ext2: 1 }
          return rank[a.path_type] <=> rank[b.path_type] unless a.path_type == b.path_type
          c = a.path_type == :ext1 ? a.cost <=> b.cost : [a.type2_cost, a.cost] <=> [b.type2_cost, b.cost]
          # Different forwarding addresses, or none: equal-cost paths, kept.
          return c unless c.zero? && a.forwarding && a.forwarding == b.forwarding
          # RFC 3101 2.5 (6e): the same route through the same forwarding
          # address: a type 7 with the P bit, then a type 5, then the
          # higher router id.
          rank = ->(r) { r.lsa_type == 7 && r.p_bit ? 0 : (r.lsa_type == 5 ? 1 : 2) }
          [rank[a], -a.advr] <=> [rank[b], -b.advr]
        end

        # Intra and inter-area routes by prefix length, for forwarding
        # addresses: externals go in after, so the index stays valid.
        def index_internal
          @internal = Hash.new { |h, k| h[k] = {} }
          @routes.each_value { |r| @internal[r.prefix_len][r.prefix] = r if %i[intra inter].include?(r.path_type) }
          @internal_lens = @internal.keys.sort.reverse
        end

        # Longest-prefix match among the internal routes.
        # With +area+, the longest match must be an intra-area route in
        # that area, or there is none (RFC 3101 2.5 step 3).
        def lookup(ip, area: nil)
          @internal_lens.each do |len|
            r = @internal[len][ip & Addr.mask(len)] or next
            return r if area.nil? || (r.path_type == :intra && r.area == area)
            return nil
          end
          nil
        end

        # ---- helpers ----

        def finish(r)
          r.next_hops = r.next_hops.uniq.sort_by(&:sort_key).first(@max_paths)
        end

        def prefix_len(mask, lsa)
          Addr.prefix_len(mask)
        rescue ArgumentError
          skip(lsa, "mask #{Addr.to_s(mask)} is not contiguous")
        end

        # Bodies are parsed once per run: Dijkstra looks at each LSA from
        # both ends of every link.
        def router_body(lsa)
          @bodies.fetch(lsa) do
            @bodies[lsa] = begin
              lsa.router_body
            rescue Lsa::Error => e
              skip(lsa, e)
            end
          end
        end

        def router_links(lsa)
          router_body(lsa)&.last
        end

        def network_body(lsa)
          @bodies.fetch(lsa) do
            @bodies[lsa] = begin
              lsa.network_body
            rescue Lsa::Error => e
              skip(lsa, e)
            end
          end
        end

        def summary_body(lsa)
          b = lsa.body
          return skip(lsa, 'summary body too short') if b.bytesize < 8
          mask, metric = b.unpack('NN')
          [mask, metric & 0xff_ffff]
        end

        def external_body(lsa)
          b = lsa.body
          return skip(lsa, 'external body too short') if b.bytesize < 16
          mask, m, fwd, tag = b.unpack('NNNN')
          [mask, (m >> 31) == 1, m & 0xff_ffff, fwd, tag]
        end

        def skip(lsa, why)
          @stats[:skipped] << "#{lsa.id_string}: #{why.respond_to?(:message) ? why.message : why}"
          nil
        end
      end
    end
  end
end
