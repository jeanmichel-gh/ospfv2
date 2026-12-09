# frozen_string_literal: true

require_relative '../core/addr'
require_relative '../core/lsa'
require_relative '../core/extended'
require_relative '../core/router_information'

module OSPFv2
  module Fault
    # TI-LFA's topologies (docs/design/ti-lfa.md, "The fault catalog";
    # step 4a): well formed, each hard for TI-LFA in its own way, with the
    # RFC section it tests and what that section expects. isis's ten
    # (ISIS::Fault::TOPOLOGIES) as OSPF has them, then OSPF's own:
    # broadcast networks, parallel links, two Adj-SIDs, a costed-out
    # link.
    #
    # Each entry: [name, description, rfc, topology, PLR, failure,
    # destination, expect]. Written by hand from the RFC, never computed.
    #
    # A topology:
    # * links: [a, b, metric], a point-to-point link both ends report at
    #   that metric; [a, b, metric, "one_way"], one only a reports. Two
    #   links between the same routers are parallel links.
    # * lans: { name => { dr:, members: [[router, metric], ...] } }, a
    #   broadcast network, its DR, and each member's metric to it.
    # * max_metric: routers whose router-LSA has every link to a router or
    #   a network at 0xFFFF, RFC 6987's MaxLinkMetric: OSPF's overload.
    # * two_adj_sids: [[a, b]], a's link to b carrying an Adj-SID with B
    #   set before the one with B clear (RFC 8665 section 6.1).
    #
    # The failure is [:link, neighbor], or [:link, neighbor, n] for the
    # PLR's nth link to it, or [:link, network]; [:node, neighbor], or
    # [:node, neighbor, network] for a neighbor over a network. expect is
    # the repair, its case (RFC 9855 5.1 to 5.4), first hop, P, Q and
    # segments ([:node, X] for X's Node-SID, [:adj, X, Y] for X's Adj-SID
    # to Y), and with parallel links the PLR's +link+ it leaves on; or {
    # unprotected: reason }; or { ecmp: [the first hops left] }.
    #
    # Systems are numbered as they first appear, in the links then in the
    # networks, from 1: router ID and loopback 10.255.0.N, Node-SID index
    # N, SRGB 16000 + 1000 N, size 1000, so a label from the wrong block
    # shows. The links' addresses are Fault.ti_lfa_area's.
    TOO_DEEP_CHAIN = 30

    # The same small LAN for ti_lfa_lan_link and ti_lfa_lan_node: S, F
    # and A on N, F's DR, each at 1; F to D at 1, A to D at 5; S to B at
    # 10, B to D at 1. Across the network S reaches D by A at 7; avoiding
    # it, by B at 11.
    LAN = { links: [%w[S B 10], %w[B D 1], %w[F D 1], %w[A D 5]],
            lans: { 'N' => { dr: 'F', members: [['S', 1], ['F', 1], ['A', 1]] } } }.freeze

    TI_LFA_TOPOLOGIES = [
      [:ti_lfa_neighbor, 'the neighbor on the post-convergence path is in P and Q: no segment', 'RFC 9855 5.1',
       { links: [%w[S F 1], %w[F D 1], %w[S N 2], %w[N D 1]] }, 'S', [:link, 'F'], 'D',
       { case: :neighbor, first_hop: 'N', p: 'N', q: 'N', segments: [] }],
      [:ti_lfa_pq_node, "B is in A's P-space and in Q(D): B's Node-SID", 'RFC 9855 5.2',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1], %w[B D 3]] }, 'S', [:link, 'F'], 'D',
       { case: :pq_node, first_hop: 'A', p: 'B', q: 'B', segments: [[:node, 'B']] }],
      [:ti_lfa_p_and_q_adjacent, "P is B, Q is D, adjacent: B's Node-SID then B's Adj-SID to D", 'RFC 9855 5.3',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1], %w[B D 5]] }, 'S', [:link, 'F'], 'D',
       { case: :p_and_q_adjacent, first_hop: 'A', p: 'B', q: 'D', segments: [[:node, 'B'], [:adj, 'B', 'D']] }],
      [:ti_lfa_figure_1, 'RFC 9855 Figure 1, node N1 fails: P R1 and Q R3 apart', 'RFC 9855 5.4',
       { links: [%w[S N1 1], %w[N1 D 1], %w[S N2 1], %w[S N3 1000], %w[N1 R1 1], %w[N1 R2 1], %w[D R3 1],
                 %w[N2 R1 1], %w[R1 R2 1000], %w[R2 R3 1000], %w[N3 R1 1000]] }, 'S', [:node, 'N1'], 'D',
       { case: :p_and_q_apart, first_hop: 'N2', p: 'R1', q: 'R3',
         segments: [[:node, 'R1'], [:adj, 'R1', 'R2'], [:adj, 'R2', 'R3']] }],
      [:ti_lfa_figure_2, 'RFC 9855 Figure 2, R2 protects against node R3: Adj-SIDs R7-R8 and R8-R4', 'RFC 9855 9',
       { links: [%w[S R2 1], %w[R2 R3 1], %w[R3 R4 1], %w[R4 R5 1], %w[R5 D 1], %w[R2 R7 1000], %w[R3 R7 1],
                 %w[R3 R8 1], %w[R7 R8 1000], %w[R8 R4 1000], %w[R7 R9 1000], %w[R8 R10 1], %w[R9 R10 1]] },
       'R2', [:node, 'R3'], 'D',
       { case: :p_and_q_apart, first_hop: 'R7', p: 'R7', q: 'R4', segments: [[:adj, 'R7', 'R8'], [:adj, 'R8', 'R4']] }],
      [:ti_lfa_no_path, 'the failure cuts the destination off', 'RFC 9855 5',
       { links: [%w[S F 1], %w[F D 1]] }, 'S', [:link, 'F'], 'D', { unprotected: :no_path }],
      [:ti_lfa_ecmp, 'another primary first hop survives: no repair list', 'RFC 9855 5',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A D 1]] }, 'S', [:link, 'F'], 'D', { ecmp: ['A'] }],
      [:ti_lfa_overload, "the only other path crosses B, whose router-LSA has every link at 0xFFFF (RFC 6987): " \
                         'costed out, so no repair',
       'RFC 9855 5, RFC 6987 2',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1], %w[B D 5]], max_metric: ['B'] }, 'S', [:link, 'F'], 'D',
       { unprotected: :costed_out }],
      [:ti_lfa_one_way, 'the only other path has a link only A reports: it does not count, so no repair',
       'RFC 9855 5, RFC 2328 16.1',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1 one_way], %w[B D 3]] }, 'S', [:link, 'F'], 'D',
       { unprotected: :no_path }],
      [:ti_lfa_too_deep, "P and Q #{TOO_DEEP_CHAIN} hops apart: #{TOO_DEEP_CHAIN + 1} labels, past the kernel's 30",
       'RFC 9855 5.4',
       { links: [%w[S F 1], %w[F D 1], %w[S A0 1], ["A#{TOO_DEEP_CHAIN}", 'D', '1']] +
                (0..TOO_DEEP_CHAIN).map { |i| ["A#{i}", 'F', '1'] } +
                (0...TOO_DEEP_CHAIN).map { |i| ["A#{i}", "A#{i + 1}", '1000'] } },
       'S', [:node, 'F'], 'D', { unprotected: :too_deep }],
      # OSPF's own.
      [:ti_lfa_lan_link, 'the primary is over a broadcast network: losing our interface loses the network, ' \
                         'so the repair avoids it, by B, not across it by A',
       'RFC 9855 5.1, RFC 5286 3.3',
       LAN, 'S', [:link, 'N'], 'D', { case: :neighbor, first_hop: 'B', p: 'B', q: 'B', segments: [] }],
      [:ti_lfa_lan_node, 'node protection of F, the DR, over a broadcast network: the repair avoids F and the ' \
                         'network together, by B, not across it by A',
       'RFC 9855 5.1, RFC 5286 3.3',
       LAN, 'S', [:node, 'F', 'N'], 'D', { case: :neighbor, first_hop: 'B', p: 'B', q: 'B', segments: [] }],
      [:ti_lfa_lan_adj_sid, "a repair across a broadcast network: B's Node-SID, then B's LAN Adj-SID to D, " \
                            'past the network whose DR is C',
       'RFC 9855 5.3, RFC 8665 6.2',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1]],
         lans: { 'M' => { dr: 'C', members: [['C', 5], ['B', 5], ['D', 5]] } } }, 'S', [:link, 'F'], 'D',
       { case: :p_and_q_adjacent, first_hop: 'A', p: 'B', q: 'D', segments: [[:node, 'B'], [:adj, 'B', 'D']] }],
      [:ti_lfa_parallel_links, 'two links to F, at 1 and at 5: losing the first, the repair leaves on the second',
       'RFC 9855 5.1, RFC 2328 12.4.1.1',
       { links: [%w[S F 1], %w[S F 5], %w[F D 1], %w[S A 10], %w[A D 10]] }, 'S', [:link, 'F', 1], 'D',
       { case: :neighbor, first_hop: 'F', p: 'F', q: 'F', segments: [], link: 2 }],
      [:ti_lfa_parallel_ecmp, 'two links to F, both at 1, both primaries: losing one leaves the other', 'RFC 9855 5',
       { links: [%w[S F 1], %w[S F 1], %w[F D 1]] }, 'S', [:link, 'F', 1], 'D', { ecmp: ['F'] }],
      [:ti_lfa_two_adj_sids, "as ti_lfa_p_and_q_adjacent, with B's link to D carrying two Adj-SIDs, B set first: " \
                             'the repair takes the one with B clear',
       'RFC 9855 9, RFC 8665 6.1',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], %w[A B 1], %w[B D 5]], two_adj_sids: [%w[B D]] }, 'S', [:link, 'F'],
       'D', { case: :p_and_q_adjacent, first_hop: 'A', p: 'B', q: 'D', segments: [[:node, 'B'], [:adj, 'B', 'D']] }],
      [:ti_lfa_costed_out, 'the only other path has a link at 0xFFFF, both ways: costed out, so no repair',
       'RFC 9855 5, RFC 5286 3.5, RFC 6987 2',
       { links: [%w[S F 1], %w[F D 1], %w[S A 1], ['A', 'D', 0xFFFF.to_s]] }, 'S', [:link, 'F'], 'D',
       { unprotected: :costed_out }],
      # RFC 5286 Figure 5 (docs/design/ti-lfa-hold.md): N2 reaches D
      # through S before the failure, so N2, S's new primary after it,
      # was not loop-free. N1 is the LFA; TI-LFA's repair follows the
      # post-convergence path, through N2, with N2's Adj-SID to D. Once
      # S's SPF installs the plain route through N2, a packet for D goes
      # back to S until N2 converges: the micro-loop of RFC 5286 4.1.
      [:ti_lfa_rfc5286_figure_5, "RFC 5286 Figure 5: the new primary N2 was not loop-free; the repair is N2's " \
                                 'Adj-SID to D, on the post-convergence path',
       'RFC 9855 5.3, RFC 5286 4.1',
       { links: [%w[S E 1], %w[E D 1], %w[N2 S 1], %w[S N1 10], %w[N1 D 10], %w[N2 D 10]] }, 'S', [:link, 'E'], 'D',
       { case: :p_and_q_adjacent, first_hop: 'N2', p: 'N2', q: 'D', segments: [[:adj, 'N2', 'D']] }]
    ].freeze

    # An inter-area and an external route behind the simulator
    # (docs/design/ti-lfa.md, "From repair to route"): the router under
    # test is the PLR, with TI-LFA on its link to the simulator, its only
    # link. Step 7 repairs both toward their exit
    # (docs/design/ti-lfa-inter-area.md), and with the link gone no exit is
    # left: :no_path. Each entry: [name, description, rfc, a simulator
    # topology file, prefix, expect].
    TI_LFA_ROUTES = [
      [:ti_lfa_inter_area, 'a summary-LSA from an ABR behind the simulator, its only way: no exit is left',
       'RFC 5286 6.3',
       { 'routers' => [{ 'name' => 'abr', 'id' => '10.255.1.1', 'summaries' => [{ 'prefix' => '198.51.100.0/24', 'metric' => 10 }] }],
         'links' => [%w[sim abr]] },
       '198.51.100.0/24', { unprotected: :no_path }],
      [:ti_lfa_external, 'an AS-external-LSA from an ASBR behind the simulator, its only way: no exit is left',
       'RFC 5286 6.3',
       { 'routers' => [{ 'name' => 'asbr', 'id' => '10.255.1.2', 'externals' => [{ 'prefix' => '203.0.113.0/24', 'metric' => 20 }] }],
         'links' => [%w[sim asbr]] },
       '203.0.113.0/24', { unprotected: :no_path }]
    ].freeze

    # Adj-SIDs, as Fault.ti_lfa_area gives them: router N's own labels
    # from ADJ_BASE + 100 N, its kth link's at + k, a LAN Adj-SID to the
    # mth member of a network at + 50 + m, and the B-set one at + 80 + k.
    ADJ_BASE = 500_000

    module_function

    def ti_lfa_names = TI_LFA_TOPOLOGIES.map(&:first)

    def ti_lfa_routes
      TI_LFA_ROUTES.map do |name, description, rfc, file, prefix, expect|
        { name: name, description: description, rfc: rfc, file: file, prefix: prefix, expect: expect }
      end
    end

    def ti_lfa_topologies
      TI_LFA_TOPOLOGIES.map do |name, description, rfc, topology, plr, failure, destination, expect|
        { name: name, description: description, rfc: rfc, topology: topology, plr: plr, failure: failure,
          destination: destination, expect: expect }
      end
    end

    def ti_lfa_topology(name)
      ti_lfa_topologies.find { _1[:name] == name.to_sym } or
        raise ArgumentError, "unknown topology #{name.inspect}; the topologies are #{ti_lfa_names.join(', ')}"
    end

    # The systems, in the order they are numbered.
    def ti_lfa_systems(name)
      t = ti_lfa_topology(name)[:topology]
      (t[:links].flat_map { _1.first(2) } + (t[:lans] || {}).values.flat_map { |l| l[:members].map(&:first) }).uniq
    end

    # The area a topology is, as the routers in it would flood it:
    #   { lsas: [Core::Lsa], node_sids: { [:router, id] => index },
    #     extended_links: as Instance#extended_links, ids: { name => node },
    #     addresses: { [router, n] => address of its nth link } }
    # Point-to-point link i, from 0, is 10.1.0.0/30 + 4 i, a at .1 and b
    # at .2; network j is 10.200.j.0/24, its mth member at .m.
    def ti_lfa_area(name)
      t = ti_lfa_topology(name)[:topology]
      systems = ti_lfa_systems(name)
      num = systems.each_with_index.to_h { |n, i| [n, i + 1] }
      rid = ->(n) { "10.255.0.#{num.fetch(n)}" }
      max = Array(t[:max_metric])
      two = Array(t[:two_adj_sids])
      links = Hash.new { |h, k| h[k] = [] }  # router => router-LSA links
      ext = Hash.new { |h, k| h[k] = [] }    # router => extended links
      addresses = {}
      count = Hash.new(0)
      adj = lambda do |n, k, b_set: false|
        { flags: (b_set ? 0x80 : 0) | 0x60, weight: 0, sid: ADJ_BASE + (100 * num[n]) + (b_set ? 80 : 0) + k }
      end
      t[:links].each_with_index do |(a, b, metric, way), i|
        base = (Core::Addr.to_i('10.1.0.0') + (4 * i))
        ends = [[a, b, base + 1], [b, a, base + 2]]
        ends = ends.first(1) if way == 'one_way'
        ends.each do |from, to, addr|
          k = (count[from] += 1)
          addresses[[from, k]] = addr
          m = max.include?(from) ? 0xFFFF : Integer(metric)
          links[from] << { type: 1, id: rid.(to), data: Core::Addr.to_s(addr), metric: m }
          links[from] << { type: 3, id: Core::Addr.to_s(base), data: '255.255.255.252', metric: Integer(metric) }
          sids = [adj.(from, k)]
          sids.unshift(adj.(from, k, b_set: true)) if two.include?([from, to])
          ext[from] << { link_type: 1, link_id: rid.(to), link_data: Core::Addr.to_s(addr), adj_sids: sids, lan_adj_sids: [] }
        end
      end
      nets = []
      (t[:lans] || {}).each_with_index do |(_, lan), j|
        addr = ->(m) { "10.200.#{j}.#{m}" }
        members = lan[:members].map(&:first)
        dr = addr.(members.index(lan[:dr]) + 1)
        lan[:members].each_with_index do |(n, metric), mi|
          k = (count[n] += 1)
          addresses[[n, k]] = Core::Addr.to_i(addr.(mi + 1))
          links[n] << { type: 2, id: dr, data: addr.(mi + 1), metric: max.include?(n) ? 0xFFFF : metric }
          to_dr = n == lan[:dr] ? [] : [adj.(n, k)]
          lan_sids = members.each_with_index.filter_map do |m, x|
            next if m == n || m == lan[:dr]

            adj.(n, k).merge(neighbor: rid.(m), sid: ADJ_BASE + (100 * num[n]) + 50 + x + 1)
          end
          ext[n] << { link_type: 2, link_id: dr, link_data: addr.(mi + 1), adj_sids: to_dr, lan_adj_sids: lan_sids }
        end
        nets << Core::Lsa.network(dr_address: dr, advr: rid.(lan[:dr]), mask: Core::Addr.mask(24),
                                  attached: members.map { rid.(_1) }, seq: 1)
      end
      routers = systems.map do |n|
        lo = { type: 3, id: rid.(n), data: '255.255.255.255', metric: 0 }
        Core::Lsa.router(advr: rid.(n), seq: 1, links: links[n] + [lo])
      end
      ids = systems.to_h { [_1, [:router, Core::Addr.to_i(rid.(_1))]] }
      (t[:lans] || {}).each_with_index do |(lan_name, lan), j|
        ids[lan_name] = [:network, Core::Addr.to_i("10.200.#{j}.#{lan[:members].map(&:first).index(lan[:dr]) + 1}")]
      end
      { lsas: routers + nets, node_sids: systems.to_h { [ids[_1], num[_1]] },
        extended_links: systems.to_h { [rid.(_1), { links: ext[_1] }] }, ids: ids, addresses: addresses }
    end

    # Router N's SRGB in every topology: [16000 + 1000 N, 1000].
    def ti_lfa_srgb(n) = [16_000 + (1000 * n), 1000]

    SRLB = [15_000, 1_000].freeze

    # The topology as the LSAs its routers flood (step 4b): each router-LSA
    # and network-LSA of ti_lfa_area, and each router's Router Information
    # (its SRGB), its Node-SID on its loopback, and an extended link LSA
    # per link with its Adj-SIDs. With +attach+, a router ID: +plr+'s
    # router-LSA has a point-to-point link to it at metric 1, its address
    # 10.254.0.2, so the area hangs off a simulator whose router-LSA has
    # the link back (ti_lfa_attach). Every LSA at sequence +seq+.
    def ti_lfa_lsas(name, attach: nil, seq: 0x8000_0001)
      area = ti_lfa_area(name)
      plr = ti_lfa_topology(name)[:plr]
      systems = ti_lfa_systems(name)
      out = area[:lsas].map do |l|
        next Core::Lsa.build(type: l.type, ls_id: l.ls_id, advr: l.advr, seq: seq, body: l.body) if l.type == 2

        _, links = l.router_body
        links = links.map { { type: _1.type, id: _1.id, data: _1.data, metric: _1.metric } }
        links << { type: 1, id: attach, data: '10.254.0.2', metric: 1 } if attach && area[:ids][plr][1] == l.advr
        Core::Lsa.router(advr: l.advr, seq: seq, links: links, options: 0x42)
      end
      systems.each_with_index do |n, i|
        rid = Core::Addr.to_s(area[:ids][n][1])
        ri = Core::RouterInformation.build(algorithms: [0], srgb: [ti_lfa_srgb(i + 1)], srlb: [SRLB])
        out << opaque_lsa(rid, RI, 0, ri, seq)
        sid = Core::ExtendedPrefix::PrefixSid.new(flags: 0, sid: i + 1)
        pfx = Core::ExtendedPrefix::Prefix.new(route_type: 1, prefix: "#{rid}/32", flags: Core::ExtendedPrefix::N_FLAG,
                                               subs: [sid])
        out << opaque_lsa(rid, EXT_PREFIX, 1, Core::ExtendedPrefix::Body.new(tlvs: [pfx]), seq)
        area[:extended_links][rid][:links].each_with_index do |l, k|
          subs = l[:adj_sids].map { Core::ExtendedLink::AdjSid.new(flags: _1[:flags], weight: 0, sid: _1[:sid]) } +
                 l[:lan_adj_sids].map do
                   Core::ExtendedLink::LanAdjSid.new(flags: _1[:flags], weight: 0, sid: _1[:sid], neighbor: _1[:neighbor])
                 end
          link = Core::ExtendedLink::Link.new(link_type: l[:link_type], link_id: l[:link_id], link_data: l[:link_data],
                                              subs: subs)
          out << opaque_lsa(rid, EXT_LINK, k + 1, Core::ExtendedLink::Body.new(tlvs: [link]), seq)
        end
      end
      out
    end

    # The simulator's side of +attach+: its router-LSA's link to the PLR.
    def ti_lfa_attach(name)
      area = ti_lfa_area(name)
      { type: 1, id: Core::Addr.to_s(area[:ids][ti_lfa_topology(name)[:plr]][1]), data: '10.254.0.1', metric: 1 }
    end

    def opaque_lsa(rid, type, id, body, seq)
      Core::Lsa.build(type: 10, ls_id: opaque_id(type, id), advr: rid, seq: seq, body: body.encode, options: 0x42)
    end
  end
end
