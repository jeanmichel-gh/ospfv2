# frozen_string_literal: true

require_relative 'addr'
require_relative 'link_attributes'

module OSPFv2
  # What ospfd finds wrong in what it receives, each with the RFC text
  # that says so and what the RFC asks for (docs/design/sr-ospf.md, step
  # 0; routescope docs/design/protocol-conventions.md, item 3).
  #
  # Validation decides nothing. It names a finding and the action each
  # receive policy takes; the caller acts. Building never validates: the
  # fault catalog (OSPFv2::Fault) makes wrong values on purpose.
  #
  # The policies:
  #   :rfc      what the RFC asks for, the default.
  #   :strict   refuses more: a router or an LSA rather than one TLV.
  #   :lenient  uses what it can. Where using a value is impossible, it
  #             does what :rfc does, and the rule says why.
  #
  # The actions:
  #   :drop_lsa      the LSA is discarded and not acknowledged.
  #   :seq_mismatch  the DD exchange starts again (RFC 2328 10.8).
  #   :ignore_lsa    the LSA is left out of SR; it is still held.
  #   :ignore_tlv    that TLV is left out.
  #   :ignore_sid    that SID is left out.
  #   :ignore_range  that SID/Label Range or SRLB is left out.
  #   :ignore_router the router is left out of SR.
  #   :use_first     the first of several is used, the rest ignored.
  #   :use           the value is used as it is.
  #   :ignore_subtlv    that ASLA sub-TLV, or that link attribute, is not read.
  #   :ignore_attribute that attribute is not used for flex-algo, from any sub-TLV.
  #   :use_ag           the Admin Group gives groups 0 to 31, the EAG the rest.
  #   :ignore_fad    that FAD TLV is left out of selection.
  #   :ignore_fads   every FAD in that router's LSA is left out of selection.
  #   :ignore_fapm   that FAPM is not read.
  #   :stop_participating  ospfd takes no part in that algorithm in that area.
  module Validation
    POLICIES = %i[rfc strict lenient].freeze
    # :rfc2328 rules are the receive path's checks on packets this spec
    # touches; :opaque, :sr and :flex_algo rules each have an entry in
    # OSPFv2::Fault. :labels rules are found by the label calculation
    # (Core::SrLabels), and :selection rules by flex-algo selection
    # (Core::FlexAlgo), across LSAs, so no one LSA of the catalog makes
    # them.
    GROUPS = %i[rfc2328 opaque sr labels flex_algo selection].freeze

    Rule = Struct.new(:name, :group, :clause, :description, :actions, keyword_init: true)

    Finding = Struct.new(:name, :group, :clause, :subject, :detail) do
      def to_s = "#{subject}: #{detail} (#{clause})"

      def to_hash = { name: name.to_s, group: group.to_s, clause: clause, subject: subject, detail: detail }
    end

    # The same action under every policy.
    def self.always(action) = POLICIES.to_h { [_1, action] }

    RULES = [
      # ---- RFC 2328, the drops in receive_update and accept_dd
      # Nothing can be stored where the area has no database for it, so
      # every policy drops.
      Rule.new(name: :as_external_in_stub, group: :rfc2328,
               clause: 'RFC 2328 section 13 (3): "if this is an AS-external-LSA (LS type = 5), and the area has been ' \
                       'configured as a stub area, discard the LSA"',
               description: 'an AS-external LSA received in a stub area or an NSSA',
               actions: always(:drop_lsa)),
      Rule.new(name: :as_external_over_virtual_link, group: :rfc2328,
               clause: 'RFC 2328 section 15: "AS-external-LSAs are NEVER flooded over virtual adjacencies"',
               description: 'an AS-external LSA received over a virtual link',
               actions: always(:drop_lsa)),
      Rule.new(name: :nssa_outside_nssa, group: :rfc2328,
               clause: 'RFC 3101 section 2.3: "Type-7 LSAs are only flooded within the originating NSSA"',
               description: 'a type 7 LSA received outside an NSSA',
               actions: always(:drop_lsa)),
      Rule.new(name: :unsupported_lsa_type, group: :rfc2328,
               clause: 'RFC 2328 section 13 (2): "If the LS type is unknown, discard the LSA"',
               description: 'an LSA of a type ospfd has no database for',
               actions: always(:drop_lsa)),
      Rule.new(name: :dd_unsupported_type, group: :rfc2328,
               clause: 'RFC 2328 section 10.6: "If the LS type is unknown ... generate the neighbor event ' \
                       'SeqNumberMismatch"',
               description: 'a DD that offers an LSA of a type ospfd has no database for',
               actions: always(:seq_mismatch)),
      Rule.new(name: :dd_as_external_in_stub, group: :rfc2328,
               clause: 'RFC 2328 section 10.6: "if this is an AS-external-LSA (LS type = 5) and the neighbor is ' \
                       'associated with a stub area, generate the neighbor event SeqNumberMismatch"',
               description: 'a DD that offers an AS-external LSA in a stub area or an NSSA',
               actions: always(:seq_mismatch)),
      Rule.new(name: :dd_nssa_outside_nssa, group: :rfc2328,
               clause: 'RFC 3101 section 2.3: "Type-7 LSAs are only flooded within the originating NSSA"',
               description: 'a DD that offers a type 7 LSA outside an NSSA',
               actions: always(:seq_mismatch)),

      # A DD carries headers, not an LSA, so this one has no catalog entry;
      # its text is RFC 5250's.
      Rule.new(name: :dd_opaque_as_in_stub, group: :rfc2328,
               clause: 'RFC 5250 section 3: "if a type-11 Opaque LSA is received in a stub area or NSSA from a ' \
                       'neighboring router within the stub area or NSSA, the LSA is rejected"',
               description: 'a DD that offers a type 11 opaque LSA in a stub area or an NSSA',
               actions: always(:seq_mismatch)),

      # ---- Opaque LSAs (RFC 5250)
      Rule.new(name: :opaque_as_in_stub, group: :opaque,
               clause: 'RFC 5250 section 3.1: "A type-11 Opaque LSA that is received on an interface associated ' \
                       'with a stub area or NSSA MUST be discarded and not acknowledged"',
               description: 'a type 11 opaque LSA received in a stub area or an NSSA',
               actions: always(:drop_lsa)),

      # ---- The extended LSAs (RFC 7684)
      Rule.new(name: :prefix_tlv_twice, group: :opaque,
               clause: 'RFC 7684 section 2.1: "If this TLV is advertised multiple times for the same prefix in the ' \
                       'same OSPFv2 Extended Prefix Opaque LSA, only the first instance of the TLV is used"',
               description: 'an extended prefix LSA with two Extended Prefix TLVs for one prefix',
               actions: { rfc: :use_first, strict: :ignore_lsa, lenient: :use_first }),
      Rule.new(name: :link_tlv_twice, group: :opaque,
               clause: 'RFC 7684 section 3.1: "Only one OSPFv2 Extended Link TLV SHALL be advertised in each OSPFv2 ' \
                       'Extended Link Opaque LSA"; with several, "only the first instance of the TLV is used"',
               description: 'an extended link LSA with two Extended Link TLVs',
               actions: { rfc: :use_first, strict: :ignore_lsa, lenient: :use_first }),

      # ---- SR (RFC 8665), on the RI and extended LSAs
      Rule.new(name: :sr_algorithm_twice, group: :sr,
               clause: 'RFC 8665 section 3.1: "When multiple SR-Algorithm TLVs are received from a given router, ' \
                       'the receiver MUST use the first occurrence of the TLV"',
               description: 'a Router Information LSA with two SR-Algorithm TLVs',
               actions: { rfc: :use_first, strict: :ignore_router, lenient: :use_first }),
      # A range of nothing holds no label, so lenient cannot use it.
      Rule.new(name: :sid_label_range_zero, group: :sr,
               clause: 'RFC 8665 section 3.2: the SID/Label Range size "MUST be greater than 0"',
               description: 'a SID/Label Range TLV with a range size of 0',
               actions: { rfc: :ignore_range, strict: :ignore_router, lenient: :ignore_range }),
      Rule.new(name: :srlb_range_zero, group: :sr,
               clause: 'RFC 8665 section 3.3: the SRLB range size "MUST be greater than 0"',
               description: 'an SR Local Block TLV with a range size of 0',
               actions: { rfc: :ignore_range, strict: :ignore_router, lenient: :ignore_range }),
      # Which first label to take cannot be told, so no policy uses it.
      Rule.new(name: :range_two_sid_labels, group: :sr,
               clause: 'RFC 8665 section 3.2: "If more than one SID/Label Sub-TLV is present, the SID/Label Range ' \
                       'TLV MUST be ignored"; section 3.3, the same for the SRLB TLV',
               description: 'a SID/Label Range or SRLB TLV with two SID/Label sub-TLVs',
               actions: always(:ignore_range)),
      # Which of index and label it is cannot be told, so lenient ignores it too.
      Rule.new(name: :prefix_sid_vl_invalid, group: :sr,
               clause: 'RFC 8665 section 5: "any SID Advertisement received with an invalid setting for V- and ' \
                       'L-Flags MUST be ignored"',
               description: 'a Prefix-SID with V set and L clear, or L set and V clear',
               actions: always(:ignore_sid)),
      # RFC 8665 section 6.1 gives the Adj-SID's SID "As described in
      # Section 5", so section 5's rule holds for it too.
      Rule.new(name: :adj_sid_vl_invalid, group: :sr,
               clause: 'RFC 8665 section 6.1: the SID "As described in Section 5"; section 5: "any SID ' \
                       'Advertisement received with an invalid setting for V- and L-Flags MUST be ignored"',
               description: 'an Adj-SID or LAN Adj-SID with V set and L clear, or L set and V clear',
               actions: always(:ignore_sid)),
      Rule.new(name: :prefix_sid_multiple, group: :sr,
               clause: 'RFC 8665 section 5: "If an OSPF router advertises multiple Prefix-SIDs for the same prefix, ' \
                       'topology, and algorithm, all of them MUST be ignored"',
               description: 'an Extended Prefix TLV with two Prefix-SIDs for one MT-ID and algorithm',
               actions: always(:ignore_sid)),

      # ---- The label calculation (Core::SrLabels)
      Rule.new(name: :prefix_sid_algorithm, group: :labels,
               clause: 'RFC 8665 section 5: a Prefix-SID "with an algorithm value that the remote node has not ' \
                       'advertised in the SR-Algorithm TLV (Section 3.1) MUST" be ignored',
               description: 'a Prefix-SID for an algorithm its router does not advertise',
               actions: always(:ignore_sid)),
      # Open question 2: drop both, as isisd does, or RFC 8660 2.5.1's
      # tie-breaking. Both are dropped until the owner decides.
      Rule.new(name: :prefix_sid_duplicate, group: :labels,
               clause: 'RFC 8660 section 2.5: "An implementation MUST NOT allow the MCCs belonging to the same router ' \
                       'to assign the same incoming label to more than one SR FEC"',
               description: 'one index on two prefixes',
               actions: always(:drop_both)),
      # ---- Link attributes for flex-algo (RFC 9492, RFC 7308), on the
      # extended link LSA (docs/design/flex-algo.md, "Validation on
      # receive"). Core::LinkAttributes acts on them.
      # The RFC gives no reading of other lengths, so no policy uses it.
      Rule.new(name: :asla_mask_length, group: :flex_algo,
               clause: 'RFC 9492 section 5: "If the SABM or UDABM Length is other than 0, 4, or 8, the ASLA ' \
                       'sub-TLV MUST be ignored by the receiver"',
               description: 'an ASLA sub-TLV with a SABM or UDABM length other than 0, 4 or 8',
               actions: always(:ignore_subtlv)),
      Rule.new(name: :asla_attribute_twice, group: :flex_algo,
               clause: 'RFC 9492 section 5: "If the same attribute is advertised in more than one ASLA sub-TLV ' \
                       'with the application listed in the Application Identifier Bit Masks, the application SHOULD ' \
                       'use the first instance of advertisement and ignore any subsequent advertisements of that ' \
                       'attribute"',
               description: 'one link attribute twice for one application, or twice with zero-length masks',
               actions: { rfc: :use_first, strict: :ignore_attribute, lenient: :use_first }),
      # Flex-algo reads ASLA only (RFC 9350 section 12), so no policy uses it.
      Rule.new(name: :link_attribute_outside_asla, group: :flex_algo,
               clause: 'RFC 9492 section 5: the link attributes it lists "MUST use the ASLA sub-TLV if advertised ' \
                       'in the OSPFv2 Extended Link TLV"',
               description: 'a link attribute sent directly under the Extended Link TLV, not in an ASLA sub-TLV',
               actions: always(:ignore_subtlv)),
      Rule.new(name: :admin_group_mismatch, group: :flex_algo,
               clause: 'RFC 7308 section 2.3.1: "the first 32 bits of the EAG MUST be identical to the advertised ' \
                       'AG"; the receiver uses the AG for bits 0-31 and "SHOULD report this mismatch to the operator"',
               description: 'an Admin Group and an Extended Admin Group that differ in groups 0 to 31',
               actions: { rfc: :use_ag, strict: :ignore_attribute, lenient: :use_ag }),

      # ---- The FAD (RFC 9350 sections 5.2, 5.3, 7), on the RI LSA
      # (docs/design/flex-algo.md, "Validation on receive"). Selection
      # acts on them (step 4).
      # Algorithms below 128 are not flexible, so lenient cannot use it.
      Rule.new(name: :fad_algorithm_range, group: :flex_algo,
               clause: 'RFC 9350 section 5.3: "The value of the Flex-Algorithm MUST be between 128 and 255 ' \
                       'inclusive. If it is not, the FAD TLV MUST be ignored"',
               description: 'a FAD TLV for an algorithm outside 128 to 255',
               actions: always(:ignore_fad)),
      Rule.new(name: :fad_twice, group: :flex_algo,
               clause: 'RFC 9350 section 5.2: "When multiple OSPF FAD TLVs, for the same Flexible Algorithm, are ' \
                       'received from a given router, the receiver MUST use the first occurrence of the TLV in the ' \
                       'RI LSA"',
               description: 'a Router Information LSA with two FAD TLVs for one algorithm',
               actions: { rfc: :use_first, strict: :ignore_fads, lenient: :use_first }),
      # Which of the two to read cannot be told, so lenient ignores it too.
      Rule.new(name: :fad_subtlv_twice, group: :flex_algo,
               clause: 'RFC 9350 section 7.1: "The OSPF FAEAG sub-TLV MUST NOT appear more than once in an OSPF ' \
                       'FAD TLV. If it appears more than once, the OSPF FAD TLV MUST be ignored by the receiver"; ' \
                       'sections 7.2 to 7.5, the same for the others',
               description: 'a FAD TLV with one of its sub-TLVs 1 to 5 twice',
               actions: always(:ignore_fad)),
      # The MUST is the sender's alone; ospfd ignores the FAD and says so,
      # as isisd does (isis decision 6). Lenient reads the whole words.
      Rule.new(name: :fad_length, group: :flex_algo,
               clause: 'RFC 9350 section 7.1: its Length "MUST be a multiple of 4 octets"; sections 7.2 to 7.5, ' \
                       'the same for the others',
               description: 'a FAD sub-TLV whose length is not a multiple of 4',
               actions: { rfc: :ignore_fad, strict: :ignore_fad, lenient: :use }),

      # ---- Flex-algo selection (Core::FlexAlgo), on the winning FAD alone
      # Nothing can be computed with what ospfd does not support.
      Rule.new(name: :fad_unsupported, group: :selection,
               clause: 'RFC 9350 section 5.3: "If a node is configured to participate in a particular Flexible ' \
                       'Algorithm, but there is no valid Flex-Algorithm Definition available for it or the selected ' \
                       'Flex-Algorithm Definition includes calculation-type, metric-type, constraint, flag, or sub-TLV ' \
                       'that is not supported by the node, it MUST stop participating in such Flexible Algorithm"',
               description: 'a winning FAD with a calculation type, metric type, flag or sub-TLV ospfd does not support',
               actions: always(:stop_participating)),

      # ---- The FAPM (RFC 9350 sections 9, 13.1), on the extended prefix LSA
      # No flex-algo has the number, so lenient cannot use it.
      Rule.new(name: :fapm_algorithm_range, group: :flex_algo,
               clause: 'RFC 9350 section 9: the FAPM\'s Flex-Algorithm is a "single octet value between 128 and 255 ' \
                       'inclusive"',
               description: 'a FAPM for an algorithm outside 128 to 255',
               actions: always(:ignore_fapm)),
      Rule.new(name: :fapm_twice, group: :flex_algo,
               clause: 'RFC 9350 section 9: "If it appears more than once with the same Flex-Algorithm value, the ' \
                       'first instance MUST be used and any subsequent instances MUST be ignored"',
               description: 'an Extended Prefix TLV with two FAPMs for one algorithm',
               actions: { rfc: :use_first, strict: :ignore_lsa, lenient: :use_first }),
      # The RFC says it is ignored in the calculation, so no policy uses it.
      Rule.new(name: :fapm_intra_area, group: :flex_algo,
               clause: 'RFC 9350 section 13.1: "The FAPM MUST NOT be advertised with ... OSPFv2 intra-area ... routes. ' \
                       'If the FAPM is advertised for these route-types, it MUST be ignored during the prefix ' \
                       'reachability calculation"',
               description: 'a FAPM on an intra-area prefix, route type 1 (RFC 7684 section 2.1)',
               actions: always(:ignore_fapm)),

      # The rest of the LSA cannot be read, so no policy uses it.
      Rule.new(name: :tlv_overrun, group: :sr,
               clause: 'RFC 8665 section 9: "if the length is invalid, the LSA in which it is advertised is ' \
                       'considered malformed and MUST be ignored"; RFC 7684 section 5: "Malformed LSAs MUST NOT be ' \
                       'stored in the Link State Database (LSDB), acknowledged, or reflooded"',
               description: 'a TLV or sub-TLV whose length runs past the TLV, or the LSA, that holds it',
               actions: always(:drop_lsa))
    ].to_h { [_1.name, _1] }.freeze

    OPAQUE_RI = 4
    OPAQUE_EXT_PREFIX = 7
    OPAQUE_EXT_LINK = 8

    module_function

    def rule(name)
      RULES.fetch(name.to_sym) { raise ArgumentError, "no rule #{name.inspect}; the rules are #{RULES.keys.join(', ')}" }
    end

    def policy(name)
      p = (name || :rfc).to_sym
      raise ArgumentError, "receive_policy is #{POLICIES.join(', ')}, not #{name}" unless POLICIES.include?(p)
      p
    end

    def finding(name, subject, detail)
      r = rule(name)
      Finding.new(r.name, r.group, r.clause, subject, detail)
    end

    def action(finding, policy) = rule(finding.name).actions.fetch(policy(policy))

    # ---- opaque LSA bodies

    # The findings in an opaque LSA's body (after its 20-octet header).
    # +opaque_type+ is the link state ID's first octet (RFC 5250 section
    # 3). Types other than RI, extended prefix and extended link give
    # none. It never raises: an overrun is a finding, and the walk stops.
    def opaque(opaque_type, body, subject)
      case opaque_type
      when OPAQUE_RI then router_information(body, subject)
      when OPAQUE_EXT_PREFIX
        found = extended(body, subject, 1, 8) { |sub| prefix_sid(sub, subject) }
        found + twice(body, subject, :prefix_tlv_twice) { |v| v.byteslice(1, 1) + v.byteslice(4, 4).to_s } +
          multiple_sids(body, subject) + fapms(body, subject)
      when OPAQUE_EXT_LINK
        found = extended(body, subject, 1, 12) { |sub| adj_sid(sub, subject) }
        found + twice(body, subject, :link_tlv_twice) { |_| :link } +
          (found.any? { _1.name == :tlv_overrun } ? [] : link_attributes(body, subject))
      else []
      end
    end

    # TLVs as [type, value] pairs, each padded to 4 octets (RFC 7770
    # section 2.3, RFC 7684 section 2). Returns [tlvs, overrun], where
    # overrun is the detail of a TLV past the end, or nil.
    def tlvs(octets)
      out = []
      at = 0
      while at < octets.bytesize
        return [out, "#{octets.bytesize - at} octets left, less than a TLV header"] if octets.bytesize - at < 4
        type, len = octets.byteslice(at, 4).unpack('nn')
        return [out, "TLV #{type} of length #{len} runs past its end, #{octets.bytesize - at - 4} octets left"] if at + 4 + len > octets.bytesize
        out << [type, octets.byteslice(at + 4, len)]
        at += 4 + ((len + 3) & ~3)
      end
      [out, nil]
    end

    def overrun(detail, subject) = [finding(:tlv_overrun, subject, detail)]

    # RFC 8665 section 3: SR-Algorithm (8), SID/Label Range (9) and SRLB (14).
    def router_information(body, subject)
      list, bad = tlvs(body)
      return overrun(bad, subject) if bad
      found = []
      algorithms = list.count { _1[0] == 8 }
      found << finding(:sr_algorithm_twice, subject, "#{algorithms} SR-Algorithm TLVs") if algorithms > 1
      list.each do |type, value|
        next unless [9, 14].include?(type)
        return overrun("TLV #{type} of length #{value.bytesize}, less than its 4-octet range", subject) if value.bytesize < 4
        subs, bad = tlvs(value.byteslice(4..))
        return overrun("in TLV #{type}: #{bad}", subject) if bad
        what = type == 9 ? 'SID/Label Range' : 'SRLB'
        size = ("\0".b + value.byteslice(0, 3)).unpack1('N')
        name = type == 9 ? :sid_label_range_zero : :srlb_range_zero
        found << finding(name, subject, "#{what} of size 0") if size.zero?
        labels = subs.count { _1[0] == 1 }
        found << finding(:range_two_sid_labels, subject, "#{what} with #{labels} SID/Label sub-TLVs") if labels > 1
      end
      bad = list.find { _1[0] == FAD && _1[1].bytesize < 4 }
      return overrun("TLV #{FAD} of length #{bad[1].bytesize}, less than its 4 fixed octets", subject) if bad
      fads = list.select { _1[0] == FAD }
      fads.each do |_, value|
        subs, bad = tlvs(value.byteslice(4..))
        return overrun("in TLV #{FAD}: #{bad}", subject) if bad
        found.concat(fad(value.getbyte(0), subs, "#{subject} flex-algo #{value.getbyte(0)}"))
      end
      fads.map { _1[1].getbyte(0) }.tally.each do |algo, n|
        found << finding(:fad_twice, "#{subject} flex-algo #{algo}", "#{n} FAD TLVs") if n > 1
      end
      found
    end

    # ---- the FAD (RFC 9350 sections 5.3, 7) and the FAPM (9, 13.1)

    FAD = 16
    # Section 7's sub-TLVs, the ones its once-only and length rules name.
    FAD_SUB_TLVS = (1..5)
    FLEX_ALGORITHMS = (128..255)
    FAPM = 3
    INTRA_AREA = 1 # RFC 7684 section 2.1's route type

    # One FAD's findings: its algorithm, and its sub-TLVs 1 to 5.
    def fad(algorithm, subs, where)
      found = []
      found << finding(:fad_algorithm_range, where, "algorithm #{algorithm}, outside 128 to 255") unless FLEX_ALGORITHMS.cover?(algorithm)
      known = subs.select { FAD_SUB_TLVS.cover?(_1[0]) }
      known.map(&:first).tally.each do |type, n|
        found << finding(:fad_subtlv_twice, where, "sub-TLV #{type} #{n} times") if n > 1
      end
      known.each do |type, v|
        found << finding(:fad_length, where, "sub-TLV #{type} of length #{v.bytesize}, not a multiple of 4") unless (v.bytesize % 4).zero?
      end
      found
    end

    # Each Extended Prefix TLV's FAPMs of 8 octets: those of another size
    # are not read, so they make no finding.
    def fapms(body, subject)
      list, bad = tlvs(body)
      return [] if bad
      list.flat_map do |type, value|
        next [] unless type == 1 && value.bytesize >= 8
        subs, bad = tlvs(value.byteslice(8..))
        next [] if bad
        where = "#{subject} prefix #{Core::Addr.to_s(value.byteslice(4, 4).unpack1('N'))}/#{value.getbyte(1)}"
        algos = subs.select { _1[0] == FAPM && _1[1].bytesize == 8 }.map { _1[1].getbyte(0) }
        found = algos.uniq.reject { FLEX_ALGORITHMS.cover?(_1) }.map do |a|
          finding(:fapm_algorithm_range, where, "FAPM for algorithm #{a}, outside 128 to 255")
        end
        algos.tally.each { |a, n| found << finding(:fapm_twice, where, "#{n} FAPMs for algorithm #{a}") if n > 1 }
        if value.getbyte(0) == INTRA_AREA
          algos.uniq.each { found << finding(:fapm_intra_area, where, "FAPM for algorithm #{_1} on an intra-area prefix") }
        end
        found
      end
    end

    # An extended prefix (RFC 7684 section 2.1) or link (3.1) LSA: TLV
    # +want+, +fixed+ octets, then sub-TLVs, each given to the block.
    def extended(body, subject, want, fixed)
      list, bad = tlvs(body)
      return overrun(bad, subject) if bad
      list.flat_map do |type, value|
        next [] unless type == want
        return overrun("TLV #{type} of length #{value.bytesize}, less than its #{fixed} fixed octets", subject) if value.bytesize < fixed
        subs, bad = tlvs(value.byteslice(fixed..))
        return overrun("in TLV #{type}: #{bad}", subject) if bad
        block_given? ? subs.flat_map { yield _1 } : []
      end
    end

    # The same TLV 1 twice in one extended LSA: the block gives what makes
    # two the same (a prefix and its length; any two links).
    def twice(body, subject, name)
      list, bad = tlvs(body)
      return [] if bad
      keys = list.select { _1[0] == 1 && _1[1].bytesize >= 8 }.map { yield _1[1] }
      dup = keys.tally.values.max.to_i
      return [] if dup < 2
      [finding(name, subject, "#{dup} #{name == :link_tlv_twice ? 'Extended Link TLVs' : 'Extended Prefix TLVs for one prefix'}")]
    end

    V_FLAG = 0x08
    L_FLAG = 0x04

    ADJ_V = 0x40
    ADJ_L = 0x20

    # RFC 8665 section 6.1 and 6.2: an Adj-SID's V and L, as a Prefix-SID's.
    def adj_sid((type, value), subject)
      return [] unless [2, 3].include?(type) && value.bytesize >= 1
      flags = value.getbyte(0)
      v = flags.anybits?(ADJ_V)
      l = flags.anybits?(ADJ_L)
      return [] if v == l
      what = type == 2 ? 'Adj-SID' : 'LAN Adj-SID'
      [finding(:adj_sid_vl_invalid, subject, "#{what} flags 0x#{flags.to_s(16).rjust(2, '0')}: #{v ? 'V' : 'L'} set, #{v ? 'L' : 'V'} clear")]
    end

    # Two Prefix-SIDs for one MT-ID and algorithm in one Extended Prefix
    # TLV (RFC 8665 section 5).
    def multiple_sids(body, subject)
      list, bad = tlvs(body)
      return [] if bad
      list.flat_map do |type, value|
        next [] unless type == 1 && value.bytesize >= 8
        subs, bad = tlvs(value.byteslice(8..))
        next [] if bad
        keys = subs.select { _1[0] == 2 && _1[1].bytesize >= 4 }.map { _1[1].byteslice(2, 2) }
        twice = keys.tally.select { |_, n| n > 1 }
        twice.map do |k, n|
          mt, algo = k.unpack('CC')
          finding(:prefix_sid_multiple, subject, "#{n} Prefix-SIDs for MT-ID #{mt}, algorithm #{algo}")
        end
      end
    end

    # ---- link attributes (RFC 9492 section 5, RFC 7308 section 2.3.1)

    XL = Core::ExtendedLink
    # The link attributes RFC 9492 section 5 lists, by their sub-TLV
    # numbers (section 14.1): 11 to 20, and 22.
    ASLA_ATTRIBUTES = ((11..20).to_a + [22]).freeze

    # The findings on each Extended Link TLV's link attributes.
    def link_attributes(body, subject)
      links = XL::Body.new(body).links
      links.flat_map do |link|
        where = "#{subject} link #{Core::Addr.to_s(link.link_id)} data #{Core::Addr.to_s(link.link_data)}"
        found = link.aslas.filter_map do |a|
          next unless a.short || !Core::LinkAttributes::MASK_LENGTHS.include?(a.sabm_length) ||
                      !Core::LinkAttributes::MASK_LENGTHS.include?(a.udabm_length)
          finding(:asla_mask_length, where, "ASLA with SABM length #{a.sabm_length}, UDABM length #{a.udabm_length}")
        end
        outside = link.subs.map(&:type).select { ASLA_ATTRIBUTES.include?(_1) }
        unless outside.empty?
          found << finding(:link_attribute_outside_asla, where, "sub-TLV #{outside.uniq.join(', ')} outside ASLA")
        end
        found + attribute_twice(link, where) + admin_groups(link, where)
      end
    rescue Core::Tlv::Error
      []
    end

    # One attribute twice for one application: each standard bit, each
    # user-defined bit, and the zero-length masks.
    def attribute_twice(link, where)
      seen = Hash.new { |h, k| h[k] = [] }
      Core::LinkAttributes.usable(link).each do |a|
        apps = a.applications + a.udabm_bits.map { "user-defined bit #{_1}" }
        apps = ['zero-length masks'] if Core::LinkAttributes.zero_length?(a)
        apps.each { |app| seen[app].concat(a.subs.map(&:type)) }
      end
      seen.flat_map do |app, types|
        types.tally.select { |_, n| n > 1 }.map do |type, n|
          finding(:asla_attribute_twice, where, "sub-TLV #{type} #{n} times for #{app}")
        end
      end
    end

    # The Admin Group and the EAG flex-algo reads, when both are there
    # and differ in groups 0 to 31.
    def admin_groups(link, where)
      ag = Core::LinkAttributes.candidates(link, XL::AdminGroup).first
      eag = Core::LinkAttributes.candidates(link, XL::ExtendedAdminGroup).first
      return [] unless ag && eag
      low = eag.groups.select { _1 < 32 }
      return [] if ag.groups == low
      show = ->(g) { g.empty? ? 'none' : g.join(', ') }
      [finding(:admin_group_mismatch, where,
               "Admin Group #{show.(ag.groups)}, EAG #{show.(low)} in 0 to 31; the Admin Group is used")]
    end

    # RFC 8665 section 5: V and L both clear (an index) or both set (a label).
    def prefix_sid((type, value), subject)
      return [] unless type == 2 && value.bytesize >= 1
      flags = value.getbyte(0)
      v = flags.anybits?(V_FLAG)
      l = flags.anybits?(L_FLAG)
      return [] if v == l
      [finding(:prefix_sid_vl_invalid, subject, "Prefix-SID flags 0x#{flags.to_s(16).rjust(2, '0')}: #{v ? 'V' : 'L'} set, #{v ? 'L' : 'V'} clear")]
    end
  end
end
