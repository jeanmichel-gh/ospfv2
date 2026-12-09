# frozen_string_literal: true

require 'time'

module OSPFv2
  class Daemon
    # Operational state as plain data (Hashes, Arrays, Strings, Integers),
    # ready for JSON. ospf-cli formats it Junos or IOS style.
    #
    # Every method reads the router on the loop thread.
    class Views
      def initialize(daemon)
        @daemon = daemon
      end

      def overview
        on_loop do |r|
          base = { router_id: r&.router_id_s, started_at: @daemon.started_at&.utc&.iso8601,
                   uptime: uptime, pending: @daemon.pending.dup, configured: !r.nil? }
          next base unless r
          states = r.neighbors.map(&:state).tally
          base.merge(
            areas: r.areas.values.map do |a|
              { area: a.id_s, interfaces: a.interfaces.size,
                full_neighbors: a.interfaces.sum { |i| i.full_neighbors.size },
                lsas: a.lsdb.size, checksum_sum: format('0x%x', a.lsdb.sum(&:checksum)) }
            end,
            neighbors: { total: r.neighbors.size, full: states.fetch(:full, 0) },
            external_lsas: r.as_lsdb.count { _1.type == 5 }, abr: r.abr?, asbr: r.asbr?, exported: r.externals.size,
            spf: { runs: r.spf.runs, last_ago: r.spf_log.last && ago(r.spf_log.last.time), routes: r.routes.size },
            fib: fib_summary,
            lsa_originated: r.stats[:lsa_originated], lsa_installed: r.stats[:lsa_installed]
          )
        end
      end

      def neighbors
        on_loop do |r|
          next [] unless r
          r.neighbors.map do |n|
            i = n.iface
            n.summary.merge(area: i.area.id_s, role: role(i, n.address), dead_in: n.dead_in&.ceil)
          end
        end
      end

      def interfaces
        on_loop do |r|
          rows = r ? r.interfaces.values.map { |i| interface(r, i) } : []
          rows + @daemon.pending.map { |name, why| { name: name, state: :pending, reason: why } }
        end
      end

      # One row per LSA. +detail+ adds the decoded body of router and
      # network LSAs.
      def database(detail: false)
        on_loop do |r|
          next [] unless r
          rows = r.database.map { |area, l| [area, l, nil] } + r.link_database.map { |i, l| [i.area, l, i] }
          rows.map do |area, l, iface|
            scope = iface ? :link : (area ? :area : :as)
            row = { area: area&.id_s, scope: scope, type: l.type, type_name: l.type_name,
                    ls_id: Core::Addr.to_s(l.ls_id), advr: Core::Addr.to_s(l.advr),
                    seq: format('0x%08x', l.seq & 0xffff_ffff), age: l.age, options: format('0x%02x', l.options),
                    checksum: format('0x%04x', l.checksum), length: l.length, self: l.advr == r.router_id,
                    spf_run: r.spf_run_of_lsa(l.key, format('0x%08x', l.seq & 0xffff_ffff)) }
            row[:interface] = iface.name if iface
            # RFC 5250 section 3: the link state ID is an opaque type and an ID.
            row.merge!(opaque_type: l.ls_id >> 24, opaque_id: l.ls_id & 0xff_ffff) if l.type >= 9
            row[:detail] = l.detail if detail
            row
          end
        end
      end

      # The routing table: network routes and the ABRs and ASBRs used to
      # reach the rest.
      def routes
        on_loop do |r|
          next { routes: [], routers: [] } unless r
          t = r.route_table
          backups = r.ti_lfa_backups&.routes || {}
          { routes: t.routes.values.sort_by { |x| [x.prefix, x.prefix_len] }.map do |x|
            row = route(x, r.sr_labels).merge(spf_run: r.spf_run_of_route(x.dest_s))
            (b = backups[x.dest_s]) ? row.merge(backup_fields(r, b)) : row
          end,
            routers: t.routers.values.sort_by { |x| [x.prefix, x.area || 0] }.map do |x|
              route(x).merge(router_id: Core::Addr.to_s(x.prefix), abr: x.tag[:abr], asbr: x.tag[:asbr])
            end }
        end
      end

      # Our routes in the kernel against what OSPF wants there. The kernel
      # is read now, so drift shows.
      def fib
        on_loop do |r|
          k = @daemon.kernel_settings
          f = @daemon.fib
          base = { configured: !r.nil?, install: k ? k[:install] : true, error: @daemon.fib_error,
                   protocol: k&.dig(:protocol), table: k&.dig(:table), metric: k&.dig(:metric) }
          next base.merge(routes: []) unless f && r
          rib = r.routes
          rows = f.status(fresh: true).map do |e|
            x = rib[e.key[0, 2]]
            row = { prefix: (e.want || e.have).dest_s, state: e.state, error: e.error, metric: e.key[2],
                    want: e.want && fib_hops(e.want, backup: e.backup), have: e.have && fib_hops(e.have, backup: e.backup),
                    path_type: x&.path_type, cost: x&.cost, type2_cost: x&.type2_cost }
            row = row.merge(repair: true) if !e.backup && r.ti_lfa_backups&.repairs&.key?(row[:prefix])
            e.backup ? row.merge(backup: true) : row
          end
          out = base.merge(holding: f.holding?, repairs: f.repairs, last_reconcile: f.last_reconcile&.utc&.iso8601,
                           routes: rows)
          next out unless r.segment_routing
          # SR: label routes against the kernel, as routes are; labels_on
          # false when the host takes none (System#mpls).
          labels = f.label_status.map do |e|
            { label: e.key, state: e.state, error: e.error, want: e.want && label_hops(e.want), have: e.have && label_hops(e.have) }
          end
          out.merge(labels_on: f.labels_on, labels: labels)
        end
      end

      # SPF state and the last runs, newest last. Each run: its number,
      # what triggered it (the LSA instance, where it came from, when), how
      # long it waited, computed and took to reach the kernel, and the
      # routes it changed (50 listed, +more+ counts the rest). +run+ keeps
      # only that run.
      def spf(count = 100, run: nil)
        on_loop do |r|
          next { configured: false } unless r
          s = r.spf
          runs = run ? r.spf_log.select { |x| x.n == run } : r.spf_log.last(count)
          { configured: true, state: s.state, runs: s.runs, routes: r.routes.size,
            next_run_in: s.next_run_in&.round(3), pending_delay: s.delay&.to_s,
            settings: s.settings.transform_values { |v| (v * 1000).round },
            log: runs.map { |x| { time: x.time.utc.iso8601(3), ago: ago(x.time) }.merge(r.spf_run_fields(x)) } }
        end
      end

      # One area's LSDB as nodes, links and prefixes, with whether the
      # last SPF reached each node; or, with scope "as", the AS external
      # LSAs by ASBR. For a BGP-LS Producer (docs/design/ospf-topology.md).
      def topology(area: nil, scope: nil)
        raise ArgumentError, 'give area or scope "as", not both' if area && scope
        raise ArgumentError, 'missing area (or scope "as")' unless area || scope
        raise ArgumentError, "unknown scope #{scope.inspect}; the one scope is \"as\"" if scope && scope != 'as'
        id = area && area_id(area)
        on_loop do |r|
          raise ArgumentError, 'not configured' unless r
          t = r.route_table
          base = { router_id: r.router_id_s, run: r.spf_log.last&.n }
          if scope
            next { scope: 'as' }.merge(base, nodes: Core::LsdbTopology.as(
              r.as_lsdb.live, reachable: ->(asbr) { asbr == r.router_id || t.routers.keys.any? { |rid, _| rid == asbr } }
            ))
          end
          a = r.areas[id]
          # Configured, but no interface of it is up: the instance has
          # dropped the area, so it holds nothing of it.
          next { area: Core::Addr.to_s(id) }.merge(base, nodes: []) if a.nil? && @daemon.configured_area?(id)
          raise ArgumentError, "not in area #{Core::Addr.to_s(id)}; areas: #{r.areas.values.map(&:id_s).join(', ')}" unless a

          attributes = r.opaque? ? r.link_attributes(a) : {}
          { area: a.id_s }.merge(base, nodes: Core::LsdbTopology.area(a.lsdb.live, reached: t.reached[id],
                                                                      attributes: attributes))
        end
      end

      NEAR_MAXAGE = 300 # seconds: LSAs this close to MaxAge are listed
      NEAR_MAXAGE_MAX = 50

      # Every timer of the router and the daemon: what it belongs to, when
      # it fires next, its period, how often it fired. Timers nobody claims
      # come last, kind 'other'. With them, what checking them needs: each
      # interface's intervals, each neighbor's lists, the LSAs nearest
      # MaxAge, the protocol constants and SPF's state.
      def timers
        on_loop do |r|
          wall = @daemon.loop.clock.wall
          rows = []
          seen = {}.compare_by_identity
          add = lambda do |owner, name, t|
            next if t.nil? || seen[t]
            seen[t] = true
            rows << timer_row(owner, name, t, wall)
          end
          r&.timers&.each { |o, n, t| add.(o, n, t) }
          @daemon.timers.each { |n, t| add.({ kind: 'daemon' }, n, t) }
          @daemon.fib&.timers&.each { |n, t| add.({ kind: 'fib' }, n, t) }
          @daemon.loop.scheduler.armed.each { |t| add.({ kind: 'other' }, t.name, t) }
          { time: wall.utc.iso8601(3), timers: rows, interfaces: r ? timer_interfaces(r) : [],
            neighbors: r ? timer_neighbors(r) : [], near_maxage: r ? near_maxage(r) : [],
            constants: { min_ls_interval: OSPFv2::MinLSInterval, min_ls_arrival: OSPFv2::MinLSArrival,
                         ls_refresh_time: OSPFv2::LSRefreshTime, max_age: OSPFv2::MaxAge },
            spf: r ? { state: r.spf.state, settings: r.spf.settings.transform_values { |v| (v * 1000).round } } : nil }
        end
      end

      # Recent events, debug ones left out.
      def log(count = 100)
        on_loop do |r|
          next [] unless r
          r.events.reject { |e| e.level == :debug }.last(count).map { |e| { time: e.time.utc.iso8601, level: e.level, interface: e.interface, message: e.message } }
        end
      end

      def statistics
        on_loop do |r|
          next {} unless r
          r.interfaces.values.to_h { |i| [i.name, i.stats.sort.to_h] }
        end
      end

      # The label table, as the kernel should have it, one row per in-label,
      # as isisd's show.labels without its level.
      def labels
        on_loop do |r|
          t = r&.sr_labels or next []
          backups = r.ti_lfa_backups&.labels || {}
          repairs = r.ti_lfa_backups&.label_repairs || {}
          rows = t.entries.values.map do |e|
            { label: e.label, kind: e.kind.to_s, fec: e.fec, op: e.op.to_s, algorithm: e.algorithm,
              next_hops: e.next_hops.map { |h| { address: h[:address], interface: h[:interface], label: h[:out_label] } } }
          end
          # A repaired label route has the repair's next hop, marked
          # backup; one whose only neighbor failed has no entry, and gets
          # its row from the repair.
          fecs = t.in_labels.invert.transform_values { [_1, 0] }
          (t.flex_sids || {}).each { |(n, dest), s| fecs[s[:in_label]] = [dest, n] if s[:in_label] }
          (repairs.keys - t.entries.keys).each do |label|
            fec, n = fecs[label]
            rows << { label: label, kind: 'prefix_sid', fec: fec, op: 'swap', algorithm: n || 0 }
          end
          # A flexible algorithm's label route withdrawn until SPF moves it
          # (docs/design/ti-lfa-flex-algo.md, rule 5): not in the kernel.
          withdrawn = r.ti_lfa_backups&.withdrawn || []
          rows.sort_by { _1[:label] }.map do |row|
            row = row.merge(next_hops: [], withdrawn: true) if withdrawn.include?(row[:label])
            if (i, g, stack = repairs[row[:label]])
              row = row.merge(op: stack.empty? ? 'php' : 'swap',
                              next_hops: [{ address: Core::Addr.to_s(g), interface: i,
                                            label: stack.empty? ? Fib::IMPLICIT_NULL : Fib::Route.label(stack), backup: true }])
            end
            (b = backups[row[:label]]) ? row.merge(backup_fields(r, b)) : row
          end
        end
      end

      # SR's state (docs/design/sr-ospf.md, "Answers for routescope",
      # answer 1): our blocks and Adj-SIDs, each SR router SPF reaches per
      # area, ours with self, and the findings.
      def segment_routing
        on_loop do |r|
          sr = r&.segment_routing
          next { enabled: false, srgb: [], adj_sids: [], nodes: [], findings: [] } unless sr && r.opaque?
          block = ->((first, size)) { { start: first, size: size } }
          t = r.sr_labels
          own = [sr[:srgb]]
          adj = r.adj_labels.filter_map do |(ifname, rid), label|
            i = r.interfaces[ifname] or next
            n = i.neighbors.each_value.find { _1.router_id == rid } or next
            { interface: ifname, neighbor: Core::Addr.to_s(rid), address: Core::Addr.to_s(n.address), label: label,
              flags: %w[V L], weight: 0, lan: !i.p2p? && n.address != i.dr }
          end
          nodes = (t&.nodes || {}).values.sort_by { [Core::Addr.to_i(_1.area), Core::Addr.to_i(_1.router_id)] }.map do |n|
            row = { area: n.area, router_id: n.router_id, self: n.self, srgb: n.srgb.map(&block) }
            row[:srlb] = block.(n.srlb.first) if n.srlb.any?
            row[:algorithms] = n.algorithms
            if n.index
              row[:node_sid] = { prefix: n.prefix, index: n.index, label: Core::SrLabels.label_at(own, n.index) }.compact
            end
            row
          end
          { enabled: true, srgb: [block.(sr[:srgb])], srlb: block.(sr[:srlb]), adj_sids: adj, nodes: nodes,
            findings: t&.findings || [] }
        end
      end

      # Flex-algo (docs/design/flex-algo.md, "API and CLI"): one row per
      # area and configured algorithm, the last selection (Core::FlexAlgo).
      # Without routes and pruned links until the calculation (step 5).
      def flex_algo
        on_loop do |r|
          rows = r ? r.areas.keys.sort.flat_map { |id| r.flex_algo(id).values } : []
          { algorithms: rows }
        end
      end

      # TI-LFA (docs/design/ti-lfa.md, "The API"), isisd's shape with
      # areas for its levels: per area, the trees and the time the last
      # computation took, and each protected interface with its neighbor,
      # or the network by its show.topology id on a broadcast interface.
      # +kernel+: whether the backups go into the kernel, which needs the
      # routes going in and the host's sysctls set (Daemon#apply_ti_lfa).
      def ti_lfa
        on_loop do |r|
          cfg = r&.ti_lfa
          next { enabled: false } unless cfg && !cfg[:interfaces].empty?
          b = r.ti_lfa_backups
          areas = (b&.areas || {}).to_h do |aid, run|
            rows = b.summaries.select { _1.area == aid }.map do |s|
              { interface: s.interface, neighbor: s.neighbor ? Core::Addr.to_s(s.neighbor) : node_name(r, [:network, s.network]),
                mode: s.mode.to_s, protected: s.protected, ecmp: s.ecmp, fallback: s.fallback,
                unprotected: s.unprotected.sort.to_h.transform_keys(&:to_s), algorithm: s.algorithm || 0, held: s.held }.compact
            end
            [Core::Addr.to_s(aid), { trees: run.trees, milliseconds: (run.seconds * 1000).round(1), protecting: rows }]
          end
          { enabled: true, kernel: @daemon.fib&.backups_on == true, maximum_labels: cfg[:maximum_labels], interfaces: cfg[:interfaces].keys,
            areas: areas, hold_delay_ms: cfg[:hold] && (cfg[:hold] * 1000).round, hold: hold_view(r) }
        end
      end

      # The hold (docs/design/ti-lfa-hold.md, "What it shows"): until when,
      # the held routes per algorithm, the failure; +state+ holding, or
      # ended and waiting for SPF, with why. nil when none.
      def hold_view(r)
        h = r.respond_to?(:ti_lfa_hold) && r.ti_lfa_hold or return nil
        a = h.failure.adjacencies.first
        left = h.holding? ? [((h.until - @daemon.loop.clock.now) * 1000).round, 0].max : nil
        { until: h.until_wall.utc.iso8601(3), remaining_ms: left, routes: h.counts,
          failure: { interface: a[:interface], neighbor: Core::Addr.to_s(a[:neighbor]), mode: h.failure.mode.to_s },
          state: h.state.to_s, reason: h.reason&.to_s }.compact
      end

      private

      # A route's or a label's backup (TiLfa::Backups) as fields: +backup+,
      # its next hop, labels top first, the repair's case, path, P and Q;
      # or { ecmp: true }; or +unprotected+ and why. As isisd's.
      def backup_fields(r, b)
        case b
        when Core::TiLfa::Backups::Backup
          rep = b.repair
          name = ->(node) { node_name(r, node) }
          out = { address: Core::Addr.to_s(b.gateway), interface: b.interface, labels: b.labels, case: rep.case.to_s,
                  protects: b.protects.to_s, path: rep.path.map(&name), p: name.(rep.p), q: name.(rep.q) }
          out[:exit] = name.(b.exit) if b.exit
          out[:fallback] = true if b.fallback
          out[:held] = true if b.held
          # Taken now: its route's next hops failed, and SPF has not moved
          # it yet (docs/design/ti-lfa-repair-on-detection.md).
          out[:active] = true if r.ti_lfa_backups&.repairs&.value?(b) || r.ti_lfa_backups&.flex_repairs&.value?(b)
          out[:algorithm] = b.algorithm if b.algorithm
          { backup: out }
        when Core::TiLfa::Backups::Ecmp then { backup: { ecmp: true } }
        else { unprotected: b.reason.to_s }
        end
      end

      # A graph node as the API names it: a router by its ID, a network as
      # show.topology does, "DR-router-ID:DR-address".
      def node_name(r, node)
        return Core::Addr.to_s(node[1]) if node[0] == :router
        dr = r.areas.each_value.lazy.map { |a| a.lsdb.live.find { _1.type == 2 && _1.ls_id == node[1] } }.find(&:itself)
        dr ? "#{Core::Addr.to_s(dr.advr)}:#{Core::Addr.to_s(node[1])}" : Core::Addr.to_s(node[1])
      end

      def on_loop(&block)
        @daemon.loop.call { block.call(@daemon.instance) }
      end

      def timer_row(owner, name, t, wall)
        rem = t.remaining
        { name: name.to_s, owner: owner, armed: t.active?, due_in: rem&.round(3),
          due_at: rem && (wall + rem).utc.iso8601(3), interval: t.interval, periodic: t.periodic?, fired: t.fired }
      end

      def timer_interfaces(r)
        r.interfaces.values.map do |i|
          { name: i.name, state: i.state, hello_interval: i.hello_interval, dead_interval: i.dead_interval,
            rxmt_interval: i.rxmt_interval, transmit_delay: i.transmit_delay }
        end
      end

      def timer_neighbors(r)
        r.interfaces.values.flat_map do |i|
          i.neighbors.values.map do |n|
            { interface: i.name, router_id: Core::Addr.to_s(n.router_id), address: Core::Addr.to_s(n.address),
              state: n.state, retransmit: n.retransmit.size, requests: n.ls_request.size }
          end
        end
      end

      def near_maxage(r)
        r.database.select { |_, l| l.age >= OSPFv2::MaxAge - NEAR_MAXAGE }.sort_by { |_, l| -l.age }.first(NEAR_MAXAGE_MAX).map do |area, l|
          { area: area&.id_s, type: l.type, ls_id: Core::Addr.to_s(l.ls_id), advr: Core::Addr.to_s(l.advr), age: l.age,
            max_age_in: [OSPFv2::MaxAge - l.age, 0].max }
        end
      end

      # An area id given as a dotted quad or a number.
      def area_id(value)
        value = value.to_i if value.is_a?(String) && value.match?(/\A\d+\z/)
        Core::Addr.to_i(value)
      end

            def ago(time) = (@daemon.loop.clock.wall - time).floor

      # A pushed label shows as +label+, only where there is one; a TI-LFA
      # backup's as +labels+, top first, always a list.
      def fib_hops(route, backup: false)
        route.next_hops.map do |i, g, l|
          hop = { interface: i, gateway: g && Core::Addr.to_s(g) }
          next hop.merge(labels: Array(l)) if backup
          l ? hop.merge(label: l) : hop
        end
      end

      # A label route's next hops: +out_label+ nil pops.
      def label_hops(l) = l.next_hops.map { |i, g, out| { interface: i, gateway: g && Core::Addr.to_s(g), out_label: out } }

      # With SR, a route with a Prefix-SID gains +sid+, its index, and each
      # next hop with a label +label+ (docs/design/sr-ospf.md, step 4).
      def route(x, labels = nil)
        hops = x.next_hops.map do |h|
          hop = { interface: h.interface, gateway: h.gateway && Core::Addr.to_s(h.gateway) }
          out = labels&.out_label(x.dest_s, h)
          out ? hop.merge(label: out) : hop
        end
        row = { prefix: x.dest_s, path_type: x.path_type, cost: x.cost, type2_cost: x.type2_cost, area: x.area_s,
                next_hops: hops, advr: x.advr && Core::Addr.to_s(x.advr), tag: x.tag.is_a?(Integer) ? x.tag : nil,
                forwarding: x.forwarding && Core::Addr.to_s(x.forwarding) }
        sid = labels&.sids&.[](x.dest_s)
        sid ? row.merge(sid: sid[:index]) : row
      end

      def fib_summary
        k = @daemon.kernel_settings
        return { install: false } if k && !k[:install]
        return { install: true, error: @daemon.fib_error } unless @daemon.fib
        states = @daemon.fib.status.map(&:state).tally
        { install: true, installed: states.fetch(:installed, 0), failed: states.fetch(:failed, 0),
          held: states.fetch(:held, 0), protocol: k[:protocol], table: k[:table] }
      end

      def uptime
        s = @daemon.started_at
        s ? (@daemon.loop.clock.wall - s).floor : 0
      end

      # A neighbor's role on a segment, as IOS prints it after FULL/.
      def role(iface, address)
        return '-' if iface.p2p?
        return 'DR' if address == iface.dr
        return 'BDR' if address == iface.bdr
        'DROTHER'
      end

      def interface(r, i)
        s = i.summary
        s.merge(dr_id: router_id_at(r, i, i.dr), bdr_id: router_id_at(r, i, i.bdr),
                state_name: state_name(i), role: role(i, i.address))
      end

      # Router id behind a DR/BDR address on +iface+.
      def router_id_at(r, iface, address)
        return '0.0.0.0' if address.zero?
        return r.router_id_s if address == iface.address
        n = iface.neighbors.values.find { |x| x.address == address }
        n ? Core::Addr.to_s(n.router_id) : Core::Addr.to_s(address)
      end

      def state_name(i)
        { down: 'Down', loopback: 'Loopback', waiting: 'Waiting', point_to_point: 'PtToPt',
          dr_other: 'DROther', backup: 'BDR', dr: 'DR' }.fetch(i.state, i.state.to_s)
      end
    end
  end
end
