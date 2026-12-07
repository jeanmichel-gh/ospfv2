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
      # OSPF's own reasons (docs/design/ti-lfa.md): :inter_area and
      # :external, which the first version leaves to step 7 (RFC 5286
      # section 6.3); :virtual_link, a route whose next hop is in another
      # area than its own, so through a virtual link, which is not in the
      # transit area's graph (6.3 a). And :no_label, a label no SRGB gives,
      # and :too_deep at maximum_labels.
      class Backups
        # A route's backup: the interface and the next hop's address it
        # leaves by, the labels top first, and the repair. +fallback+ is
        # for node protection's link fallback, step 3. +held+: kept from
        # the last computation while the route still goes out an interface
        # that is gone (docs/design/ti-lfa-held-backups.md).
        Backup = Struct.new(:interface, :gateway, :labels, :repair, :fallback, :held) do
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
        Summary = Struct.new(:area, :interface, :neighbor, :network, :mode, :protected, :ecmp, :unprotected,
                             :fallback, :held, keyword_init: true)

        # Per area: how many trees, how long it took.
        Run = Struct.new(:trees, :seconds)

        attr_reader :routes, :labels, :summaries, :areas, :maximum_labels

        # +interfaces+: name => :link or :node, the interfaces with TI-LFA.
        # +maximum_labels+: the most labels a backup pushes. +previous+: the
        # last computation's Backups, whose backups a gone interface's
        # routes keep until SPF moves them.
        def initialize(instance, interfaces:, maximum_labels: MAX_DEPTH, previous: nil)
          @i = instance
          @previous = previous
          @summary_of = {} # route dest => the Summary it was counted in
          @me = [:router, instance.router_id]
          @interfaces = interfaces
          @maximum_labels = maximum_labels
          @routes = {}
          @labels = {}
          @summaries = []
          @areas = {}
        end

        def compute
          ifaces = @interfaces.filter_map do |name, mode|
            i = @i.interfaces[name]
            i && i.up? && !i.passive? ? [i, mode] : nil
          end
          ifaces.group_by { |i, _| i.area.id }.sort.each do |aid, list|
            started = @i.loop.clock.now
            graph = Graph.from_instance(@i, aid)
            ti = TiLfa.new(graph, root: @me, max_depth: @maximum_labels)
            list.sort_by { |i, _| i.name }.each { |i, mode| protect(graph, ti, aid, i, mode) }
            @areas[aid] = Run.new(graph.trees, @i.loop.clock.now - started)
          end
          hold
          label_backups
          self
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
              fallback: s.fallback, unprotected: s.unprotected.sort.to_h.transform_keys(&:to_s), held: s.held }.compact
          end
        end

        # The Summary a route's backup was counted in.
        def summary_of(dest) = @summary_of[dest]

        private

        # docs/design/ti-lfa-held-backups.md. An interface with TI-LFA that
        # is gone or down protects nothing now. But the route table is the
        # last SPF's, and until SPF runs again (RFC 8405's back-off, up to
        # its long delay) routes still go out of it. Each keeps the backup
        # the last computation gave it, the repair for this very failure,
        # so the kernel can still take it. A Backup whose own next hop's
        # interface is gone too is dropped. Once SPF moves the routes,
        # nothing goes out the interface and nothing is held.
        def hold
          return unless @previous

          held = {}.compare_by_identity # the last computation's Summary => its held one
          @interfaces.each_key.sort.each do |name|
            next if @i.interfaces[name]&.up?

            routes_through(name).each do |route, _|
              dest = route.dest_s
              b = @previous.routes[dest] or next
              was = @previous.summary_of(dest) or next
              next if b.is_a?(Backup) && !@i.interfaces[b.interface]&.up?

              b = b.dup.tap { _1.held = true } if b.is_a?(Backup)
              summary = held[was] ||= was.dup.tap do |s|
                s.protected = s.ecmp = s.fallback = 0
                s.unprotected = Hash.new(0)
                s.held = true
              end
              record(summary, route, b)
            end
          end
          held.each_value do |s|
            @summaries << s
            @areas[s.area] ||= @previous.areas[s.area]
          end
        end

        # The failure of +iface+: our link to the neighbor, or to the
        # network; with node protection, each neighbor. A point-to-point
        # interface with no full neighbor has nothing to protect.
        def protect(graph, ti, aid, iface, mode)
          if iface.p2p?
            nbr = iface.full_neighbors.first or return
            target = [:router, nbr.router_id]
          else
            return if iface.dr.zero? || iface.full_neighbors.empty?

            target = [:network, iface.dr]
          end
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

        # The routes whose next hops leave on interface +name+, with those
        # hops. Not a network of ours on it: nothing to repair there.
        def routes_through(name)
          @i.route_table.routes.values.sort_by { [_1.prefix, _1.prefix_len] }.filter_map do |route|
            on = route.next_hops.select { _1.interface == name }
            [route, on] unless on.empty? || on.any? { _1.gateway.nil? }
          end
        end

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
                      mode: mode, protected: 0, ecmp: 0, unprotected: Hash.new(0), fallback: 0)
        end

        # The router ID a next hop leads to, by its gateway's neighbor.
        def router_of(hop)
          @i.interfaces[hop.interface]&.neighbors&.each_value&.find { _1.address == hop.gateway }&.router_id
        end

        def record(summary, route, backup)
          @routes[route.dest_s] = backup
          @summary_of[route.dest_s] = summary
          count(summary, backup)
        end

        # +cut+: the route's next hops the failure takes.
        def backup_of(graph, aid, route, cut, found, failure)
          return Ecmp.new(failure) if cut.size < route.next_hops.size

          case route.path_type
          when :inter then return Unprotected.new(:inter_area, failure)
          when :ext1, :ext2 then return Unprotected.new(:external, failure)
          end
          return Unprotected.new(:virtual_link, failure) if route.area != aid

          case (r = found[[:router, route.advr]])
          when TiLfa::Repair then encode(graph, aid, route, r)
          when TiLfa::Unprotected then Unprotected.new(r.reason, failure)
          when TiLfa::Ecmp then Ecmp.new(failure)
          else Unprotected.new(:no_path, failure)
          end
        end

        # The repair as a next hop and labels, or Unprotected.
        def encode(graph, aid, route, rep)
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
          sid = @i.sr_labels&.sids&.[](route.dest_s)
          labels << SrLabels.label_at(srgb(aid, rep.q), sid[:index]) if sid && rep.q != [:router, route.advr]
          return Unprotected.new(:no_label, rep.failure) if labels.any?(&:nil?)
          return Unprotected.new(:too_deep, rep.failure) if labels.size > @maximum_labels

          Backup.new(out.name, nbr.address, labels, rep, false)
        end

        # A router's SRGB in +aid+, as the label table read it.
        def srgb(aid, node)
          @i.sr_labels&.nodes&.[]([aid, Addr.to_s(node[1])])&.srgb || []
        end

        # A Prefix-SID's label route backs up as its prefix does. Only
        # algorithm 0's: a flex-algo's backup must keep its constraints
        # (RFC 9350 section 14.1), which waits for TI-LFA per algorithm
        # (docs/design/flex-algo.md, step 10).
        def label_backups
          (@i.sr_labels&.entries || {}).each_value do |e|
            next unless e.kind == :prefix_sid && e.algorithm.zero? && (b = @routes[e.fec])

            @labels[e.label] = b
          end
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
