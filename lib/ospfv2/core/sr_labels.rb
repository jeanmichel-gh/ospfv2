# frozen_string_literal: true

require_relative 'addr'
require_relative 'validation'
require_relative 'extended'

module OSPFv2
  module Core
    # The MPLS label table SR-MPLS in OSPF gives (RFC 8665 with RFC 8660's
    # MPLS data plane; docs/design/sr-ospf.md, step 4, "Calculation"),
    # built after each SPF run from the route table, the RI and extended
    # prefix LSAs, and our own blocks. It changes neither. isisd's
    # Spf::Labels is the model.
    #
    # For a route with Prefix-SID index I:
    # - the in-label is I in our SRGB (RFC 8660 section 2.4);
    # - toward each next hop N, when N advertised the SID too: NP clear,
    #   pop (implicit null); NP and E set, explicit null; whether or not N
    #   is on the best path (RFC 8665 section 5);
    # - otherwise I in N's SRGB; N without one, or I past its end, gives
    #   that next hop no label, and the IP route stays (RFC 8660 2.10.1).
    # A prefix of ours gets a label only with NP set. Each Adj-SID of ours
    # pops toward its neighbor (RFC 8660 section 2.11).
    #
    # Then each flexible algorithm ospfd takes part in, in order
    # (docs/design/flex-algo.md, "Labels and forwarding"; RFC 9350
    # section 14.1): the same, from the algorithm's tree in each area
    # (Instance#flex_trees) and the Prefix-SIDs for that algorithm. A
    # prefix with no path or no SID in it gets no label route, so its
    # label is dropped. No Adj-SID entries: they are algorithm 0's. An
    # index a table built before already uses is prefix_sid_duplicate,
    # and the first table keeps it.
    #
    # Only routers SPF reaches count (RFC 5250 section 3.1). A finding is
    # an OSPFv2::Validation finding, acted on under the receive policy;
    # what cannot be computed but breaks no clause is a problem.
    class SrLabels
      IMPLICIT_NULL = 3
      EXPLICIT_NULL = 0
      NP = ExtendedPrefix::PrefixSid::NP
      E = ExtendedPrefix::PrefixSid::E

      # One in-label: +op+ :swap, :php (every next hop pops) or :pop;
      # +kind+ :prefix_sid or :adj_sid; +fec+ the prefix, or the neighbor's
      # router ID; +next_hops+ [{ interface:, address:, out_label: }];
      # +algorithm+ 0, or the flexible algorithm the label is for.
      Entry = Struct.new(:label, :op, :kind, :fec, :next_hops, :algorithm, keyword_init: true) do
        def initialize(algorithm: 0, **rest) = super
      end

      # A router's SR state in an area: +srgb+ and +srlb+ [[first, size]],
      # +algorithms+, its Node-SID +index+ on +prefix+, or nil.
      Node = Struct.new(:area, :router_id, :srgb, :srlb, :algorithms, :index, :prefix, :self, keyword_init: true)

      attr_reader :entries, :out_labels, :sids, :nodes, :findings, :problems, :in_labels

      # Each flexible algorithm's Prefix-SIDs: { [N, "p/len"] => { index:,
      # label:, in_label:, flags:, advr: } }. +label+ is nil when no label
      # route was made; +in_label+ is ours all the same, as #in_labels is
      # for algorithm 0: TI-LFA's repair gives it a route.
      attr_reader :flex_sids

      # A router's Node-SID index for +algorithm+ in area +aid+ (an id):
      # its Prefix-SID for that algorithm on a prefix with the N flag
      # (RFC 9350 section 14.1). Algorithm 0's is Node#index. nil when it
      # sends none, or SPF does not reach it.
      def node_index(router, aid, algorithm = 0)
        rid = router.is_a?(Integer) ? Addr.to_s(router) : router
        return @nodes[[aid, rid]]&.index if algorithm.zero?

        @flex_node_sids[[aid, rid, algorithm]]
      end

      # RFC 8660 section 2.4: index I across the ranges [[first, size]],
      # "label = I - temp + Ll(j)"; nil past the end.
      def self.label_at(ranges, index)
        return nil if index.nil? || index.negative?
        temp = 0
        ranges.each do |first, size|
          return index - temp + first if index - temp < size
          temp += size
        end
        nil
      end

      # +instance+ gives the routes, the LSAs' readings and our blocks.
      def initialize(instance)
        @i = instance
        @me = instance.router_id
        @policy = instance.receive_policy
        @entries = {}
        @out_labels = {} # "p/len" => { [interface, gateway] => label }
        @sids = {}       # "p/len" => { index:, flags:, advr: }
        # "p/len" => our in-label for its algorithm 0 Prefix-SID, with or
        # without an entry: a route whose only neighbor just failed has
        # none, and TI-LFA's repair gives it one (TiLfa::Backups).
        @in_labels = {}
        @nodes = {}      # [area id, router id string] => Node
        @findings = []
        @problems = []
        @xp = {}
        @ri = {}
        @flex_sids = {}
        @flex_node_sids = {} # [area id, router id string, N] => index
      end

      def build
        sr = @i.segment_routing or return self
        @i.areas.each_value { |a| read_area(a) }
        own = [sr[:srgb]]
        by_index = Hash.new { |h, k| h[k] = [] }
        @i.route_table.routes.each_value do |r|
          s = route_sid(r) or next
          @sids[r.dest_s] = s
          by_index[s[:index]] << r
        end
        by_index.each do |index, routes|
          if routes.size > 1
            names = routes.map(&:dest_s).sort
            found(Validation.finding(:prefix_sid_duplicate, "index #{index}", "the Prefix-SID of #{names.join(' and ')}; both left out"))
            next
          end
          r = routes.first
          label = SrLabels.label_at(own, index)
          next problem("#{r.dest_s}: index #{index} is past our SRGB") unless label
          @in_labels[r.dest_s] = label unless Addr.to_i(@sids[r.dest_s][:advr]) == @me
          prefix_entry(r, @sids[r.dest_s], label)
        end
        taken = by_index.keys.to_h { [_1, 0] }
        flex_tables(own, taken)
        adj_entries
        self
      end

      # Each algorithm's table, in algorithm order. +taken+: index =>
      # the algorithm whose table has it.
      def flex_tables(own, taken)
        trees = @i.respond_to?(:flex_trees) ? @i.flex_trees : {}
        trees.keys.map(&:last).uniq.sort.each do |n|
          # A prefix in several areas' trees: the lowest area's (RFC 2328 11).
          routes = {}
          trees.select { |(_, k), _| k == n }.sort_by { |(aid, _), _| aid }.each do |(aid, _), t|
            t.routes.each_value { |r| routes[r.dest_s] ||= [aid, r] }
          end
          by_index = Hash.new { |h, k| h[k] = [] }
          routes.each do |dest, (aid, r)|
            s = sid_of(aid, Addr.to_s(r.advr), dest, n) or next
            by_index[s[:sid]] << [r, { index: s[:sid], flags: s[:flags], advr: Addr.to_s(r.advr) }]
          end
          by_index.each do |index, list|
            names = list.map { _1.first.dest_s }.sort
            if list.size > 1
              found(Validation.finding(:prefix_sid_duplicate, "index #{index}",
                                       "algorithm #{n}: the Prefix-SID of #{names.join(' and ')}; both left out"))
              next
            end
            r, sid = list.first
            if taken.key?(index)
              found(Validation.finding(:prefix_sid_duplicate, "index #{index}",
                                       "algorithm #{n}: the Prefix-SID of #{r.dest_s}, already algorithm #{taken[index]}'s; left out"))
              next
            end
            taken[index] = n
            label = SrLabels.label_at(own, index)
            @flex_sids[[n, r.dest_s]] = { index: index, label: nil, in_label: label, flags: sid[:flags], advr: sid[:advr] }
            next problem("algorithm #{n}: #{r.dest_s}: index #{index} is past our SRGB") unless label
            e = prefix_entry(r, sid, label, algorithm: n)
            @flex_sids[[n, r.dest_s]][:label] = label if e
          end
        end
      end

      # The out-label for +route+'s next hop +hop+ (Spf::NextHop), or nil.
      def out_label(dest, hop) = @out_labels.dig(dest, [hop.interface, hop.gateway])

      private

      def read_area(area)
        aid = area.id
        @ri[aid] = @i.router_information(area)
        @xp[aid] = @i.extended_prefixes(area)
        (@ri[aid].values.flat_map { _1[:findings] } + @xp[aid].values.flat_map { _1[:findings] }).each do |f|
          found_hash(f.merge(area: Addr.to_s(aid)))
        end
        @ri[aid].each do |rid, r|
          next unless r[:algorithms]
          me = Addr.to_i(rid) == @me
          next unless me || @i.route_table.reached?(aid, Addr.to_i(rid))
          index, prefix = node_sid(aid, rid)
          @nodes[[aid, rid]] = Node.new(area: Addr.to_s(aid), router_id: rid, srgb: r[:srgb], srlb: r[:srlb],
                                        algorithms: r[:algorithms], index: index, prefix: prefix, self: me)
          r[:algorithms].each do |n|
            next if n.zero?

            i, = node_sid(aid, rid, n)
            @flex_node_sids[[aid, rid, n]] = i if i
          end
        end
      end

      # A router's Node-SID: an index for +algorithm+ on a prefix with N set.
      def node_sid(aid, rid, algorithm = 0)
        (@xp.dig(aid, rid, :prefixes) || {}).each do |prefix, p|
          next unless p[:flags].anybits?(ExtendedPrefix::N_FLAG)
          s = p[:sids].find { _1[:algorithm] == algorithm && !_1[:flags].anybits?(ExtendedPrefix::PrefixSid::V) }
          return [s[:sid], prefix] if s
        end
        nil
      end

      # The Prefix-SID +r+'s advertiser gave it: { index:, flags:, advr: },
      # or nil. An external route's is in the AS's type 11s, read in each
      # area; the first area's is taken.
      def route_sid(r)
        aid = r.area || @i.areas.keys.first
        return nil if aid.nil? || r.advr.nil?
        advr = Addr.to_s(r.advr)
        s = sid_of(aid, advr, r.dest_s) or return nil
        node = @nodes[[aid, advr]]
        unless node&.algorithms&.include?(s[:algorithm])
          found(Validation.finding(:prefix_sid_algorithm, advr, "#{r.dest_s}: algorithm #{s[:algorithm]}, not in its SR-Algorithm TLV"),
                area: aid)
          return nil
        end
        { index: s[:sid], flags: s[:flags], advr: advr }
      end

      # An index +advr+ gives +dest+ for +algorithm+ in area +aid+, or nil.
      def sid_of(aid, advr, dest, algorithm = 0)
        p = @xp.dig(aid, advr, :prefixes, dest) or return nil
        p[:sids].find { _1[:algorithm] == algorithm && !_1[:flags].anybits?(ExtendedPrefix::PrefixSid::V) }
      end

      # The label route for +r+'s SID, or nil. Algorithm 0's out-labels
      # also go on the IP route; an algorithm's, only on its label route.
      def prefix_entry(r, sid, label, algorithm: 0)
        if Addr.to_i(sid[:advr]) == @me
          return nil unless sid[:flags].anybits?(NP)
          return @entries[label] = Entry.new(label: label, op: :pop, kind: :prefix_sid, fec: r.dest_s, next_hops: [],
                                             algorithm: algorithm)
        end
        hops = r.next_hops.filter_map do |h|
          out = out_for(r, h, sid, algorithm)
          next unless out
          (@out_labels[r.dest_s] ||= {})[[h.interface, h.gateway]] = out if algorithm.zero?
          { interface: h.interface, address: h.gateway && Addr.to_s(h.gateway), out_label: out }
        end
        return nil if hops.empty?
        op = hops.all? { _1[:out_label] == IMPLICIT_NULL } ? :php : :swap
        @entries[label] = Entry.new(label: label, op: op, kind: :prefix_sid, fec: r.dest_s, next_hops: hops,
                                    algorithm: algorithm)
      end

      def out_for(r, hop, sid, algorithm = 0)
        return nil unless hop.gateway
        iface = @i.interfaces[hop.interface] or return nil
        nbr = iface.neighbors.each_value.find { _1.address == hop.gateway }
        return problem("#{r.dest_s}: no neighbor at #{Addr.to_s(hop.gateway)}; that next hop gets no label") unless nbr
        rid = Addr.to_s(nbr.router_id)
        aid = iface.area.id
        if (theirs = sid_of(aid, rid, r.dest_s, algorithm))
          return IMPLICIT_NULL unless theirs[:flags].anybits?(NP)
          return EXPLICIT_NULL if theirs[:flags].anybits?(E)
        end
        node = @nodes[[aid, rid]]
        label = node && !node.srgb.empty? && SrLabels.label_at(node.srgb, sid[:index])
        return label if label
        problem("#{r.dest_s}: neighbor #{rid} #{node && !node.srgb.empty? ? "has no label for index #{sid[:index]}" : 'has no SRGB'}; " \
                'that next hop gets none')
      end

      def adj_entries
        @i.adj_labels.each do |(ifname, rid), label|
          iface = @i.interfaces[ifname] or next
          nbr = iface.neighbors.each_value.find { _1.router_id == rid } or next
          @entries[label] = Entry.new(label: label, op: :pop, kind: :adj_sid, fec: Addr.to_s(rid),
                                      next_hops: [{ interface: ifname, address: Addr.to_s(nbr.address), out_label: IMPLICIT_NULL }])
        end
      end

      def problem(text)
        @problems << text unless @problems.include?(text)
        nil
      end

      # A finding from the calculation, with its area.
      def found(f, area: nil)
        found_hash(f.to_hash.merge(area: area && Addr.to_s(area)).compact)
      end

      def found_hash(h)
        @findings << h unless @findings.include?(h)
      end
    end
  end
end
