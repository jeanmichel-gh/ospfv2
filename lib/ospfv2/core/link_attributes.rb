# frozen_string_literal: true

require_relative 'extended'

module OSPFv2
  module Core
    # One link's attributes for flex-algo, from its Extended Link TLV
    # (docs/design/flex-algo.md, "Link attributes, read"). RFC 9492
    # section 5, for the X bit (RFC 9350 section 12):
    #
    # 1. ASLA sub-TLVs with a mask length other than 0, 4 or 8 are
    #    ignored ("the ASLA sub-TLV MUST be ignored by the receiver").
    # 2. For each attribute, the ASLA sub-TLVs whose SABM has X.
    # 3. Else those with both masks of length 0.
    # 4. Else none.
    #
    # Of several, the first ("the application SHOULD use the first
    # instance"). With an Admin Group and an Extended Admin Group, the AG
    # gives groups 0 to 31 and the EAG the rest (RFC 7308 section 2.3.1).
    # Attributes sent directly under the Extended Link TLV, outside ASLA,
    # are never read, nor are RFC 3630's TE LSAs (RFC 9492 section 12.1).
    #
    # Validation finds what is wrong; this reads. The caller says, through
    # +action+, what its receive policy does with a rule.
    module LinkAttributes
      XL = ExtendedLink
      MASK_LENGTHS = [0, 4, 8].freeze

      module_function

      # { affinity: [groups], te_metric:, delay: { min:, max:, average: }, srlg: [] },
      # those present. +action+ is called with a rule name and gives that
      # rule's action under the receive policy.
      def read(link, action: ->(_rule) {})
        pick = lambda do |klass|
          list = candidates(link, klass)
          next nil if list.empty?
          next nil if list.size > 1 && action.(:asla_attribute_twice) == :ignore_attribute
          list.first
        end
        out = {}
        affinity = affinity(pick.(XL::AdminGroup), pick.(XL::ExtendedAdminGroup), action)
        out[:affinity] = affinity if affinity
        te = pick.(XL::TeMetric)
        out[:te_metric] = te.metric if te
        delay = {}
        if (mm = pick.(XL::MinMaxLinkDelay))
          delay[:min] = mm.min
          delay[:max] = mm.max
        end
        if (d = pick.(XL::LinkDelay))
          delay[:average] = d.delay
        end
        out[:delay] = delay unless delay.empty?
        srlg = pick.(XL::Srlg)
        out[:srlg] = srlg.srlgs if srlg
        out
      end

      # The ASLA sub-TLVs of +link+ that can be read: masks of 0, 4 or 8
      # octets that fit in the sub-TLV.
      def usable(link)
        link.aslas.select { |a| a.short.nil? && MASK_LENGTHS.include?(a.sabm_length) && MASK_LENGTHS.include?(a.udabm_length) }
      end

      def zero_length?(asla) = asla.sabm_length.zero? && asla.udabm_length.zero?

      # The values of +klass+ flex-algo may use on +link+, in order: those
      # in ASLA sub-TLVs with X, else those with zero-length masks. A
      # value of the wrong size cannot be read and is left out.
      def candidates(link, klass)
        aslas = usable(link)
        [aslas.select(&:flex_algo?), aslas.select { zero_length?(_1) }].each do |list|
          found = list.flat_map { |a| a.subs.select { _1.instance_of?(klass) } }
          found.reject! { _1.respond_to?(:wrong_size?) && _1.wrong_size? }
          return found unless found.empty?
        end
        []
      end

      # The groups, or nil. RFC 7308 section 2.3.1: "a receiving node MUST
      # use the AG as the first 32 bits (0-31) of administrative color and
      # use the EAG for bits 32 and higher".
      def affinity(ag, eag, action)
        return nil unless ag || eag
        return (ag || eag).groups unless ag && eag
        low = eag.groups.select { _1 < 32 }
        return nil if ag.groups != low && action.(:admin_group_mismatch) == :ignore_attribute
        (ag.groups + eag.groups.reject { _1 < 32 }).sort
      end
    end
  end
end
