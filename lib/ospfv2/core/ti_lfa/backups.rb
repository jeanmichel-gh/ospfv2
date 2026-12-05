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
      # and changes nothing; nothing of it is installed yet (step 2b).
      # Ported from isisd's Spf::Backups.
      #
      # The failure, X, is our link: to the neighbor on a point-to-point
      # interface, or to the network on a broadcast one. Losing a broadcast
      # interface loses the whole segment, and RFC 5286 section 3.3 asks the
      # alternate to avoid the pseudonode.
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
        # for node protection's link fallback, step 3.
        Backup = Struct.new(:interface, :gateway, :labels, :repair, :fallback) do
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

        # What one protected interface gave. +neighbor+ is the router ID on
        # a point-to-point interface; +network+ the DR's address on a
        # broadcast one.
        Summary = Struct.new(:area, :interface, :neighbor, :network, :mode, :protected, :ecmp, :unprotected,
                             :fallback, keyword_init: true)

        # Per area: how many trees, how long it took.
        Run = Struct.new(:trees, :seconds)

        attr_reader :routes, :labels, :summaries, :areas, :maximum_labels

        # +interfaces+: name => :link, the interfaces with TI-LFA.
        # +maximum_labels+: the most labels a backup pushes.
        def initialize(instance, interfaces:, maximum_labels: MAX_DEPTH)
          @i = instance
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
              fallback: s.fallback, unprotected: s.unprotected.sort.to_h.transform_keys(&:to_s) }.compact
          end
        end

        private

        # The failure of +iface+: our link to the neighbor, or to the
        # network. A point-to-point interface with no full neighbor has
        # nothing to protect.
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
          failure = ti.link(target, key)
          found = ti.protect(failure)
          summary = Summary.new(area: aid, interface: iface.name, neighbor: iface.p2p? ? target[1] : nil,
                                network: iface.p2p? ? nil : target[1], mode: mode, protected: 0, ecmp: 0,
                                unprotected: Hash.new(0), fallback: 0)
          @i.route_table.routes.values.sort_by { [_1.prefix, _1.prefix_len] }.each do |route|
            on = route.next_hops.select { _1.interface == iface.name }
            # Not through X, or a network of ours on it: nothing to repair.
            next if on.empty? || on.any? { _1.gateway.nil? }

            backup = backup_of(graph, aid, route, on, found, failure)
            @routes[route.dest_s] = backup
            count(summary, backup)
          end
          @summaries << summary
        end

        def backup_of(graph, aid, route, on, found, failure)
          return Ecmp.new(failure) if on.size < route.next_hops.size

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

        # A Prefix-SID's label route backs up as its prefix does.
        def label_backups
          (@i.sr_labels&.entries || {}).each_value do |e|
            next unless e.kind == :prefix_sid && (b = @routes[e.fec])

            @labels[e.label] = b
          end
        end

        def count(summary, backup)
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
