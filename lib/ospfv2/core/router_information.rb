# frozen_string_literal: true

require_relative 'tlv'
require_relative 'extended'

module OSPFv2
  module Core
    # The Router Information opaque LSA (RFC 7770): opaque type 4, its body
    # a list of TLVs. ospfd sends one per area, opaque ID 0, type 10, as
    # RFC 8665 section 3.1 requires area scope for SR's TLVs.
    #
    #   RouterInformation.new(tlvs: [Capabilities.new(bits: 0), SrAlgorithm.new(algorithms: [0])])
    #   RouterInformation.new({ tlvs: [{ type: 1, bits: 0 }] })
    #   RouterInformation.new(body_octets)
    #   RouterInformation.new(other)
    module RouterInformation
      OPAQUE_TYPE = 4

      # The SID/Label sub-TLV (RFC 8665 section 2.1): a 3-octet label, or
      # a 4-octet SID.
      class SidLabel < Tlv
        TYPE = 1
        attr_reader :sid

        def fields = { sid: @sid, octets: @octets }
        def label? = @octets == 3
        def to_s = label? ? "label #{@sid}" : "sid #{@sid}"

        private

        def set(f)
          @sid = Integer(f.fetch(:sid))
          @octets = Integer(f.fetch(:octets, 3))
        end

        def value = @octets == 3 ? Tlv.three(@sid) : [@sid].pack('N')

        def decode(v)
          @octets = v.bytesize
          @sid = @octets == 3 ? Tlv.from_three(v) : v.ljust(4, "\0").unpack1('N')
        end
      end

      SUB_TLVS = { 1 => SidLabel }.freeze

      # Router Informational Capabilities (RFC 7770 section 2.4): 32 bits.
      class Capabilities < Tlv
        TYPE = 1
        attr_reader :bits

        def fields = { bits: @bits }
        def to_s = format('capabilities 0x%08x', @bits)

        private

        def set(f) = @bits = Integer(f.fetch(:bits, 0))
        def value = [@bits].pack('N')
        def decode(v) = @bits = v.ljust(4, "\0").unpack1('N')
      end

      # SR-Algorithm (RFC 8665 section 3.1): one octet per algorithm.
      class SrAlgorithm < Tlv
        TYPE = 8
        attr_reader :algorithms

        def fields = { algorithms: @algorithms }
        def to_s = "algorithms #{@algorithms.join(' ')}"

        private

        def set(f) = @algorithms = Array(f.fetch(:algorithms)).map { Integer(_1) }
        def value = @algorithms.pack('C*')
        def decode(v) = @algorithms = v.unpack('C*')
      end

      # SID/Label Range (RFC 8665 section 3.2, type 9) and SR Local Block
      # (3.3, type 14): a 3-octet size, a reserved octet, then sub-TLVs,
      # the first SID/Label among them.
      class Range < Tlv
        attr_reader :size, :subs

        def first = @subs.find { _1.is_a?(SidLabel) }&.sid
        def sid_labels = @subs.count { _1.is_a?(SidLabel) }
        def fields = { size: @size, subs: @subs.map(&:to_hash) }
        def to_s = "#{name} #{first}#{"-#{first + @size - 1}" if first && @size.positive?} (size #{@size})"

        private

        def set(f)
          @size = Integer(f.fetch(:size))
          @subs = if f.key?(:subs) then f[:subs].map { _1.is_a?(Tlv) ? _1 : Tlv.from_hash(_1, SUB_TLVS) }
                  else [SidLabel.new(sid: Integer(f.fetch(:first)))]
                  end
        end

        def value = Tlv.three(@size) + "\0".b + @subs.map(&:encode).join

        def decode(v)
          raise Error, "#{name} of #{v.bytesize} octets, less than 4" if v.bytesize < 4
          @size = Tlv.from_three(v.byteslice(0, 3))
          @subs = Tlv.list(v.byteslice(4..), SUB_TLVS)
        end
      end

      class SidLabelRange < Range
        TYPE = 9
        def name = 'srgb'
      end

      class Srlb < Range
        TYPE = 14
        def name = 'srlb'
      end

      # ---- the Flexible Algorithm Definition (RFC 9350 sections 5.2, 7)

      # The three admin group rules of a FAD (RFC 9350 sections 7.1 to
      # 7.3): each an Extended Admin Group (RFC 7308), its groups numbered
      # as ExtendedLink::Groups numbers them. Octets past the last whole
      # word are kept as +rest+ (Validation's fad_length).
      class FadExcludeAdminGroup < ExtendedLink::ExtendedAdminGroup
        TYPE = 1
        NAME = 'exclude-admin-group'
      end

      class FadIncludeAnyAdminGroup < ExtendedLink::ExtendedAdminGroup
        TYPE = 2
        NAME = 'include-any-admin-group'
      end

      class FadIncludeAllAdminGroup < ExtendedLink::ExtendedAdminGroup
        TYPE = 3
        NAME = 'include-all-admin-group'
      end

      # The FAD Flags sub-TLV (RFC 9350 section 7.4): flags numbered from
      # bit 0, the most significant bit of the first octet. Bit 0 is M.
      # "Bits that are not transmitted MUST be treated as if they are set
      # to 0 on receipt." The octets are kept as they came, of any length.
      class FadFlags < Tlv
        TYPE = 4
        NAME = 'flex-algo-definition-flags'
        FLAGS = %w[M].freeze

        def name = NAME

        # Every bit set, by number.
        def bits = (0...(@octets.bytesize * 8)).select { |n| @octets.getbyte(n / 8).anybits?(0x80 >> (n % 8)) }
        def m? = bits.include?(0)

        # { flags: ["M"], bits: [other bits], length: when not the fewest whole words }
        def fields
          h = { flags: bits.select { _1 < FLAGS.size }.map { FLAGS[_1] } }
          other = bits.reject { _1 < FLAGS.size }
          h[:bits] = other unless other.empty?
          h[:length] = @octets.bytesize unless @octets.bytesize == minimal(bits)
          h
        end

        def to_s
          list = bits.map { _1 < FLAGS.size ? FLAGS[_1] : "bit #{_1}" }
          "flags #{list.empty? ? 'none' : list.join(' ')}"
        end

        private

        # Whole 4-octet words, one at least: the length "MUST be a multiple
        # of 4 octets" (7.4).
        def minimal(list) = list.empty? ? 4 : ((list.max / 32) + 1) * 4

        def set(f)
          list = Array(f[:flags]).map do |l|
            FLAGS.index(l.to_s.upcase) or raise ArgumentError, "no flag #{l.inspect}; the flags are #{FLAGS.join}"
          end + Array(f[:bits]).map { Integer(_1) }
          length = Integer(f.fetch(:length) { minimal(list) })
          out = Array.new(length, 0)
          list.each do |n|
            raise ArgumentError, "bit #{n} does not fit in #{length} octets" if n.negative? || n / 8 >= length
            out[n / 8] |= 0x80 >> (n % 8)
          end
          @octets = out.pack('C*')
        end

        def value = @octets
        def decode(v) = @octets = v
      end

      # The FAD Exclude SRLG sub-TLV (RFC 9350 section 7.5): 32-bit SRLG
      # values (RFC 4203).
      class FadExcludeSrlg < ExtendedLink::Srlg
        TYPE = 5
        NAME = 'exclude-srlg'
      end

      # Section 18.4.8's registry.
      FAD_SUB_TLVS = [FadExcludeAdminGroup, FadIncludeAnyAdminGroup, FadIncludeAllAdminGroup, FadFlags, FadExcludeSrlg]
                     .to_h { [_1::TYPE, _1] }.freeze

      # The Flexible Algorithm Definition TLV (RFC 9350 section 5.2): type
      # 16, a top-level TLV of the RI LSA.
      #
      #   | Flex-Algorithm | Metric-Type | Calc-Type | Priority |  sub-TLVs
      #
      # Metric types (section 5.2): 0 the IGP metric, 1 the minimum
      # unidirectional link delay, 2 the TE metric. The metric type is
      # given by name or number, and read back by name when it has one, as
      # isisd's FAD. A value shorter than the four fixed octets is kept
      # whole as +short+. Building never validates: an algorithm outside
      # 128 to 255 is kept.
      class Fad < Tlv
        TYPE = 16
        NAME = 'flex-algo-definition'
        METRIC_TYPES = { 0 => 'igp', 1 => 'delay', 2 => 'te' }.freeze
        attr_reader :algorithm, :metric_type, :calc_type, :priority, :subs, :short

        def name = NAME
        def metric_name = METRIC_TYPES.fetch(@metric_type, @metric_type)

        # The first sub-TLV of +klass+, or nil.
        def sub(klass) = @subs.find { _1.instance_of?(klass) }

        # M (section 7.4); no flags sub-TLV, every bit 0.
        def m? = sub(FadFlags)&.m? || false

        def fields
          return { short: @short.unpack1('H*') } if @short
          { algorithm: @algorithm, metric_type: metric_name, calc_type: @calc_type, priority: @priority }
            .merge(@subs.empty? ? {} : { subs: @subs.map(&:to_hash) })
        end

        def to_s
          return "fad, #{@short.bytesize} octets" if @short
          (["fad #{@algorithm} metric #{metric_name} calc #{@calc_type} priority #{@priority}"] +
            @subs.map { "  #{_1}" }).join("\n")
        end

        private

        def set(f)
          if f.key?(:short)
            @short = [f[:short]].pack('H*')
            return @subs = []
          end
          @algorithm = Integer(f.fetch(:algorithm))
          m = f.fetch(:metric_type, 0)
          @metric_type = METRIC_TYPES.key(m.to_s) || Integer(m)
          @calc_type = Integer(f.fetch(:calc_type, 0))
          @priority = Integer(f.fetch(:priority, 0))
          @subs = Array(f[:subs]).map { _1.is_a?(Tlv) ? _1 : Tlv.from_hash(_1, FAD_SUB_TLVS) }
        end

        def value = @short || ([@algorithm, @metric_type, @calc_type, @priority].pack('C4') + @subs.map(&:encode).join)

        def decode(v)
          if v.bytesize < 4
            @short = v
            return @subs = []
          end
          @algorithm, @metric_type, @calc_type, @priority = v.unpack('C4')
          @subs = Tlv.list(v.byteslice(4..), FAD_SUB_TLVS)
        end
      end

      # A registry, not a case, so new TLVs join.
      TLVS = { 1 => Capabilities, 8 => SrAlgorithm, 9 => SidLabelRange, 14 => Srlb, Fad::TYPE => Fad }.freeze

      # The LSA's body: its TLVs, unknown ones kept.
      class Body < Tlv::Body
        TLVS = RouterInformation::TLVS

        def capabilities = @tlvs.find { _1.is_a?(Capabilities) }&.bits

        # RFC 8665 section 3.1: the first SR-Algorithm TLV; nil without one,
        # and the router is then "not being Segment Routing capable".
        def algorithms = @tlvs.find { _1.is_a?(SrAlgorithm) }&.algorithms

        def ranges(klass) = @tlvs.grep(klass)

        # Every FAD TLV, in the LSA's order (RFC 9350 section 5.2).
        def fads = @tlvs.grep(Fad)
      end

      module_function

      # The body ospfd sends: no capability bits (it has none of graceful
      # restart, stub router or TE), then SR's TLVs when given, then its
      # FADs (RFC 9350 section 5.2).
      #   srgb, srlb: [[first label, size], ...]; fads: [Fad]
      def build(algorithms: nil, srgb: [], srlb: [], fads: [])
        tlvs = [Capabilities.new(bits: 0)]
        tlvs << SrAlgorithm.new(algorithms: algorithms) if algorithms
        tlvs += srgb.map { |first, size| SidLabelRange.new(first: first, size: size) }
        tlvs += srlb.map { |first, size| Srlb.new(first: first, size: size) }
        Body.new(tlvs: tlvs + fads)
      end
    end
  end
end
