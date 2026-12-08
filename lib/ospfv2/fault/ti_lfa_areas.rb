# frozen_string_literal: true

module OSPFv2
  module Fault
    # TI-LFA's inter-area and external routes (docs/design/ti-lfa-inter-area.md,
    # step 7): topologies in several areas, each with the RFC section it
    # tests and the backup that section expects. Written by hand from the
    # RFC, never computed.
    #
    # Each entry: [name, description, rfc, topology, PLR, failed link,
    # route, expect].
    #
    # A topology:
    # * links: [a, b, metric, area], a point-to-point link in +area+ (0
    #   when left out).
    # * stubs: { router => [[prefix, area]] }, a passive interface.
    # * externals: { router => [{ prefix:, metric:, type:, forwarding: }] }.
    # * virtual_links: [[a, b, transit area]].
    # * maximum_labels: the PLR's.
    #
    # The failure is the PLR's link to a neighbor. expect is the backup:
    # its exit (E), the router it leaves for, and its labels top first;
    # or { unprotected: reason }.
    #
    # Systems are numbered as they first appear in the links, from 1:
    # router ID and loopback 10.255.0.N, Node-SID index N, SRGB 16000 +
    # 1000 N, as Fault.ti_lfa_area. A router's loopback is in the backbone
    # when it has a link there, else in the area of its first link. The
    # labels: the repair's segments, E's Node-SID in Q's SRGB unless Q is
    # E, then the route's Prefix-SID in E's SRGB.
    TI_LFA_AREAS = [
      # Area 1: S-A-B and S-C-B. B is the ABR, D behind it in area 0.
      [:ti_lfa_ia_one_abr,
       "an inter-area route through one ABR: repaired toward B, C first; B's Node-SID in C's SRGB pins the exit, D's in B's SRGB follows",
       'RFC 9855 7.1',
       { links: [%w[S A 10 1], %w[A B 10 1], %w[S C 10 1], %w[C B 25 1], %w[B D 10 0]] },
       'S', %w[S A], '10.255.0.5/32', { exit: 'B', first_hop: 'C', labels: [20_003, 19_005] }],
      # B1 through A, B2 through C. Without S-A, B1 is out of reach in area 1.
      [:ti_lfa_ia_exit_moves,
       'two ABRs; the failure moves the exit from B1 to B2: the post-convergence exit, where the pre-failure one has no path',
       'RFC 5286 6.1',
       { links: [%w[S A 10 1], %w[A B1 10 1], %w[S C 10 1], %w[C B2 10 1], %w[B1 D 10 0], %w[B2 D 15 0]] },
       'S', %w[S A], '10.255.0.6/32', { exit: 'B2', first_hop: 'C', labels: [20_005, 21_006] }],
      # After the failure B1 is at 25 + 10, B2 at 20 + 30.
      [:ti_lfa_ia_exit_stays,
       'two ABRs; the failure leaves the exit at B1, reached through C',
       'RFC 5286 6.1',
       { links: [%w[S A 10 1], %w[A B1 10 1], %w[S C 10 1], %w[C B1 15 1], %w[C B2 10 1], %w[B1 D 10 0], %w[B2 D 30 0]] },
       'S', %w[S A], '10.255.0.6/32', { exit: 'B1', first_hop: 'C', labels: [20_003, 19_006] }],
      [:ti_lfa_ext_asbr_in_area,
       'an external route from an ASBR in the area: repaired toward X; no Prefix-SID, so X routes it as IP',
       'RFC 9855 7.1',
       { links: [%w[S A 10], %w[A X 10], %w[S C 10], %w[C X 25]],
         externals: { 'X' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }] } },
       'S', %w[S A], '198.51.100.0/24', { exit: 'X', first_hop: 'C', labels: [20_003] }],
      [:ti_lfa_ext_type4,
       'an external route from an ASBR behind an ABR: the exit is B, which sends the type 4',
       'RFC 2328 16.4',
       { links: [%w[S A 10 1], %w[A B 10 1], %w[S C 10 1], %w[C B 25 1], %w[B D 10 0]],
         externals: { 'D' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }] } },
       'S', %w[S A], '198.51.100.0/24', { exit: 'B', first_hop: 'C', labels: [20_003] }],
      # The forwarding address is on Y's stub; X is past Y.
      [:ti_lfa_ext_forwarding,
       'an external route with a forwarding address: the exit is Y, which has the address, not the ASBR X',
       'RFC 5286 6.3.1',
       { links: [%w[S A 10], %w[A Y 10], %w[S C 10], %w[C Y 25], %w[Y X 10]],
         stubs: { 'Y' => [['192.0.2.1/24', 0]] },
         externals: { 'X' => [{ prefix: '203.0.113.0/24', metric: 20, type: 2, forwarding: '192.0.2.5' }] } },
       'S', %w[S A], '203.0.113.0/24', { exit: 'Y', first_hop: 'C', labels: [20_003] }],
      [:ti_lfa_ia_too_deep,
       "ti_lfa_ia_one_abr with maximum-labels 1: B's Node-SID makes two",
       'RFC 9855 7.1',
       { links: [%w[S A 10 1], %w[A B 10 1], %w[S C 10 1], %w[C B 25 1], %w[B D 10 0]], maximum_labels: 1 },
       'S', %w[S A], '10.255.0.5/32', { unprotected: :too_deep }],
      # A virtual link from B to Z crosses area 1; Z is B's neighbor there.
      [:ti_lfa_ia_virtual_link,
       "ti_lfa_ia_one_abr with a virtual link through area 1: a path may leave the backbone through the area",
       'RFC 5286 6.3 a',
       { links: [%w[S A 10 1], %w[A B 10 1], %w[S C 10 1], %w[C B 25 1], %w[B D 10 0], %w[B Z 10 1], %w[Z W 10 2]],
         virtual_links: [%w[B Z 1]] },
       'S', %w[S A], '10.255.0.5/32', { unprotected: :virtual_link }],
      # B has an interface in the backbone and no neighbor there.
      [:ti_lfa_ext_alternate_abr,
       'an ABR of area 1, B, with no adjacency in the backbone: it reads every area’s summaries',
       'RFC 5286 6.3 b',
       { links: [%w[S Y 10 0], %w[S A 10 1], %w[A X 10 1], %w[S C 10 1], %w[C X 25 1], %w[C B 10 1]],
         stubs: { 'B' => [['192.0.2.9/32', 0]] },
         externals: { 'X' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }] } },
       'S', %w[S A], '198.51.100.0/24', { unprotected: :alternate_abr }],
      # X is in area 1 and the backbone.
      [:ti_lfa_ext_asbr_is_abr,
       'an ASBR that is also an ABR, announced into several areas',
       'RFC 5286 6.3 c',
       { links: [%w[S A 10 1], %w[A X 10 1], %w[S C 10 1], %w[C X 25 1], %w[X Y 10 0]],
         externals: { 'X' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }] } },
       'S', %w[S A], '198.51.100.0/24', { unprotected: :asbr_in_areas }],
      # S is an ABR; X1 is in area 1, X2 in the backbone, the same prefix.
      [:ti_lfa_ext_in_areas,
       'one external prefix from two ASBRs in different areas',
       'RFC 5286 6.3 d',
       { links: [%w[S A 10 1], %w[A X1 10 1], %w[S C 10 1], %w[C X1 25 1], %w[S Y 10 0], %w[Y X2 30 0]],
         externals: { 'X1' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }],
                      'X2' => [{ prefix: '198.51.100.0/24', metric: 20, type: 2 }] } },
       'S', %w[S A], '198.51.100.0/24', { unprotected: :external_in_areas }]
    ].freeze

    module_function

    def ti_lfa_areas
      TI_LFA_AREAS.map do |name, description, rfc, topology, plr, failure, route, expect|
        { name: name, description: description, rfc: rfc, topology: topology, plr: plr, failure: failure,
          route: route, expect: expect }
      end
    end

    def ti_lfa_area_entry(name)
      ti_lfa_areas.find { _1[:name] == name.to_sym } or
        raise ArgumentError, "unknown entry #{name.inspect}; the entries are #{TI_LFA_AREAS.map(&:first).join(', ')}"
    end

    # The systems of an entry, in the order they are numbered.
    def ti_lfa_area_systems(entry) = entry[:topology][:links].flat_map { _1.first(2) }.uniq

    # A system's loopback area: the backbone when it has a link there,
    # else the area of its first link.
    def ti_lfa_area_loopback(entry, name)
      areas = entry[:topology][:links].select { _1.first(2).include?(name) }.map { (_1[3] || 0).to_i }
      areas.include?(0) ? 0 : areas.first
    end
  end
end
