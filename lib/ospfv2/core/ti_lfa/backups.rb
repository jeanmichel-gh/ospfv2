# frozen_string_literal: true

require_relative 'graph'
require_relative '../sr_labels'

module OSPFv2
  module Core
    class TiLfa
      # TI-LFA's backups for an Instance's routes, after SPF and the label
      # table (docs/design/ti-lfa.md, "From repair to route"; step 2a).
      # For each interface with TI-LFA, in its area: each route whose
      # primary next hops all leave on that interface gets a backup, a next
      # hop and the labels to push, or the reason it has none. It computes
      # and changes nothing; the FIB installs what #installable gives
      # (step 2b). Ported from isisd's Spf::Backups.
      #
      # The failure, X, is our link: to the neighbor on a point-to-point
      # interface, or to the network on a broadcast one. Losing a broadcast
      # interface loses the whole segment, and RFC 5286 section 3.3 asks the
      # alternate to avoid the pseudonode.
      #
      # With node protection (step 3), X is the neighbor F the route's next
      # hops lead to. A route the node failure leaves unprotected takes the
      # link failure's backup where there is one, +fallback+; F's own
      # prefixes always do, since nothing avoids the node they are on. As
      # isisd, and FRR's "node-protection link-fallback". On a broadcast
      # interface X is F and our link to the network together: RFC 5286
      # section 3.3, a node-protecting alternate there "is not
      # automatically link-protecting". A route over that network through
      # more than one of its routers has no one F, and takes the link's
      # backup, +fallback+, counted with the lowest of their router IDs.
      #
      # The destination of a route is its advertising router, Route#advr:
      # RFC 5286 section 6.1's simplification for a prefix several routers
      # advertise. A transit network's prefix is the DR's, which originates
      # the network-LSA.
      #
      # The labels, top first, as RFC 9855 section 7.1 has them for MPLS:
      #
      # * each segment of the repair: a Node-SID as its index in the SRGB of
      #   the router the packet leaves for (RFC 8660 section 2.10.1), an
      #   Adj-SID as its label;
      # * then the route's own Prefix-SID in Q's SRGB (7.1 rule 2), unless Q
      #   advertises the prefix. A route without one has the repair's labels
      #   alone and goes on from Q as IP.
      #
      # An inter-area or external route is repaired toward its exit in the
      # area, E: an ABR, an ASBR, or the exit of the route to its forwarding
      # address (docs/design/ti-lfa-inter-area.md, step 7). Its labels are
      # the repair's, E's Node-SID in Q's SRGB unless Q is E, and the
      # route's Prefix-SID in E's SRGB.
      #
      # OSPF's own reasons (docs/design/ti-lfa.md): :virtual_link, a route
      # whose next hop is in another area than its own, so through a
      # virtual link, which is not in the transit area's graph (RFC 5286
      # section 6.3 a), or an inter-area or external route in an area a
      # virtual link crosses; :alternate_abr, :asbr_in_areas and
      # :external_in_areas, 6.3 b to d. And :no_label, a label no SRGB
      # gives, and :too_deep at maximum_labels.
      class Backups
        # A route's backup: the interface and the next hop's address it
        # leaves by, the labels top first, and the repair. +fallback+ is
        # for node protection's link fallback, step 3. +held+: kept from
        # the last computation while the route still goes out an interface
        # that is gone (docs/design/ti-lfa-held-backups.md). +exit+: an
        # inter-area or external route's exit, E, as a graph node.
        #
        # +algorithm+: N, for a flexible algorithm's label route
        # (docs/design/ti-lfa-flex-algo.md); nil for algorithm 0. +fad+:
        # N's winning FAD when it was computed, its originator and itself,
        # which rule 5 checks a held backup against.
        Backup = Struct.new(:interface, :gateway, :labels, :repair, :fallback, :held, :exit, :algorithm, :fad) do
          def protected? = true

          # :link or :node, what it protects against.
          def protects = repair.failure.kind
        end

        # No backup, and why.
        Unprotected = Struct.new(:reason, :failure) do
          def protected? = false
        end

        # Another primary next hop survives the failure.
        Ecmp = Struct.new(:failure, :fallback) do
          def protected? = true
        end

        # What one protected interface gave, or under node protection one
        # neighbor on it. +neighbor+ is the router ID on a point-to-point
        # interface, and of F under node protection; +network+ the DR's
        # address on a broadcast one. +fallback+ counts the routes that took
        # the link's backup because the node left them unprotected. +held+:
        # the interface is gone, and these are the routes still out of it,
        # with the backups they had (docs/design/ti-lfa-held-backups.md).
        # +algorithm+: 0, or the flexible algorithm whose label routes it
        # counts.
        Summary = Struct.new(:area, :interface, :neighbor, :network, :mode, :protected, :ecmp, :unprotected,
                             :fallback, :held, :algorithm, keyword_init: true)

        # Per area: how many trees, how long it took.
        Run = Struct.new(:trees, :seconds)

        attr_reader :routes, :labels, :summaries, :areas, :maximum_labels

        # Each flexible algorithm's label routes' backups (Backup, Ecmp or
        # Unprotected): { [N, "p/len"] => backup }. #labels has them by
        # in-label too.
        attr_reader :flex

        # +interfaces+: name => :link or :node, the interfaces with TI-LFA.
        # +maximum_labels+: the most labels a backup pushes. +previous+: the
        # last computation's Backups, whose backups a gone interface's
        # routes keep until SPF moves them.
        def initialize(instance, interfaces:, maximum_labels: MAX_DEPTH, previous: nil)
          @i = instance
          @previous = previous
          @summary_of = {} # route dest => the Summary it was counted in
          @failed = instance.failed_adjacencies
          @repairs = {}       # route dest => the Backup the FIB takes now
          @surviving = {}     # route dest => its next hops the failure left
          @kept = []          # interfaces with TI-LFA not computed again
          @label_repairs = {} # in-label => [interface, gateway, labels]
          @repaired_through = Hash.new(0) # [interface, address] => routes
          @me = [:router, instance.router_id]
          @interfaces = interfaces
          @maximum_labels = maximum_labels
          @routes = {}
          @labels = {}
          @summaries = []
          @areas = {}
          @algorithm = 0      # the algorithm being computed
          @flex = {}
          @flex_repairs = {}  # [N, dest] => Taken, its route and the Backup taken now
          @label_surviving = {} # N's in-label => its next hops the failure left
          @withdrawn = []     # N's in-labels with no route until SPF (rule 5)
          @withdrawn_routes = [] # IP routes with no route until SPF (a hold)
          @spf_hold = instance.respond_to?(:ti_lfa_hold) ? instance.ti_lfa_hold : nil
          @graphs = {}        # [area id, N] => N's graph
        end

        def compute
          # An interface with a failed adjacency is not computed again:
          # the graph is the last SPF's LSDB, which still has the failed
          # neighbor, and the interface may have a new DR whose network-LSA
          # is not in it yet. Its routes keep the last computation's
          # backups, the repairs for this failure (hold, below).
          failing = @failed.each_key.map(&:first)
          ifaces = @interfaces.filter_map do |name, mode|
            i = @i.interfaces[name]
            i && i.up? && !i.passive? && !failing.include?(name) ? [i, mode] : nil
          end
          @kept = @interfaces.keys - ifaces.map { _1[0].name }
          ifaces.group_by { |i, _| i.area.id }.sort.each do |aid, list|
            started = @i.loop.clock.now
            graph = Graph.from_instance(@i, aid)
            # docs/design/ti-lfa-lsdb-first.md: our link is not in the
            # graph when the far end no longer lists it (RFC 2328 section
            # 16.1 (2)(b)), so the LSDB already shows the failure, before
            # any detection of ours. Nothing on it to protect against, and
            # the routes the last SPF sends out it keep their backups.
            gone, list = list.partition { |i, _| (t = target_of(i)) && graph.keys(@me, t).empty? }
            @kept += gone.map { _1[0].name }
            ti = @ti = TiLfa.new(graph, root: @me, max_depth: @maximum_labels)
            list.sort_by { |i, _| i.name }.each { |i, mode| protect(graph, ti, aid, i, mode) }
            trees = graph.trees + flex_protect(aid, list)
            @areas[aid] = Run.new(trees, @i.loop.clock.now - started)
          end
          hold
          @algorithm = 0
          repair
          apply_hold
          flex_repair
          apply_flex_hold
          label_backups
          self
        end

        # The flexible algorithms ospfd takes part in, in +aid+, with a tree.
        def algorithms(aid) = (@i.respond_to?(:flex_trees) && @i.flex_trees || {}).keys.select { _1[0] == aid }.map(&:last).sort

        # Each algorithm N's label routes in +aid+, on its own graph
        # (docs/design/ti-lfa-flex-algo.md, rules 1 to 3). An interface
        # whose link N prunes carries none of N's routes. The trees counted.
        def flex_protect(aid, list)
          algorithms(aid).sum do |n|
            @algorithm = n
            graph = graph_for(aid, n)
            ti = @ti = TiLfa.new(graph, root: @me, max_depth: @maximum_labels)
            list.sort_by { |i, _| i.name }.each do |i, mode|
              t = target_of(i)
              next if t.nil? || graph.keys(@me, t).empty?

              protect(graph, ti, aid, i, mode)
            end
            graph.trees
          ensure
            @algorithm = 0
          end
        end

        def graph_for(aid, n) = @graphs[[aid, n]] ||= Graph.from_instance(@i, aid, algorithm: n)

        # The repairs taken now (docs/design/ti-lfa-repair-on-detection.md):
        # route dest => Backup, for each route whose next hops all go
        # through a failed adjacency.
        attr_reader :repairs

        # Route dest => the next hops a failure left it, for a route with
        # some through a failed adjacency and some not.
        attr_reader :surviving

        # In-label => [interface, gateway, labels top first], the label
        # route of a repaired route's Prefix-SID. Empty labels pop.
        attr_reader :label_repairs

        # How many routes the failure of the adjacency on +ifname+ to
        # +address+ repaired; with +algorithm+ N, how many of N's label
        # routes.
        def repaired_through(ifname, address, algorithm = 0)
          @repaired_through[algorithm.zero? ? [ifname, address] : [ifname, address, algorithm]]
        end

        # N's in-label => the next hops a failure left its label route.
        attr_reader :label_surviving

        # N's in-labels whose label route is withdrawn until SPF gives it
        # next hops (docs/design/ti-lfa-flex-algo.md, rule 5).
        attr_reader :withdrawn

        # [N, dest] => the Backup N's label route takes now.
        def flex_repairs = @flex_repairs.transform_values(&:backup)

        # [N, dest] => Taken: N's route as it was, and the Backup it takes.
        def flex_taken = @flex_repairs

        # "p/len" of the IP routes withdrawn until SPF runs: held routes
        # whose repair failed with no safe fallback
        # (docs/design/ti-lfa-hold.md, "How the hold ends", check 4).
        attr_reader :withdrawn_routes

        # All the FIB takes from here, to tell a change.
        def forwarding
          [installable, @repairs.transform_values { [_1.interface, _1.gateway, _1.labels] }.sort.to_h,
           @surviving.transform_values { |hops| hops.map(&:sort_key).sort }.sort.to_h, @label_repairs.sort.to_h,
           @label_surviving.transform_values { |hops| hops.map(&:sort_key).sort }.sort.to_h, @withdrawn.sort,
           @withdrawn_routes.sort]
        end

        # What the FIB installs: each backup's next hop and labels, by
        # prefix. Equal when nothing to install changed.
        def installable
          @routes.filter_map { |d, b| [d, [b.interface, b.gateway, b.labels]] if b.is_a?(Backup) }.sort.to_h
        end

        # The summaries as plain data, for the event and to tell a change.
        def to_data
          @summaries.map do |s|
            { area: Addr.to_s(s.area), interface: s.interface, neighbor: s.neighbor && Addr.to_s(s.neighbor),
              network: s.network && Addr.to_s(s.network), mode: s.mode.to_s, protected: s.protected, ecmp: s.ecmp,
              fallback: s.fallback, unprotected: s.unprotected.sort.to_h.transform_keys(&:to_s), held: s.held,
              algorithm: s.algorithm }.compact
          end
        end

        # The Summary a route's backup was counted in: by "p/len" for
        # algorithm 0, by [N, "p/len"] for N.
        def summary_of(key) = @summary_of[key]

        private

        # docs/design/ti-lfa-held-backups.md. An interface with TI-LFA that
        # is gone or down protects nothing now, nor one whose neighbor
        # failed (docs/design/ti-lfa-repair-on-detection.md). But the route
        # table is the last SPF's, and until SPF runs again (RFC 8405's
        # back-off, up to its long delay) routes still go through them.
        # Each keeps the backup the last computation gave it, the repair
        # for this very failure, unless this computation gave it one. So
        # does each route out of an interface not computed again, failed
        # or not: a second failure there needs it. A Backup whose own way
        # out failed too is dropped. Once SPF moves the routes, nothing
        # goes through the failure and nothing is held.
        def hold
          return unless @previous

          held = {}.compare_by_identity # the last computation's Summary => its held one
          ([0] + held_algorithms).each do |n|
            @algorithm = n
            @interfaces.each_key.sort.each do |name|
              routes_through(name).each do |route, on|
                key = key_of(route.dest_s)
                next if table.key?(key)
                next unless @kept.include?(name) || on.any? { failed?(_1.interface, _1.gateway) }

                b = (n.zero? ? @previous.routes : @previous.flex)[key] or next
                was = @previous.summary_of(key) or next
                next if b.is_a?(Backup) && failed?(b.interface, b.gateway)

                b = b.dup.tap { _1.held = true } if b.is_a?(Backup)
                b = recheck(route, b) unless n.zero?
                summary = held[was] ||= was.dup.tap do |s|
                  s.protected = s.ecmp = s.fallback = 0
                  s.unprotected = Hash.new(0)
                  s.held = true
                end
                record(summary, route, b)
              end
            end
          end
          @algorithm = 0
          held.each_value do |s|
            @summaries << s
            @areas[s.area] ||= @previous.areas[s.area]
          end
        end

        # The algorithms whose backups may be held: those computed last
        # time and those with a tree now.
        def held_algorithms
          (@previous.flex.keys.map(&:first) + (@i.respond_to?(:flex_trees) && @i.flex_trees || {}).keys.map(&:last)).uniq.sort
        end

        # docs/design/ti-lfa-flex-algo.md, rule 5: a held backup of N
        # checked against N as it is now, then encoded again from its
        # segments with the bindings of now. N's winning FAD, its
        # originator and whether we take part; each Adj-SID an edge of N's
        # graph, the way it is used; each Node-SID's router in N with a
        # Node-SID for N; the first hop's link an edge. Encoding again
        # takes every label as it is advertised now; a missing one fails.
        # A backup that fails is Unprotected, :constraints_changed: it is
        # not computed again, since the graph of now is what made it held.
        def recheck(route, b)
          return b unless b.is_a?(Backup)

          aid = route.area
          n = @algorithm
          gone = Unprotected.new(:constraints_changed, b.repair.failure)
          # N as it is now, read once per computation, not once per route.
          now = (@now_flex ||= {}).fetch([aid, n]) { @now_flex[[aid, n]] = @i.flex_now(aid, n) }
          return gone unless now && b.fad == [now[:winner], now[:fad]]

          graph = (@now_graphs ||= {})[[aid, n]] ||= Graph.from_instance(@i, aid, algorithm: n, calculation: now[:algorithm])
          rep = b.repair
          return gone unless edge?(graph, @me, rep.via || rep.first_hop, rep.key)
          return gone unless rep.via.nil? || edge?(graph, rep.via, rep.first_hop, nil)

          rep.segments.each do |seg|
            if seg[:node]
              return gone unless graph.node_sids.key?(seg[:node])
            elsif !edge?(graph, *seg[:adj], seg[:key])
              return gone
            end
          end
          again = encode(graph, aid, route, rep)
          return gone unless again.is_a?(Backup)

          b.labels = again.labels
          b.gateway = again.gateway
          b.interface = again.interface
          b
        end

        # Whether N's graph has the edge from +from+ to +to+ over +key+;
        # with no key, across a network (a LAN Adj-SID) or by any link.
        def edge?(graph, from, to, key)
          return true if graph.keys(from, to).include?(key)
          return false unless key.nil?

          !graph.keys(from, to).empty? ||
            graph.neighbors(from).any? { |w| graph.pseudonode?(w) && !graph.keys(w, to).empty? }
        end

        # N's winning FAD in +aid+ as the last SPF run selected it, while we
        # take part, as [its originator, the FAD], or nil. The one a backup
        # was computed under.
        def fad_of(aid, n)
          fad = @i.respond_to?(:flex_definitions) && @i.flex_definitions&.dig(aid, n) or return nil
          [@i.flex_algo(aid).dig(n, :winner, :router_id), fad]
        end

        # The table of the algorithm being computed, and a route's key in it.
        def table = @algorithm.zero? ? @routes : @flex

        def key_of(dest) = @algorithm.zero? ? dest : [@algorithm, dest]

        # Whether the way out by +ifname+ to +gateway+ failed: its interface
        # is gone or down, or its adjacency left Full.
        def failed?(ifname, gateway)
          !@i.interfaces[ifname]&.up? || @failed.key?([ifname, gateway])
        end

        # RFC 5286 section 4: on a failure, "1. Remove the primary next-hop
        # associated with the failure. 2. Install the loop-free alternate".
        # Only next hops out of an interface with TI-LFA count. A route left
        # with none takes its Backup, if that one's own way out is up.
        def repair
          @i.route_table.routes.each_value do |route|
            gone = route.next_hops.select { |h| @interfaces.key?(h.interface) && failed?(h.interface, h.gateway) }
            next if gone.empty?

            dest = route.dest_s
            live = route.next_hops - gone
            if !live.empty?
              @surviving[dest] = live
            elsif (b = @routes[dest]).is_a?(Backup) && !failed?(b.interface, b.gateway)
              @repairs[dest] = b
              gone.map { [_1.interface, _1.gateway] }.uniq.each { @repaired_through[_1] += 1 }
            end
          end
        end

        # docs/design/ti-lfa-hold.md, "How the hold ends". A held route
        # stays on its repair while the repair is valid, its interface up
        # and its first hop not failed (check 2); else takes a safe
        # fallback while the fallbacks' proof holds (check 3); else is
        # withdrawn, IP and label route, until SPF gives it routes (check
        # 4). While the hold runs and after it ended other than by its
        # delay, until the next SPF run.
        def apply_hold
          h = @spf_hold or return
          routes = @i.route_table.routes.values.to_h { [_1.dest_s, _1] }
          ins = @i.sr_labels&.in_labels || {}
          h.routes.each do |dest, b|
            route = routes[dest] or next
            if !failed?(b.interface, b.gateway)
              @repairs[dest] = b
            elsif !(hops = safe(h, dest, route.next_hops)).empty?
              @surviving[dest] = hops
            else
              @withdrawn_routes << dest
              ins[dest] && @withdrawn << ins[dest]
            end
          end
        end

        # The same for N's held label routes, after rule 5: a repair rule 5
        # drops is withdrawn first, with no fallback tried
        # (docs/design/ti-lfa-flex-algo.md, rule 5; check 1).
        def apply_flex_hold
          h = @spf_hold or return
          sids = @i.sr_labels&.flex_sids || {}
          trees = @i.respond_to?(:flex_trees) && @i.flex_trees || {}
          h.flex.each do |(n, dest), b|
            route = trees.select { |(_, m), _| m == n }.each_value.lazy.filter_map { |t| t.routes.each_value.find { _1.dest_s == dest } }.first
            label = route && sids.dig([n, dest], :in_label) or next
            @algorithm = n
            c = recheck(route, b.dup)
            @algorithm = 0
            if !c.is_a?(Backup)
              @withdrawn << label
            elsif !failed?(c.interface, c.gateway)
              @flex_repairs[[n, dest]] = Taken.new(route, c)
            elsif !(hops = safe(h, [n, dest], route.next_hops)).empty?
              @label_surviving[label] = hops
            else
              @withdrawn << label
            end
          end
          @withdrawn.uniq!
        end

        # A held route's safe fallbacks among +now+, its next hops, that are
        # alive; none once a change voided their proof.
        def safe(hold, key, now)
          return [] unless hold.proof

          (hold.fallbacks[key] || []).select { |x| now.include?(x) && !failed?(x.interface, x.gateway) }
        end

        # The failure of +iface+: our link to the neighbor, or to the
        # network; with node protection, each neighbor. A point-to-point
        # interface with no full neighbor has nothing to protect.
        def protect(graph, ti, aid, iface, mode)
          target = target_of(iface) or return
          # Our link's key is our address on it, the router-LSA link data.
          key = graph.keys(@me, target).include?(iface.address) ? iface.address : :all
          link = ti.link(target, key)
          found_link = ti.protect(link)
          through = routes_through(iface.name)
          if mode == :node
            protect_nodes(graph, ti, aid, iface, target, key, through, link, found_link)
          else
            summary = summary_for(aid, iface, iface.p2p? ? target[1] : nil, :link)
            through.each do |route, on|
              record(summary, route, backup_of(graph, aid, route, on, found_link, link))
            end
            @summaries << summary
          end
        end

        # What losing +iface+ loses, as a graph node: the Full neighbor on a
        # point-to-point interface, the DR's network on a broadcast one. Nil
        # when there is none.
        def target_of(iface)
          if iface.p2p?
            nbr = iface.full_neighbors.first or return nil
            [:router, nbr.router_id]
          elsif !iface.dr.zero? && !iface.full_neighbors.empty?
            [:network, iface.dr]
          end
        end

        # The routes whose next hops leave on interface +name+, with those
        # hops. Not a network of ours on it: nothing to repair there.
        def routes_through(name)
          table_routes(name).sort_by { [_1.prefix, _1.prefix_len] }.filter_map do |route|
            on = route.next_hops.select { _1.interface == name }
            [route, on] unless on.empty? || on.any? { _1.gateway.nil? }
          end
        end

        # The routes of the algorithm being computed: SPF's for 0, N's tree
        # in the area of interface +name+ for N. routes_through keeps those
        # out of +name+.
        def table_routes(name = nil)
          return @i.route_table.routes.values if @algorithm.zero?

          # A gone interface has no area left: N's tree in every area.
          aid = name && @i.interfaces[name]&.area&.id
          aids = aid ? [aid] : algorithms_areas
          aids.flat_map { |aid| (@i.flex_trees[[aid, @algorithm]]&.routes || {}).values }
        end

        def algorithms_areas = @i.flex_trees.keys.select { _1[1] == @algorithm }.map(&:first)

        # Node protection: each route against the neighbor F its hops on
        # +iface+ lead to, else the link's backup as a fallback.
        def protect_nodes(graph, ti, aid, iface, target, key, through, link, found_link)
          summaries = {}
          found = {}
          through.each do |route, on|
            routers = on.map { router_of(_1) }.uniq
            f = routers.compact.min
            summary = summaries[f] ||= summary_for(aid, iface, f, :node)
            if routers.size != 1 || f.nil?
              # No one F: over a network through several of its routers.
              b = backup_of(graph, aid, route, on, found_link, link)
              record(summary, route, fallback(b) || b)
              next
            end
            node = [:router, f]
            failure, results = found[f] ||= begin
              x = iface.p2p? ? ti.node(node) : ti.node(node, via: target, key: key)
              [x, ti.protect(x)]
            end
            # F's next hops on other interfaces go with it.
            cut = route.next_hops.select { |h| h.interface == iface.name || router_of(h) == f }
            backup = backup_of(graph, aid, route, cut, results, failure)
            backup = fallback(backup_of(graph, aid, route, on, found_link, link)) || backup unless backup.protected?
            record(summary, route, backup)
          end
          summaries.sort_by { |f, _| f || 0 }.each { |_, s| @summaries << s }
        end

        # A link backup taken under node protection, or nil when the link
        # has none either.
        def fallback(backup)
          return nil unless backup.protected?

          backup.fallback = true
          backup
        end

        def summary_for(aid, iface, neighbor, mode)
          Summary.new(area: aid, interface: iface.name, neighbor: neighbor, network: iface.p2p? ? nil : iface.dr,
                      mode: mode, protected: 0, ecmp: 0, unprotected: Hash.new(0), fallback: 0, algorithm: @algorithm)
        end

        # The router ID a next hop leads to, by its gateway's neighbor.
        def router_of(hop)
          @i.interfaces[hop.interface]&.neighbors&.each_value&.find { _1.address == hop.gateway }&.router_id
        end

        def record(summary, route, backup)
          key = key_of(route.dest_s)
          table[key] = backup
          @summary_of[key] = summary
          count(summary, backup)
        end

        # +cut+: the route's next hops the failure takes.
        def backup_of(graph, aid, route, cut, found, failure)
          return Ecmp.new(failure) if cut.size < route.next_hops.size
          return Unprotected.new(:virtual_link, failure) if route.area && route.area != aid
          return exit_backup(graph, aid, route, found, failure) if route.path_type != :intra

          case (r = found[[:router, route.advr]])
          when TiLfa::Repair then encode(graph, aid, route, r)
          when TiLfa::Unprotected then Unprotected.new(r.reason, failure)
          when TiLfa::Ecmp then Ecmp.new(failure)
          else Unprotected.new(:no_path, failure)
          end
        end

        # ---- inter-area and external routes, docs/design/ti-lfa-inter-area.md ----

        # The repair toward the route's post-convergence exit, E: the one
        # with the least distance after the failure plus the cost past it,
        # the lowest router ID on a tie (RFC 5286 section 6.1's SHOULD).
        def exit_backup(graph, aid, route, found, failure)
          reason = area_unsafe(aid) || (route.path_type != :inter && external_unsafe(aid, route))
          return Unprotected.new(reason, failure) if reason

          post = @ti.post(failure)
          best = exits(aid, route).filter_map do |node, cost|
            d = post.dist[node] or next
            [cost.call(d), node[1], node]
          end.min
          return Unprotected.new(:no_path, failure) unless best

          e = best[2]
          r = found[e]
          r = @ti.repair(e, failure) unless r.is_a?(TiLfa::Repair) || r.is_a?(TiLfa::Unprotected)
          r.is_a?(TiLfa::Repair) ? encode(graph, aid, route, r, exit: e) : Unprotected.new(r.reason, failure)
        end

        # [exit, cost of a distance to it] for each exit of +route+ in +aid+.
        # The cost is what SPF compares (RFC 2328 16.2, 16.4): for a type 2
        # external, the external metric first.
        def exits(aid, route)
          return summary_exits(aid, route.prefix, route.prefix_len).map { |e, m| [e, ->(d) { [d + m] }] } if route.path_type == :inter

          ext2 = route.path_type == :ext2
          external_lsas(aid, route).flat_map do |_, metric, fwd, asbr|
            external_exits(aid, fwd, asbr, route).map do |e, m|
              [e, ext2 ? ->(d) { [metric, d + m] } : ->(d) { [d + m + metric] }]
            end
          end
        end

        # The ABRs in +aid+ whose type 3 for prefix/len SPF reads, with its
        # metric (RFC 2328 16.2 steps 1 to 4).
        def summary_exits(aid, prefix, len)
          area_lsas(aid).filter_map do |l|
            next unless l.type == 3 && l.advr != @i.router_id && !l.max_age? && l.body.bytesize >= 8

            mask, metric = l.body.unpack('NN')
            metric &= LS_INFINITY
            next unless metric < LS_INFINITY && (l.ls_id & mask) == prefix && mask_len(mask) == len
            next unless router_flags(aid, l.advr)&.anybits?(B_BIT)

            [[:router, l.advr], metric]
          end
        end

        # The exits toward one AS-external or NSSA LSA, with the cost past
        # each. With a forwarding address, the exits of the route to it
        # (RFC 5286 section 6.3.1); without, the ASBR in +aid+, or the
        # ABRs with a type 4 for it.
        def external_exits(aid, fwd, asbr, route)
          unless fwd.zero?
            fa = fa_route(fwd) or return []
            return [] unless fa.area == aid
            return summary_exits(aid, fa.prefix, fa.prefix_len) if fa.path_type == :inter

            d = @ti.primary.dist[[:router, fa.advr]] or return []
            return [[[:router, fa.advr], fa.cost - d]]
          end
          return [[[:router, asbr], 0]] if router_flags(aid, asbr)&.anybits?(E_BIT)
          return [] if route.lsa_type == 7

          area_lsas(aid).filter_map do |l|
            next unless l.type == 4 && l.ls_id == asbr && l.advr != @i.router_id && !l.max_age? && l.body.bytesize >= 8

            metric = l.body.unpack1('@4N') & LS_INFINITY
            next unless metric < LS_INFINITY && router_flags(aid, l.advr)&.anybits?(B_BIT)

            [[:router, l.advr], metric]
          end
        end

        # The usable LSAs for an external route's prefix, of its type:
        # [lsa, metric, forwarding address, ASBR] (RFC 2328 16.4 steps 1 to
        # 3; RFC 3101 2.5 for type 7).
        def external_lsas(aid, route)
          db = route.lsa_type == 7 ? area_lsas(route.area) : @i.as_lsdb.live
          type = route.lsa_type == 7 ? 7 : 5
          own = @i.interfaces.each_value.to_h { [_1.address, true] }
          db.filter_map do |l|
            next unless l.type == type && l.advr != @i.router_id && !l.max_age? && l.body.bytesize >= 16

            mask, m, fwd = l.body.unpack('NNN')
            metric = m & LS_INFINITY
            next unless metric < LS_INFINITY && !own[fwd] && (m >> 31 == 1) == (route.path_type == :ext2)
            next unless (l.ls_id & mask) == route.prefix && mask_len(mask) == route.prefix_len

            [l, metric, fwd, l.advr]
          end
        end

        # RFC 5286 section 6.3 a and b, for the whole area, or nil. a: a
        # router-LSA in +aid+ with the V bit, or a virtual link in the
        # backbone. b: seen from the backbone, an ABR of +aid+ with no
        # adjacency in its backbone router-LSA, so no active backbone
        # connection (RFC 3509 section 2.1); it reads every area's summaries.
        def area_unsafe(aid)
          (@unsafe ||= {}).fetch(aid) do
            @unsafe[aid] = if area_lsas(aid).any? { _1.type == 1 && router_flags(aid, _1.advr)&.anybits?(V_BIT) } ||
                              (aid.zero? && area_lsas(aid).any? { |l| l.type == 1 && links(l).any? { _1.type == 4 } })
                             :virtual_link
                           elsif !aid.zero? && @i.areas[0] && alternate_abr?(aid)
                             :alternate_abr
                           end
          end
        end

        def alternate_abr?(aid)
          area_lsas(aid).any? do |l|
            next false unless l.type == 1 && l.advr != @i.router_id && router_flags(aid, l.advr)&.anybits?(B_BIT)

            bb = area_lsas(0).find { _1.type == 1 && _1.ls_id == l.advr }
            bb.nil? || links(bb).none? { [1, 2, 4].include?(_1.type) }
          end
        end

        # RFC 5286 section 6.3 c and d for an external route, or nil. c: one
        # of its ASBRs is an ABR in +aid+, or SPF reached it in more than one
        # area. d: its ASBRs or forwarding addresses are reached in
        # different areas.
        def external_unsafe(aid, route)
          lsas = external_lsas(aid, route)
          routers = @i.route_table.routers
          if lsas.any? { |_, _, _, asbr| router_flags(aid, asbr)&.anybits?(B_BIT) || routers.keys.count { _1[0] == asbr } > 1 }
            return :asbr_in_areas
          end

          areas = lsas.map do |_, _, fwd, asbr|
            fwd.zero? ? routers.select { |(id, _), _| id == asbr }.values.min_by(&:cost)&.area : fa_route(fwd)&.area
          end
          areas.compact.uniq.size > 1 ? :external_in_areas : nil
        end

        # The intra-area or inter-area route a forwarding address resolves
        # to, the longest match (RFC 2328 16.4 step 3).
        def fa_route(fwd)
          @i.route_table.routes.values.select { %i[intra inter].include?(_1.path_type) && (fwd & Addr.mask(_1.prefix_len)) == _1.prefix }
            .max_by(&:prefix_len)
        end

        def area_lsas(aid) = (@area_lsas ||= {})[aid] ||= (@i.areas[aid]&.lsdb&.live || [])

        # A router-LSA's flags in +aid+: B 1, E 2, V 4. nil when it has none.
        def router_flags(aid, rid)
          l = area_lsas(aid).find { _1.type == 1 && _1.ls_id == rid } or return nil
          l.router_body[0]
        rescue Lsa::Error
          nil
        end

        def links(lsa)
          lsa.router_links
        rescue Lsa::Error
          []
        end

        def mask_len(mask)
          Addr.prefix_len(mask)
        rescue ArgumentError
          -1
        end

        B_BIT = 1
        E_BIT = 2
        V_BIT = 4
        LS_INFINITY = Spf::LS_INFINITY

        # The repair as a next hop and labels, or Unprotected. With +exit+,
        # E's Node-SID in Q's SRGB unless Q is E, then the route's
        # Prefix-SID in E's SRGB (docs/design/ti-lfa-inter-area.md).
        def encode(graph, aid, route, rep, exit: nil)
          out = @i.interfaces.each_value.find { _1.address == rep.key && _1.area.id == aid }
          nbr = out&.neighbors&.each_value&.find { _1.router_id == rep.first_hop[1] }
          return Unprotected.new(:no_path, rep.failure) unless nbr

          labels = rep.segments.map do |s|
            if s[:node]
              SrLabels.label_at(srgb(aid, rep.first_hop), graph.node_sids[s[:node]])
            else
              graph.adj_sid(*s[:adj], s[:key])
            end
          end
          sid = sid_for(route.dest_s, @algorithm)
          if exit
            unless rep.q == exit
              index = graph.node_sids[exit] or return Unprotected.new(:no_sid, rep.failure)
              labels << SrLabels.label_at(srgb(aid, rep.q), index)
            end
            labels << SrLabels.label_at(srgb(aid, exit), sid[:index]) if sid
          elsif sid && rep.q != [:router, route.advr]
            labels << SrLabels.label_at(srgb(aid, rep.q), sid[:index])
          end
          return Unprotected.new(:no_label, rep.failure) if labels.any?(&:nil?)
          return Unprotected.new(:too_deep, rep.failure) if labels.size > @maximum_labels

          n = @algorithm
          Backup.new(out.name, nbr.address, labels, rep, false, nil, exit, n.zero? ? nil : n, n.zero? ? nil : fad_of(aid, n))
        end

        # The route's Prefix-SID for algorithm +n+: { index:, flags:, ... }.
        def sid_for(dest, n)
          n.zero? ? @i.sr_labels&.sids&.[](dest) : @i.sr_labels&.flex_sids&.[]([n, dest])
        end

        # A router's SRGB in +aid+, as the label table read it.
        def srgb(aid, node)
          @i.sr_labels&.nodes&.[]([aid, Addr.to_s(node[1])])&.srgb || []
        end

        # A Prefix-SID's label route backs up as its prefix does; a
        # flexible algorithm's label route has its own backup, computed on
        # N's graph (docs/design/ti-lfa-flex-algo.md).
        def label_backups
          (@i.sr_labels&.entries || {}).each_value do |e|
            next unless e.kind == :prefix_sid && e.algorithm.zero? && (b = @routes[e.fec])

            @labels[e.label] = b
          end
          # A repaired route's label route, whether or not the label table
          # still has an entry for it: one whose only neighbor failed has
          # none (SrLabels#in_labels).
          ins = @i.sr_labels&.in_labels || {}
          routes = @i.route_table.routes.values.to_h { [_1.dest_s, _1] }
          @repairs.each do |dest, b|
            label = ins[dest] or next
            stack = label_stack(routes[dest], b) or next
            @labels[label] = b
            @label_repairs[label] = [b.interface, b.gateway, stack]
          end
          flex_label_backups
        end

        def flex_label_backups
          sids = @i.sr_labels&.flex_sids || {}
          @flex.each do |key, b|
            label = sids.dig(key, :in_label) and @labels[label] = b
          end
          @flex_repairs.each do |(n, dest), b|
            label = sids.dig([n, dest], :in_label) or next
            stack = label_stack(b.route, b.backup, n) or next
            @label_repairs[label] = [b.backup.interface, b.backup.gateway, stack]
          end
        end

        # RFC 5286 section 4 for N's label routes (rule 4): each whose next
        # hops all failed takes its Backup; one with some left keeps
        # those. One left with none and no Backup to take is withdrawn
        # until N's tree gives it next hops again (rule 5): its route
        # still goes out the failure.
        Taken = Struct.new(:route, :backup)

        def flex_repair
          sids = @i.sr_labels&.flex_sids || {}
          (@i.respond_to?(:flex_trees) && @i.flex_trees || {}).each do |(_, n), t|
            t.routes.each_value do |route|
              gone = route.next_hops.select { |h| @interfaces.key?(h.interface) && failed?(h.interface, h.gateway) }
              next if gone.empty?

              label = sids.dig([n, route.dest_s], :in_label)
              live = route.next_hops - gone
              b = @flex[[n, route.dest_s]]
              if !live.empty?
                @label_surviving[label] = live if label
              elsif b.is_a?(Backup) && !failed?(b.interface, b.gateway)
                @flex_repairs[[n, route.dest_s]] = Taken.new(route, b)
                gone.map { [_1.interface, _1.gateway, n] }.uniq.each { @repaired_through[_1] += 1 } if label
              elsif label && b.is_a?(Unprotected) && b.reason == :constraints_changed
                # Rule 5 dropped the repair this route was taking: withdrawn
                # until SPF (docs/design/ti-lfa-flex-algo.md). A route that
                # never had one keeps SPF's last route, as algorithm 0's.
                @withdrawn << label
              end
            end
          end
          @withdrawn.uniq!
        end

        # A repaired label route's out-labels, by RFC 9855 section 7.1: the
        # repair list, then the destination's SID in Q's SRGB (rule 2). It
        # is popped instead when the SID asks for PHP (NP clear, RFC 8665
        # section 5) and the list ends with an Adj-SID onto D's penultimate
        # node (rule 1), or ends at D itself, which then expects no label.
        # The IP backup's labels are the list plus that SID when Q is not
        # D. nil when a label is missing or the stack is too deep.
        def label_stack(route, b, n = 0)
          sid = route && sid_for(route.dest_s, n) or return nil
          rep = b.repair
          list = b.labels.first(rep.segments.size)
          d = [:router, route.advr]
          routers = rep.path.select { _1[0] == :router }
          php = !sid[:flags].anybits?(ExtendedPrefix::PrefixSid::NP)
          pop = php && (rep.q == d || (rep.segments.last&.key?(:adj) && rep.q == routers[-2]))
          stack = pop ? list : list + [SrLabels.label_at(srgb(route.area, rep.q), sid[:index])]
          return nil if stack.any?(&:nil?) || stack.size > @maximum_labels

          stack
        end

        def count(summary, backup)
          summary.fallback += 1 if backup.protected? && backup.fallback
          case backup
          when Backup then summary.protected += 1
          when Ecmp then summary.ecmp += 1
          else summary.unprotected[backup.reason] += 1
          end
        end
      end
    end
  end
end
