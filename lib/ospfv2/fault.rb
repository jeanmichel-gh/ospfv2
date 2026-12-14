# frozen_string_literal: true

require_relative 'core/addr'
require_relative 'core/lsa'
require_relative 'core/validation'

module OSPFv2
  # Opaque and SR LSAs that are wrong on purpose, each named after the
  # finding it makes (docs/design/sr-ospf.md, step 0). The tests send
  # them to ospfd, and the simulator's POST /api/fault floods one.
  #
  # An entry is [name, finding, description, build]. +build+ takes a
  # context and gives [LS type, link state ID, body]. What the RFC
  # expects and its text come from the finding's rule in
  # OSPFv2::Validation, so the two cannot drift apart. Building never
  # validates.
  #
  # RFC 2328's own entries (header, Hello, DD, LSU) are routescope
  # protocol-conventions' item, not these.
  module Fault
    # The opaque types (RFC 5250 section 3): Router Information (RFC
    # 7770), extended prefix and extended link (RFC 7684).
    RI = Validation::OPAQUE_RI
    EXT_PREFIX = Validation::OPAQUE_EXT_PREFIX
    EXT_LINK = Validation::OPAQUE_EXT_LINK

    CATALOG = [
      [:opaque_as_in_stub, :opaque_as_in_stub, 'a correct Router Information LSA, flooded as a type 11 into a stub area',
       ->(c) { [11, opaque_id(RI, 0), Fault.router_information(c)] }],
      [:sr_algorithm_twice, :sr_algorithm_twice, 'a Router Information LSA with two SR-Algorithm TLVs',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, algorithms: [[0], [0, 1]])] }],
      [:sid_label_range_zero, :sid_label_range_zero, 'a Router Information LSA whose SID/Label Range has size 0',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, srgb: [c[:srgb][0], 0])] }],
      [:srlb_range_zero, :srlb_range_zero, 'a Router Information LSA whose SR Local Block has size 0',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, srlb: [c[:srlb][0], 0])] }],
      [:range_two_sid_labels, :range_two_sid_labels, 'a Router Information LSA whose SID/Label Range has two SID/Label sub-TLVs',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, srgb_subs: 2)] }],
      [:prefix_sid_vl_invalid, :prefix_sid_vl_invalid, 'an extended prefix LSA whose Prefix-SID has V set and L clear',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, flags: V_FLAG)] }],
      [:prefix_tlv_twice, :prefix_tlv_twice, 'an extended prefix LSA with the Extended Prefix TLV for its /32 twice',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c) * 2] }],
      [:link_tlv_twice, :link_tlv_twice, 'an extended link LSA with two Extended Link TLVs',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c) + Fault.extended_link(c, link_id: '10.255.0.8')] }],
      [:adj_sid_vl_invalid, :adj_sid_vl_invalid, 'an extended link LSA whose Adj-SID has V set and L clear',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c, flags: 0x40)] }],
      [:prefix_sid_multiple, :prefix_sid_multiple, 'an extended prefix LSA with two Prefix-SIDs for algorithm 0',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, sids: 2)] }],
      [:tlv_overrun, :tlv_overrun, 'an extended prefix LSA whose Prefix-SID sub-TLV runs 4 octets past its TLV',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, overrun: 4)] }],
      # Link attributes for flex-algo (docs/design/flex-algo.md, "The
      # fault catalog"): each on the extended link LSA's link, beside its
      # Adj-SID.
      [:asla_mask_length, :asla_mask_length, 'an extended link LSA whose ASLA sub-TLV has a SABM of 3 octets',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c, subs: asla([te_metric(10)], sabm: "\x10\0\0"))] }],
      [:asla_attribute_twice, :asla_attribute_twice, 'an extended link LSA with the TE metric in two ASLA sub-TLVs for X',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c, subs: asla([te_metric(10)]) + asla([te_metric(20)]))] }],
      [:link_attribute_outside_asla, :link_attribute_outside_asla,
       'an extended link LSA with a TE metric directly under its Extended Link TLV',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c, subs: te_metric(10))] }],
      [:admin_group_mismatch, :admin_group_mismatch,
       'an extended link LSA whose ASLA for X has Admin Group 1 and an EAG of group 2',
       ->(c) { [10, opaque_id(EXT_LINK, 1), Fault.extended_link(c, subs: asla([tlv(19, [2].pack('N')), tlv(20, [4].pack('N'))]))] }],
      # The FAD (RFC 9350 sections 5.2, 7): a correct Router Information
      # LSA, listing algorithm 128, with one FAD TLV more.
      [:fad_algorithm_range, :fad_algorithm_range, 'a Router Information LSA with a FAD for algorithm 127',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, algorithms: [[0, 128]], more: fad(127))] }],
      [:fad_twice, :fad_twice, 'a Router Information LSA with two FADs for algorithm 128, of priorities 200 and 100',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, algorithms: [[0, 128]], more: fad(128) + fad(128, priority: 100))] }],
      [:fad_subtlv_twice, :fad_subtlv_twice, 'a Router Information LSA whose FAD has two Exclude Admin Group sub-TLVs',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, algorithms: [[0, 128]], more: fad(128, subs: (tlv(1, [2].pack('N')) * 2)))] }],
      [:fad_length, :fad_length, 'a Router Information LSA whose FAD has an Exclude SRLG sub-TLV of 6 octets',
       ->(c) { [10, opaque_id(RI, 0), Fault.router_information(c, algorithms: [[0, 128]], more: fad(128, subs: tlv(5, [10, 1].pack('Nn'))))] }],
      # The FAPM (RFC 9350 section 9): on the extended prefix LSA's prefix,
      # beside its Prefix-SID, as an inter-area route but for the last.
      [:fapm_algorithm_range, :fapm_algorithm_range, 'an extended prefix LSA with a FAPM for algorithm 0',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, route_type: 3, subs: fapm(0, 10))] }],
      [:fapm_twice, :fapm_twice, 'an extended prefix LSA with two FAPMs for algorithm 128',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, route_type: 3, subs: fapm(128, 10) + fapm(128, 20))] }],
      [:fapm_intra_area, :fapm_intra_area, 'an extended prefix LSA with a FAPM on its intra-area /32',
       ->(c) { [10, opaque_id(EXT_PREFIX, 1), Fault.extended_prefix(c, subs: fapm(128, 10))] }]
    ].freeze

    V_FLAG = Validation::V_FLAG
    L_FLAG = Validation::L_FLAG
    N_FLAG = 0x40 # RFC 7684 section 2.1

    module_function

    def opaque_id(type, id) = Core::Addr.to_s((type << 24) | id)

    def catalog
      CATALOG.map do |name, finding, description, build|
        rule = Validation.rule(finding)
        { name: name, finding: finding, description: description, group: rule.group,
          expect: rule.actions.fetch(:rfc), rfc: rule.clause, build: build }
      end
    end

    def names = CATALOG.map(&:first)

    def entry(name)
      catalog.find { _1[:name] == name.to_sym } or
        raise ArgumentError, "unknown fault #{name.inspect}; the faults are #{names.join(', ')}"
    end

    # A correct router's values, the ones an entry does not change.
    def context(router_id: '10.255.0.9', index: 9, srgb: [16_000, 8_000], srlb: [15_000, 1_000], seq: 0x8000_0001)
      { router_id: router_id, index: index, srgb: srgb, srlb: srlb, seq: seq }
    end

    # The entry as a Core::Lsa.
    def lsa(name, **ctx)
      c = context(**ctx)
      type, ls_id, body = entry(name)[:build].call(c)
      Core::Lsa.build(type: type, ls_id: ls_id, advr: c[:router_id], seq: c[:seq], body: body, options: 0x42)
    end

    # The octets it travels in.
    def wire(name, **) = lsa(name, **).bytes

    # ---- TLVs (RFC 7770 section 2.3, RFC 7684 section 2): padded to 4 octets

    def tlv(type, value)
      value = value.b
      [type, Core::Tlv.computed('TLV length', value.bytesize, 0xffff)].pack('nn') + value + ("\0" * (-value.bytesize % 4))
    end

    def three(n) = [n].pack('N').byteslice(1, 3)

    # RFC 8665 section 2.1: a 3-octet label.
    def sid_label(label) = tlv(1, three(label))

    # RFC 8665 sections 3.2 (type 9) and 3.3 (type 14).
    def range(type, (first, size), subs: 1) = tlv(type, three(size) + "\0" + (sid_label(first) * subs))

    # A Router Information body: capabilities (RFC 7770 section 2.4),
    # then each SR-Algorithm TLV (8665 section 3.1), the SRGB and the
    # SRLB. A correct one with no options.
    # +more+, octets of TLVs, goes last.
    def router_information(c, algorithms: [[0]], srgb: c[:srgb], srlb: c[:srlb], srgb_subs: 1, more: '')
      tlv(1, [0].pack('N')) + algorithms.map { tlv(8, _1.pack('C*')) }.join + range(9, srgb, subs: srgb_subs) +
        range(14, srlb) + more.b
    end

    # A FAD TLV (RFC 9350 section 5.2): the IGP metric, calculation type
    # 0, then +subs+.
    def fad(algorithm, priority: 200, subs: '') = tlv(16, [algorithm, 0, 0, priority].pack('C4') + subs.b)

    # A FAPM (RFC 9350 section 9): no flags.
    def fapm(algorithm, metric) = tlv(3, [algorithm, 0, 0, metric].pack('CCnN'))

    # An extended prefix body (RFC 7684 section 2.1): the router ID's /32,
    # intra-area by default, N set, with a Prefix-SID (RFC 8665 section 5)
    # of +flags+, then +subs+. +overrun+ octets more in the sub-TLV's
    # length than it has.
    def extended_prefix(c, flags: 0, overrun: 0, sids: 1, route_type: 1, subs: '')
      sid = flags.anybits?(V_FLAG) && flags.anybits?(L_FLAG) ? three(c[:index]) : [c[:index]].pack('N')
      value = [flags, 0, 0, 0].pack('C4') + sid
      sub = ([2, value.bytesize + overrun].pack('nn') + value) * sids
      tlv(1, [route_type, 32, 0, N_FLAG].pack('C4') + [Core::Addr.to_i(c[:router_id])].pack('N') + sub + subs.b)
    end

    # An extended link body (RFC 7684 section 3.1): a point-to-point link
    # to +link_id+, with an Adj-SID (RFC 8665 section 6.1), V and L set,
    # a label from the SRLB, then +subs+.
    def extended_link(c, link_id: '10.255.0.7', data: '10.0.0.1', flags: 0x60, subs: '')
      adj = tlv(2, [flags, 0, 0, 0].pack('C4') + three(c[:srlb][0]))
      tlv(1, [1, 0, 0, 0].pack('C4') + [Core::Addr.to_i(link_id), Core::Addr.to_i(data)].pack('NN') + adj + subs.b)
    end

    # An ASLA sub-TLV (RFC 9492 section 5): the SABM, X alone by default
    # (RFC 9350 section 12, bit 3), no UDABM, then +attributes+.
    def asla(attributes, sabm: "\x10\0\0\0")
      sabm = sabm.b
      tlv(10, [Core::Tlv.computed('SABM length', sabm.bytesize, 0xff), 0, 0].pack('CCn') + sabm + attributes.join.b)
    end

    # TE Metric (RFC 3630 section 2.5.5; RFC 9492 section 6.4).
    def te_metric(metric) = tlv(22, [metric].pack('N'))
  end
end

require_relative 'fault/ti_lfa'
require_relative 'fault/flex_algo'
require_relative 'fault/behaviours'
require_relative 'fault/ti_lfa_packets'
require_relative 'fault/ti_lfa_areas'
