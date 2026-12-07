# frozen_string_literal: true

require_relative 'addr'
require_relative 'router_information'
require_relative 'validation'
require_relative 'spf'

module OSPFv2
  module Core
    # Flex-algo selection in one area (docs/design/flex-algo.md,
    # "Selection"; RFC 9350 sections 5.2 and 5.3): for each algorithm
    # ospfd is configured for, the winning FAD, and whether ospfd takes
    # part.
    #
    # 1. The FADs: each router's area-scoped RI LSAs, and its AS-scoped
    #    ones (type 11) when SPF reaches it. Ours come from the
    #    configuration. Of one router's FADs for N, section 5.2's order:
    #    area scope first, then the smallest opaque ID, then the first in
    #    the LSA. That one, or none if a finding ignores it.
    # 2. The winner: highest priority, then highest router ID (5.3).
    # 3. Supported or not: calculation type 0, metric type 0 to 2, no flag
    #    set (decision 5: no M before step 9), sub-TLVs 1 to 5. Else, or
    #    with no FAD, ospfd stops taking part, and says why.
    #
    # A router not configured for N ignores every FAD for N: N has no row.
    class FlexAlgo
      RI = RouterInformation
      AREA = 10
      AS = 11
      METRIC_TYPES = (0..2)
      SUB_TLVS = (1..5)

      # +config+: { N => { participate:, index:, definition: } }.
      # +lsas+: the RI LSAs to read, area-scoped and AS-scoped ones whose
      # originator is reachable. +me+: our router ID (Integer).
      def initialize(area:, config:, lsas:, me:, policy:)
        @area = area
        @config = config
        @lsas = lsas
        @me = me
        @policy = policy
      end

      # The winning FAD of each algorithm ospfd takes part in, after rows:
      # { N => RouterInformation::Fad }.
      attr_reader :definitions

      # { N => row }, a row as show.flex_algo gives it.
      def rows
        @definitions = {}
        fads, findings = received
        @config.sort.to_h do |n, c|
          row = { area: Addr.to_s(@area), algorithm: n, configured: true }
          unless c[:participate]
            next [n, row.merge(participating: false, reason: 'not configured to participate', findings: [])]
          end
          cands = fads.select { _1[:fad].algorithm == n }
          cands << { router_id: @me, self: true, scope: 'area', fad: self.class.fad(n, c[:definition]) } if c[:definition]
          cands = cands.sort_by { [-_1[:fad].priority, -_1[:router_id]] }
          winner = cands.first
          found = findings.select { _1[:subject].end_with?(" flex-algo #{n}") }
          why = winner ? unsupported(winner[:fad]) : 'no FAD'
          if winner && why
            found += [Validation.finding(:fad_unsupported, "#{Addr.to_s(winner[:router_id])} flex-algo #{n}", why).to_hash]
          end
          @definitions[n] = winner[:fad] if why.nil?
          [n, row.merge(participating: why.nil?, reason: why, winner: winner && winner_fields(winner),
                        candidates: cands.map { { router_id: Addr.to_s(_1[:router_id]), priority: _1[:fad].priority } },
                        findings: found)]
        end
      end

      # The FAD TLV ospfd sends for a configured definition (Config::Model):
      # calculation type 0, no flags sub-TLV, sub-TLVs in type order.
      def self.fad(n, d)
        subs = []
        subs << RI::FadExcludeAdminGroup.new(groups: d[:exclude_any]) unless d[:exclude_any].empty?
        subs << RI::FadIncludeAnyAdminGroup.new(groups: d[:include_any]) unless d[:include_any].empty?
        subs << RI::FadIncludeAllAdminGroup.new(groups: d[:include_all]) unless d[:include_all].empty?
        subs << RI::FadExcludeSrlg.new(srlgs: d[:exclude_srlg]) unless d[:exclude_srlg].empty?
        RI::Fad.new(algorithm: n, metric_type: d[:metric_type], calc_type: 0, priority: d[:priority], subs: subs)
      end

      # The calculation's view of +fad+ for algorithm +n+ (Spf::Algorithm):
      # its metric type and rules, the routers taking part (Integers), and
      # their links' attributes, { router ID => { link key => attributes } }.
      def self.algorithm(n, fad, participants:, attributes:)
        groups = ->(klass) { fad.sub(klass)&.groups || [] }
        Spf::Algorithm.new(number: n, metric_type: fad.metric_type, exclude_any: groups.(RI::FadExcludeAdminGroup),
                           include_any: groups.(RI::FadIncludeAnyAdminGroup),
                           include_all: groups.(RI::FadIncludeAllAdminGroup),
                           exclude_srlg: fad.sub(RI::FadExcludeSrlg)&.srlgs || [],
                           participants: participants, attributes: attributes)
      end

      private

      # Each router's one FAD per algorithm, and the findings on the FADs
      # of the LSAs read, as hashes.
      def received
        per = {}
        findings = []
        @lsas.each do |l|
          next if l.advr == @me
          rid = Addr.to_s(l.advr)
          f = Validation.opaque(RI::OPAQUE_TYPE, l.body, rid)
          lsa = l.instance_fields.slice(:ls_id, :advr).merge(type: l.type)
          findings.concat(f.select { _1.group == :flex_algo }.map { _1.to_hash.merge(lsa: lsa) })
          next if f.any? { _1.name == :tlv_overrun }
          next if f.any? { _1.name == :fad_twice && Validation.action(_1, @policy) == :ignore_fads }
          body = begin
            RI::Body.new(l.body)
          rescue Tlv::Error
            next
          end
          body.fads.reject(&:short).each_with_index do |fad, i|
            order = [l.type == AREA ? 0 : 1, l.ls_id & 0xff_ffff, i]
            key = [l.advr, fad.algorithm]
            next if per[key] && (per[key][:order] <=> order) <= 0
            per[key] = { router_id: l.advr, self: false, scope: l.type == AREA ? 'area' : 'as', fad: fad, order: order }
          end
        end
        usable = per.values.reject { ignored?(_1[:fad]) }
        [usable, findings]
      end

      # A FAD a finding ignores under the policy (RFC 9350 sections 5.3, 7).
      def ignored?(fad)
        subs = fad.subs.map { [_1.type, _1.encode.byteslice(4, _1.encode.unpack1('@2n'))] }
        Validation.fad(fad.algorithm, subs, '').any? { Validation.action(_1, @policy) == :ignore_fad }
      end

      # Why ospfd cannot use +fad+, or nil (section 5.3).
      def unsupported(fad)
        return "unsupported definition: calculation type #{fad.calc_type}" unless fad.calc_type.zero?
        return "unsupported definition: metric type #{fad.metric_type}" unless METRIC_TYPES.cover?(fad.metric_type)
        other = fad.subs.map(&:type).reject { SUB_TLVS.cover?(_1) }
        return "unsupported definition: sub-TLV #{other.first}" unless other.empty?
        bits = fad.sub(RI::FadFlags)&.bits || []
        return 'M flag' if bits.include?(0)
        return "unsupported definition: flag bit #{bits.first}" unless bits.empty?
        nil
      end

      def winner_fields(c)
        fad = c[:fad]
        groups = ->(klass) { fad.sub(klass)&.groups || [] }
        bits = fad.sub(RI::FadFlags)&.bits || []
        { router_id: Addr.to_s(c[:router_id]), self: c[:self], scope: c[:scope], priority: fad.priority,
          metric_type: fad.metric_name, calc_type: fad.calc_type, exclude_any: groups.(RI::FadExcludeAdminGroup),
          include_any: groups.(RI::FadIncludeAnyAdminGroup), include_all: groups.(RI::FadIncludeAllAdminGroup),
          exclude_srlg: fad.sub(RI::FadExcludeSrlg)&.srlgs || [],
          flags: bits.map { _1 < RI::FadFlags::FLAGS.size ? RI::FadFlags::FLAGS[_1] : "bit-#{_1}" } }
      end
    end
  end
end
