# frozen_string_literal: true

require_relative '../core/addr'
require_relative '../core/lsa'
require_relative '../core/extended'
require_relative '../core/router_information'
require_relative '../core/flex_algo'
require_relative '../core/area'

module OSPFv2
  module Fault
    # Flex-algo's topologies (docs/design/flex-algo.md, "3. The fault
    # catalog"; step 5): isis's (ISIS::Fault::FLEX_ALGO_TOPOLOGIES) but
    # its TI-LFA one, as OSPF has them, and one OSPF adds,
    # fa_transit_network. Each a small area with the path RFC 9350
    # expects from S to D for algorithm FLEX_ALGO. Written by hand from
    # the RFC, never computed.
    #
    # Each entry: [name, description, rfc, topology, FADs, expect].
    #
    # A topology:
    # * links: [a, b, metric, attributes, attributes back], a
    #   point-to-point link both ends report at that metric. The
    #   attributes are a's link to b; b's back are the same unless given.
    #   affinity (groups: red 1, green 2, blue 3, yellow 4), delay (µs,
    #   sent as min, max and average), te_metric, srlg.
    # * lans: { name => { dr:, members: [[router, metric, attributes]] } },
    #   a transit network, its DR, each member's metric and attributes on
    #   its link to it.
    # * not_taking_part: routers whose SR-Algorithm lacks FLEX_ALGO.
    # * no_flex_sid: routers that take part and send no Prefix-SID for
    #   FLEX_ALGO, so no Node-SID for it.
    #
    # The FADs: router => { priority:, metric_type: 0, 1 or 2, and the
    # rules exclude_any, include_any, include_all, exclude_srlg }. S
    # sends none. expect: the winner, then S's first hops to D's loopback
    # and the metric; or unreachable; or taking_part false.
    #
    # The TI-LFA entries, ti_lfa_fa_* (docs/design/ti-lfa-flex-algo.md),
    # add +ti_lfa+ to expect: S protects its link to +failure+ (:link) or
    # that router (:node), and the backup of D's loopback: under
    # FLEX_ALGO, +flex+, and under algorithm 0, +zero+. Each is { via:
    # the first hop, labels: top first } or { unprotected: reason }. A
    # label is a number, or { adj: [from, to, link] }, the Adj-SID of
    # +from+ on link number +link+ (from 0) toward +to+, which its SRLB
    # gives when the adjacency comes up. Written from RFC 9855 sections
    # 5 and 7.1 by hand: the last label is D's Prefix-SID for the
    # algorithm in Q's SRGB, unless Q is D.
    #
    # Routers are numbered as they first appear, in the links then in the
    # networks, from 1: router ID and loopback 10.255.0.N, Prefix-SID
    # index N for algorithm 0 and 100 + N for FLEX_ALGO, SRGB 16000 +
    # 1000 N. Point-to-point link i, from 0, is 10.1.0.0/30 + 4 i, a at
    # .1 and b at .2; network j is 10.200.j.0/24, its mth member at .m.
    FLEX_ALGO = 128

    RED = 1
    GREEN = 2
    BLUE = 3
    YELLOW = 4

    # S to D by A at 1 each, or by B at 5 each.
    def self.square(top = {}, bottom = {}, top_d: top)
      [['S', 'A', 1, top], ['A', 'D', 1, top_d], ['S', 'B', 5, bottom], ['B', 'D', 5, bottom]]
    end

    FLEX_ALGO_TOPOLOGIES = [
      [:fa_exclude_any, 'A to D is red; the FAD excludes red: by B', 'RFC 9350 section 13, rule 1',
       { links: square({}, {}, top_d: { affinity: [RED] }) },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],
      [:fa_include_any, "A's links are blue, B's green; the FAD includes any of green and yellow: by B",
       'RFC 9350 section 13, rule 3',
       { links: square({ affinity: [BLUE] }, { affinity: [GREEN] }) },
       { 'D' => { priority: 100, include_any: [GREEN, YELLOW] } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],
      [:fa_include_all, "A's links have green only, B's green and blue; the FAD includes all of both: by B",
       'RFC 9350 section 13, rule 4',
       { links: square({ affinity: [GREEN] }, { affinity: [GREEN, BLUE] }) },
       { 'D' => { priority: 100, include_all: [GREEN, BLUE] } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],
      [:fa_exclude_srlg, 'A to D is in SRLG 10; the FAD excludes it: by B', 'RFC 9350 section 13, rule 2',
       { links: square({}, {}, top_d: { srlg: [10] }) },
       { 'D' => { priority: 100, exclude_srlg: [10] } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],
      [:fa_delay, "A's links 20 ms each, B's 2 ms; the FAD's metric is the delay: by B, 4 ms",
       'RFC 9350 section 5.1, metric type 1',
       { links: square({ delay: 20_000 }, { delay: 2_000 }) },
       { 'D' => { priority: 100, metric_type: 1 } },
       { winner: 'D', first_hops: ['B'], metric: 4_000 }],
      [:fa_te_metric, "A's links TE metric 50 each, B's 3; the FAD's metric is TE: by B, 6",
       'RFC 9350 section 5.1, metric type 2',
       { links: square({ te_metric: 50 }, { te_metric: 3 }) },
       { 'D' => { priority: 100, metric_type: 2 } },
       { winner: 'D', first_hops: ['B'], metric: 6 }],
      [:fa_link_no_metric, 'A to D has no delay; the FAD\'s metric is the delay: A to D is pruned, not 0, so by B',
       'RFC 9350 section 13, rule 5',
       { links: square({ delay: 1_000 }, { delay: 20_000 }, top_d: {}) },
       { 'D' => { priority: 100, metric_type: 1 } },
       { winner: 'D', first_hops: ['B'], metric: 40_000 }],
      [:fa_last_resort, 'S to A has a delay of 2^24 - 1, the only path: used, as a last resort',
       'RFC 9350 section 15.3',
       { links: [['S', 'A', 1, { delay: 0xFF_FFFF }], ['A', 'D', 1, { delay: 1 }]] },
       { 'D' => { priority: 100, metric_type: 1 } },
       { winner: 'D', first_hops: ['A'], metric: 0x100_0000 }],
      [:fa_node_not_participating, 'A does not take part: it is pruned, so by B', 'RFC 9350 section 13',
       { links: square, not_taking_part: ['A'] },
       { 'D' => { priority: 100 } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],
      [:fa_one_way, "D's link back to A is red, A's to D is not; the FAD excludes red: the two-way check is " \
                    "algorithm 0's, so by A",
       'RFC 9350 section 13, the two-way check',
       { links: [['S', 'A', 1, {}], ['A', 'D', 1, {}, { affinity: [RED] }], ['S', 'B', 5, {}], ['B', 'D', 5, {}]] },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', first_hops: ['A'], metric: 2 }],
      [:fa_priority, "D's FAD, IGP, priority 100; B's, delay, priority 200: B's wins, so by B on delay",
       'RFC 9350 section 5.3',
       { links: square({ delay: 20_000 }, { delay: 2_000 }) },
       { 'D' => { priority: 100 }, 'B' => { priority: 200, metric_type: 1 } },
       { winner: 'B', first_hops: ['B'], metric: 4_000 }],
      [:fa_router_id_tie, "A's FAD, IGP, and B's, delay, both priority 100: B has the greater router ID and " \
                          'wins, so by B on delay',
       'RFC 9350 section 5.3',
       { links: square({ delay: 20_000 }, { delay: 2_000 }) },
       { 'A' => { priority: 100 }, 'B' => { priority: 100, metric_type: 1 } },
       { winner: 'B', first_hops: ['B'], metric: 4_000 }],
      [:fa_no_fad, 'no router sends a FAD: S does not take part', 'RFC 9350 section 5.3',
       { links: square }, {}, { taking_part: false }],
      [:fa_partition, 'the only path is red; the FAD excludes red: D unreachable, no label route',
       'RFC 9350 section 14.1',
       { links: [['S', 'A', 1, {}], ['A', 'D', 1, { affinity: [RED] }]] },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', unreachable: true }],
      [:fa_transit_network, "S, A on network N, A its DR, each at 1; S's link to N is red, the FAD excludes " \
                            'red: the attributes are on the router\'s link to the network, so by B',
       'RFC 9350 section 13, rule 1; RFC 7684 section 3.1',
       { links: [['A', 'D', 1, {}], ['S', 'B', 5, {}], ['B', 'D', 5, {}]],
         lans: { 'N' => { dr: 'A', members: [['S', 1, { affinity: [RED] }], ['A', 1, {}]] } } },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', first_hops: ['B'], metric: 10 }],

      # ---- TI-LFA per algorithm, docs/design/ti-lfa-flex-algo.md ----
      #
      # S 1, F 2, D 3, A 4, B 5: SRGBs 17000, 19000, 20000, 21000 for S's
      # neighbors F, D, A, B; D's indexes 3 and 103.
      [:ti_lfa_fa_constraint, "S protects its link to F. A to D is red, which the FAD excludes: 128's repair " \
                              "goes by B, algorithm 0's by A",
       'RFC 9855 section 8',
       { links: [['S', 'F', 1, {}], ['F', 'D', 1, {}], ['S', 'A', 1, {}], ['A', 'D', 2, { affinity: [RED] }],
                 ['S', 'B', 5, {}], ['B', 'D', 5, {}]] },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', first_hops: ['F'], metric: 2,
         ti_lfa: { failure: 'F', mode: :link, flex: { via: 'B', labels: [21_103] }, zero: { via: 'A', labels: [20_003] } } }],
      # S 1, F 2, D 3, A 4, B 5, C 6. At delay, the post-convergence path
      # is S B C D, 4.5 ms. B is not in Q-space: B C D is 3.5 ms, B S F D
      # 3 ms. C is the PQ node: C's 106 in B's SRGB, then D's 103 in C's.
      # At IGP it is S A D, and A, the neighbor, is P and Q.
      [:ti_lfa_fa_metric, "S protects its link to F. The FAD's metric is the delay: 128's repair goes by B to C, " \
                          "the PQ node; algorithm 0's by A, at IGP",
       'RFC 9855 section 8; RFC 9350 section 5.1',
       { links: [['S', 'F', 1, { delay: 1_000 }], ['F', 'D', 1, { delay: 1_000 }], ['S', 'A', 1, { delay: 1_000 }],
                 ['A', 'D', 2, { delay: 50_000 }], ['S', 'B', 10, { delay: 1_000 }], ['B', 'C', 10, { delay: 1_000 }],
                 ['C', 'D', 10, { delay: 2_500 }]] },
       { 'D' => { priority: 100, metric_type: 1 } },
       { winner: 'D', first_hops: ['F'], metric: 2_000,
         ti_lfa: { failure: 'F', mode: :link, flex: { via: 'B', labels: [21_106, 22_103] },
                   zero: { via: 'A', labels: [20_003] } } }],
      # S 1, F 2, D 3, Q 4, P 5. Two links P to Q: link 4 at 9, red, and
      # link 5 at 10. P and Q are adjacent, apart from S's and D's
      # spaces: P's Adj-SID to Q, then D's SID in Q's SRGB, 20000. 128
      # prunes link 4, so its Adj-SID is link 5's (RFC 9350 section 14.1).
      [:ti_lfa_fa_adj_sid, "S protects its link to F. P to Q is two links; the FAD excludes the red one, which " \
                           "algorithm 0's repair takes by its Adj-SID: 128's takes the other's",
       'RFC 9350 section 14.1; RFC 9855 section 5.3',
       { links: [['S', 'F', 1, {}], ['F', 'D', 1, {}], ['D', 'Q', 1, {}], ['S', 'P', 1, {}],
                 ['P', 'Q', 9, { affinity: [RED] }], ['P', 'Q', 10, {}]] },
       { 'D' => { priority: 100, exclude_any: [RED] } },
       { winner: 'D', first_hops: ['F'], metric: 2,
         ti_lfa: { failure: 'F', mode: :link, flex: { via: 'P', labels: [{ adj: ['P', 'Q', 5] }, 20_103] },
                   zero: { via: 'P', labels: [{ adj: ['P', 'Q', 4] }, 20_003] } } }],
      # S 1, F 2, D 3, C 4, B 5. The ring S B C D, B to C at 3: B is not in
      # Q-space (B C D 4, B S F D 3), C is the PQ node. C takes part in 128 and sends no Prefix-SID for it, so no
      # Node-SID: no_sid (open question 2), where algorithm 0 pushes C's 4
      # in B's SRGB, then D's 3 in C's.
      [:ti_lfa_fa_no_sid, "S protects its link to F. C, the PQ node, takes part in 128 with no Node-SID for it: " \
                          'no_sid, where algorithm 0 is protected',
       'RFC 9855 section 8; RFC 9350 section 14.1',
       { links: [['S', 'F', 1, {}], ['F', 'D', 1, {}], ['D', 'C', 1, {}], ['C', 'B', 3, {}], ['B', 'S', 1, {}]],
         no_flex_sid: ['C'] },
       { 'D' => { priority: 100 } },
       { winner: 'D', first_hops: ['F'], metric: 2,
         ti_lfa: { failure: 'F', mode: :link, flex: { unprotected: :no_sid }, zero: { via: 'B', labels: [21_004, 20_003] } } }],
      # S 1, F 2, D 3, B 4. B is algorithm 0's only repair, and is no
      # vertex of 128's.
      [:ti_lfa_fa_not_taking_part, "S protects its link to F. The only repair goes through B, which does not " \
                                   'take part in 128: no_path for 128',
       'RFC 9855 section 8; RFC 9350 section 13',
       { links: [['S', 'F', 1, {}], ['F', 'D', 1, {}], ['S', 'B', 2, {}], ['B', 'D', 2, {}]], not_taking_part: ['B'] },
       { 'D' => { priority: 100 } },
       { winner: 'D', first_hops: ['F'], metric: 2,
         ti_lfa: { failure: 'F', mode: :link, flex: { unprotected: :no_path }, zero: { via: 'B', labels: [20_003] } } }],
      # F 1, D 2, S 3, X 4, B 5, Y 6. S, F and Y on network N, F its DR.
      # Node protection of F: F and S's link to N fail (RFC 5286 section
      # 3.3). X does not take part: 128's repair goes by B, D's 102 in
      # B's SRGB; algorithm 0's by X, D's 2 in X's. Y, on N, takes no part
      # either, and is no vertex of 128's.
      [:ti_lfa_fa_broadcast, "S protects F, its DR on network N, node and link. X and Y do not take part: 128's " \
                             "repair goes by B, algorithm 0's by X",
       'RFC 9855 section 8; RFC 5286 section 3.3',
       { links: [['F', 'D', 1, {}], ['S', 'X', 1, {}], ['X', 'D', 2, {}], ['S', 'B', 5, {}], ['B', 'D', 5, {}]],
         lans: { 'N' => { dr: 'F', members: [['S', 1, {}], ['F', 1, {}], ['Y', 1, {}]] } },
         not_taking_part: %w[X Y] },
       { 'D' => { priority: 100 } },
       { winner: 'D', first_hops: ['F'], metric: 2,
         ti_lfa: { failure: 'F', mode: :node, flex: { via: 'B', labels: [21_102] }, zero: { via: 'X', labels: [20_002] } } }],
      # S 1, F 2, D 3, A 4, B 5, C 6. A's link to B has a delay, B's back
      # does not: 128 keeps A to B and prunes B to A (RFC 9350 section
      # 13, rule 5, per direction). The repair S A B D uses A to B only:
      # A is P and Q, D's 103 in A's SRGB. A graph that dropped one-way
      # edges would repair by C, at 100 ms.
      [:ti_lfa_fa_one_way, "S protects its link to F. The FAD's metric is the delay, and A to B has one only " \
                           'in that direction: 128 keeps A to B and its repair takes it',
       'RFC 9855 section 8; RFC 9350 section 13',
       { links: [['S', 'F', 1, { delay: 1_000 }], ['F', 'D', 1, { delay: 1_000 }], ['S', 'A', 1, { delay: 1_000 }],
                 ['A', 'B', 1, { delay: 1_000 }, {}], ['B', 'D', 1, { delay: 1_000 }],
                 ['S', 'C', 10, { delay: 50_000 }], ['C', 'D', 10, { delay: 50_000 }]] },
       { 'D' => { priority: 100, metric_type: 1 } },
       { winner: 'D', first_hops: ['F'], metric: 2_000,
         ti_lfa: { failure: 'F', mode: :link, flex: { via: 'A', labels: [20_103] }, zero: { via: 'A', labels: [20_003] } } }]
    ].freeze

    module_function

    def flex_algo_names = FLEX_ALGO_TOPOLOGIES.map(&:first)

    def flex_algo_topologies
      FLEX_ALGO_TOPOLOGIES.map do |name, description, rfc, topology, fads, expect|
        { name: name, description: description, rfc: rfc, topology: topology, fads: fads, expect: expect }
      end
    end

    def flex_algo_topology(name)
      flex_algo_topologies.find { _1[:name] == name.to_sym } or
        raise ArgumentError, "unknown topology #{name.inspect}; the topologies are #{flex_algo_names.join(', ')}"
    end

    # The routers, in the order they are numbered.
    def flex_algo_systems(name)
      t = flex_algo_topology(name)[:topology]
      (t[:links].flat_map { _1.first(2) } + (t[:lans] || {}).values.flat_map { |l| l[:members].map(&:first) }).uniq
    end

    def flex_algo_rid(name, router) = "10.255.0.#{flex_algo_systems(name).index(router) + 1}"

    # The area as its routers would flood it, and what S needs to compute
    # it: { lsas: [Core::Lsa], interfaces: S's [{ name:, address:,
    # prefix_len: }], gateways: { address (Integer) => router } }. The
    # LSAs: each router-LSA and network-LSA; each router's Router
    # Information (SR-Algorithm, SRGB, its FAD), its loopback's extended
    # prefix LSA with both Prefix-SIDs, and an extended link LSA per link
    # with attributes, in an ASLA sub-TLV with X (Core::Area.asla).
    def flex_algo_area(name, seq: 0x8000_0001)
      e = flex_algo_topology(name)
      t = e[:topology]
      systems = flex_algo_systems(name)
      num = systems.each_with_index.to_h { |n, i| [n, i + 1] }
      rid = ->(n) { "10.255.0.#{num.fetch(n)}" }
      links = Hash.new { |h, k| h[k] = [] }  # router => router-LSA links
      attrs = Hash.new { |h, k| h[k] = [] }  # router => [[link type, link id, link data], attributes]
      interfaces = []
      gateways = {}
      t[:links].each_with_index do |(a, b, metric, there, back), i|
        there ||= {}
        back ||= there
        base = Core::Addr.to_i('10.1.0.0') + (4 * i)
        [[a, b, base + 1, base + 2, there], [b, a, base + 2, base + 1, back]].each do |from, to, mine, theirs, at|
          links[from] << { type: 1, id: rid.(to), data: Core::Addr.to_s(mine), metric: metric }
          links[from] << { type: 3, id: Core::Addr.to_s(base), data: '255.255.255.252', metric: metric }
          attrs[from] << [[1, rid.(to), Core::Addr.to_s(mine)], at] unless at.empty?
          next unless from == 'S'

          interfaces << { name: to, address: Core::Addr.to_s(mine), prefix_len: 30 }
          gateways[theirs] = to
        end
      end
      nets = []
      (t[:lans] || {}).each_with_index do |(lan_name, lan), j|
        addr = ->(m) { "10.200.#{j}.#{m}" }
        members = lan[:members].map(&:first)
        dr = addr.(members.index(lan[:dr]) + 1)
        lan[:members].each_with_index do |(n, metric, at), mi|
          links[n] << { type: 2, id: dr, data: addr.(mi + 1), metric: metric }
          attrs[n] << [[2, dr, addr.(mi + 1)], at] unless at.nil? || at.empty?
          interfaces << { name: lan_name, address: addr.(mi + 1), prefix_len: 24 } if n == 'S'
          gateways[Core::Addr.to_i(addr.(mi + 1))] = n
        end
        nets << Core::Lsa.network(dr_address: dr, advr: rid.(lan[:dr]), mask: Core::Addr.mask(24),
                                  attached: members.map { rid.(_1) }, seq: seq)
      end
      out = systems.map do |n|
        lo = { type: 3, id: rid.(n), data: '255.255.255.255', metric: 0 }
        Core::Lsa.router(advr: rid.(n), seq: seq, links: links[n] + [lo], options: 0x42)
      end + nets
      systems.each do |n|
        out.concat(flex_algo_opaque(rid.(n), num[n], !Array(t[:not_taking_part]).include?(n), e[:fads][n], attrs[n], seq,
                                    flex_sid: !Array(t[:no_flex_sid]).include?(n)))
      end
      { lsas: out, interfaces: interfaces, gateways: gateways }
    end

    # One router's opaque LSAs: RI, the extended prefix LSA of its
    # loopback, and an extended link LSA per link with attributes.
    def flex_algo_opaque(rid, n, taking_part, fad, attrs, seq, flex_sid: true)
      fads = fad ? [flex_algo_fad(fad)] : []
      ri = Core::RouterInformation.build(algorithms: taking_part ? [0, FLEX_ALGO] : [0],
                                         srgb: [[16_000 + (1000 * n), 1000]], srlb: [SRLB], fads: fads)
      sids = [Core::ExtendedPrefix::PrefixSid.new(flags: 0, sid: n)]
      sids << Core::ExtendedPrefix::PrefixSid.new(flags: 0, algorithm: FLEX_ALGO, sid: 100 + n) if flex_sid
      pfx = Core::ExtendedPrefix::Prefix.new(route_type: 1, prefix: "#{rid}/32", flags: Core::ExtendedPrefix::N_FLAG,
                                             subs: sids)
      out = [opaque_lsa(rid, RI, 0, ri, seq),
             opaque_lsa(rid, EXT_PREFIX, 1, Core::ExtendedPrefix::Body.new(tlvs: [pfx]), seq)]
      attrs.each_with_index do |((type, id, data), at), k|
        link = Core::ExtendedLink::Link.new(link_type: type, link_id: id, link_data: data,
                                            subs: [Core::Area.asla(at)])
        out << opaque_lsa(rid, EXT_LINK, k + 1, Core::ExtendedLink::Body.new(tlvs: [link]), seq)
      end
      out
    end

    # A FAD TLV from a catalog entry's FAD: calculation type 0.
    def flex_algo_fad(f)
      d = { metric_type: f.fetch(:metric_type, 0), priority: f.fetch(:priority),
            exclude_any: f.fetch(:exclude_any, []), include_any: f.fetch(:include_any, []),
            include_all: f.fetch(:include_all, []), exclude_srlg: f.fetch(:exclude_srlg, []) }
      Core::FlexAlgo.fad(FLEX_ALGO, d)
    end
  end
end
