# frozen_string_literal: true

require_relative 'tlv'
require_relative 'addr'

module OSPFv2
  module Core
    # A SID sub-TLV's SID (RFC 8665 sections 5, 6.1, 6.2): a 3-octet label
    # when the V flag is set, else a 4-octet index. A parsed one keeps the
    # size it came in; +octets+ overrides it, for a SID wrong on purpose.
    module SidField
      attr_reader :flags, :mt_id, :sid

      def label? = @flags.anybits?(self.class::V)

      private

      def sid_octets = @octets || (label? ? 3 : 4)

      def encode_sid = sid_octets == 3 ? Tlv.three(@sid) : [@sid].pack('N')

      def decode_sid(v)
        @octets = v.bytesize
        @sid = @octets == 3 ? Tlv.from_three(v) : v.byteslice(0, 4).ljust(4, "\0").unpack1('N')
      end

      def set_sid(f)
        @flags = Integer(f.fetch(:flags, 0))
        @mt_id = Integer(f.fetch(:mt_id, 0))
        @sid = Integer(f.fetch(:sid))
        @octets = f[:octets] && Integer(f[:octets])
      end

      # +octets+ only when it is not what the V flag says.
      def sid_fields
        f = { flags: @flags, mt_id: @mt_id, sid: @sid }
        @octets && @octets != (label? ? 3 : 4) ? f.merge(octets: @octets) : f
      end
    end

    # The extended prefix opaque LSA (RFC 7684 section 2): opaque type 7.
    module ExtendedPrefix
      OPAQUE_TYPE = 7
      A_FLAG = 0x80
      N_FLAG = 0x40

      # Prefix-SID (RFC 8665 section 5): flags (NP 0x40, M 0x20, E 0x10,
      # V 0x08, L 0x04), reserved, MT-ID, algorithm, the SID.
      class PrefixSid < Tlv
        include SidField
        TYPE = 2
        NP = 0x40
        M = 0x20
        E = 0x10
        V = 0x08
        L = 0x04
        attr_reader :algorithm

        def fields = sid_fields.merge(algorithm: @algorithm)
        def to_s = "prefix-sid #{label? ? 'label' : 'index'} #{@sid} algorithm #{@algorithm} flags 0x#{@flags.to_s(16)}"

        private

        def set(f)
          set_sid(f)
          @algorithm = Integer(f.fetch(:algorithm, 0))
        end

        def value = [@flags, 0, @mt_id, @algorithm].pack('C4') + encode_sid

        def decode(v)
          raise Error, "Prefix-SID of #{v.bytesize} octets" if v.bytesize < 5
          @flags, _, @mt_id, @algorithm = v.unpack('C4')
          decode_sid(v.byteslice(4..))
        end
      end

      # The Flexible Algorithm Prefix Metric (RFC 9350 section 9): the
      # algorithm, flags (E, bit 0: a type 2 external metric), 2 reserved
      # octets, a 4-octet metric. Length 8. Reserved bits are kept as
      # they came, in +flags+ and +reserved+.
      class Fapm < Tlv::Fixed
        TYPE = 3
        NAME = 'fapm'
        SIZE = 8
        E = 0x80
        attr_reader :algorithm, :flags, :metric

        def e? = @flags.anybits?(E)

        private

        def attribute_fields
          h = { algorithm: @algorithm, flags: @flags, metric: @metric }
          @reserved.zero? ? h : h.merge(reserved: @reserved)
        end

        def attribute_s = "fapm algorithm #{@algorithm} metric #{@metric}#{e? ? ' E' : ''}"

        def set_attribute(f)
          @algorithm = Integer(f.fetch(:algorithm))
          @flags = Integer(f.fetch(:flags, 0))
          @metric = Integer(f.fetch(:metric))
          @reserved = Integer(f.fetch(:reserved, 0))
        end

        def attribute_value = [@algorithm, @flags, @reserved, @metric].pack('CCnN')
        def decode_attribute(v) = (@algorithm, @flags, @reserved, @metric = v.unpack('CCnN'))
      end

      SUB_TLVS = { 2 => PrefixSid, 3 => Fapm }.freeze

      # The Extended Prefix TLV (RFC 7684 section 2.1).
      class Prefix < Tlv
        TYPE = 1
        attr_reader :route_type, :prefix_len, :af, :flags, :prefix, :subs

        def prefix_s = "#{Addr.to_s(@prefix)}/#{@prefix_len}"
        def sids = @subs.grep(PrefixSid)
        def fapms = @subs.grep(Fapm)
        def fields = { route_type: @route_type, prefix: prefix_s, af: @af, flags: @flags, subs: @subs.map(&:to_hash) }
        def to_s = (["prefix #{prefix_s} route-type #{@route_type} flags 0x#{@flags.to_s(16)}"] + @subs.map(&:to_s)).join("\n")

        private

        def set(f)
          @route_type = Integer(f.fetch(:route_type, 1))
          ip, len = f.fetch(:prefix).to_s.split('/')
          @prefix = Addr.to_i(ip)
          @prefix_len = Integer(len || f.fetch(:prefix_len))
          @af = Integer(f.fetch(:af, 0))
          @flags = Integer(f.fetch(:flags, 0))
          @subs = Array(f[:subs]).map { _1.is_a?(Tlv) ? _1 : Tlv.from_hash(_1, SUB_TLVS) }
        end

        # The prefix in 4 octets: IPv4 (RFC 7684 section 2.1, AF 0).
        def value = [@route_type, @prefix_len, @af, @flags, @prefix].pack('C4N') + @subs.map(&:encode).join

        def decode(v)
          raise Error, "Extended Prefix TLV of #{v.bytesize} octets, less than 8" if v.bytesize < 8
          @route_type, @prefix_len, @af, @flags, @prefix = v.unpack('C4N')
          @subs = Tlv.list(v.byteslice(8..), SUB_TLVS)
        end
      end

      TLVS = { 1 => Prefix }.freeze

      class Body < Tlv::Body
        TLVS = ExtendedPrefix::TLVS

        def prefixes = @tlvs.grep(Prefix)
      end
    end

    # The extended link opaque LSA (RFC 7684 section 3): opaque type 8.
    module ExtendedLink
      OPAQUE_TYPE = 8

      # Adj-SID (RFC 8665 section 6.1): flags (B 0x80, V 0x40, L 0x20, G
      # 0x10, P 0x08), reserved, MT-ID, weight, the SID.
      class AdjSid < Tlv
        include SidField
        TYPE = 2
        B = 0x80
        V = 0x40
        L = 0x20
        G = 0x10
        P = 0x08
        attr_reader :weight

        def backup? = @flags.anybits?(B)
        def fields = sid_fields.merge(weight: @weight)
        def to_s = "adj-sid #{@sid} weight #{@weight} flags 0x#{@flags.to_s(16)}"

        private

        def set(f)
          set_sid(f)
          @weight = Integer(f.fetch(:weight, 0))
        end

        def value = [@flags, 0, @mt_id, @weight].pack('C4') + encode_sid

        def decode(v)
          raise Error, "Adj-SID of #{v.bytesize} octets" if v.bytesize < 5
          @flags, _, @mt_id, @weight = v.unpack('C4')
          decode_sid(v.byteslice(4..))
        end
      end

      # LAN Adj-SID (6.2): the neighbor's router ID before the SID.
      class LanAdjSid < AdjSid
        TYPE = 3
        attr_reader :neighbor

        def fields = super.merge(neighbor: Addr.to_s(@neighbor))
        def to_s = "lan-adj-sid #{@sid} neighbor #{Addr.to_s(@neighbor)} weight #{@weight} flags 0x#{@flags.to_s(16)}"

        private

        def set(f)
          super
          @neighbor = Addr.to_i(f.fetch(:neighbor))
        end

        def value = [@flags, 0, @mt_id, @weight, @neighbor].pack('C4N') + encode_sid

        def decode(v)
          raise Error, "LAN Adj-SID of #{v.bytesize} octets" if v.bytesize < 9
          @flags, _, @mt_id, @weight, @neighbor = v.unpack('C4N')
          decode_sid(v.byteslice(8..))
        end
      end

      # ---- link attributes (RFC 9492 section 6, docs/design/flex-algo.md)

      # A link attribute of a fixed size (Tlv::Fixed).
      class FixedAttribute < Tlv::Fixed; end

      # A link attribute that is a list of 32-bit words. Octets past the
      # last whole word are kept as +rest+, in hex.
      class WordsAttribute < Tlv
        def name = self.class::NAME

        private

        def words_fields(h) = @rest.empty? ? h : h.merge(rest: @rest.unpack1('H*'))

        def value = @words.pack('N*') + @rest

        def decode(v)
          n = v.bytesize / 4
          @words = v.byteslice(0, n * 4).unpack('N*')
          @rest = v.byteslice((n * 4)..)
        end

        def set_rest(f) = @rest = [f.fetch(:rest, '')].pack('H*')
      end

      # SRLG (RFC 4203 section 1.3; RFC 9492 section 6.1): a list of
      # 32-bit SRLG values.
      class Srlg < WordsAttribute
        TYPE = 11
        NAME = 'srlg'

        def srlgs = @words
        def fields = words_fields(srlgs: @words)
        def to_s = "#{name} #{@words.join(' ')}"

        private

        def set(f)
          @words = Array(f.fetch(:srlgs, [])).map { Integer(_1) }
          set_rest(f)
        end
      end

      # Unidirectional Link Delay (RFC 7471 section 4.1; RFC 9492 section
      # 6.2): the A bit, 7 reserved bits, a 24-bit delay in microseconds.
      # The flags octet is kept whole, reserved bits and all.
      class LinkDelay < FixedAttribute
        TYPE = 12
        NAME = 'link-delay'
        SIZE = 4
        A = 0x80
        attr_reader :flags, :delay

        def anomalous? = @flags.anybits?(A)

        private

        def attribute_fields = { flags: @flags, delay: @delay }
        def attribute_s = "link-delay #{@delay} us#{anomalous? ? ' anomalous' : ''}"

        def set_attribute(f)
          @flags = Integer(f.fetch(:flags, 0))
          @delay = Integer(f.fetch(:delay))
        end

        def attribute_value = [@flags].pack('C') + Tlv.three(@delay)

        def decode_attribute(v)
          @flags = v.getbyte(0)
          @delay = Tlv.from_three(v.byteslice(1, 3))
        end
      end

      # Min/Max Unidirectional Link Delay (RFC 7471 section 4.2; RFC 9492
      # section 6.2): A and the minimum, a reserved octet and the maximum.
      class MinMaxLinkDelay < FixedAttribute
        TYPE = 13
        NAME = 'min-max-link-delay'
        SIZE = 8
        A = 0x80
        attr_reader :flags, :min, :max

        def anomalous? = @flags.anybits?(A)

        private

        def attribute_fields
          h = { flags: @flags, min: @min, max: @max }
          @reserved.zero? ? h : h.merge(reserved: @reserved)
        end

        def attribute_s = "min-max-link-delay #{@min} #{@max} us#{anomalous? ? ' anomalous' : ''}"

        def set_attribute(f)
          @flags = Integer(f.fetch(:flags, 0))
          @min = Integer(f.fetch(:min))
          @max = Integer(f.fetch(:max))
          @reserved = Integer(f.fetch(:reserved, 0))
        end

        def attribute_value = [@flags].pack('C') + Tlv.three(@min) + [@reserved].pack('C') + Tlv.three(@max)

        def decode_attribute(v)
          @flags = v.getbyte(0)
          @min = Tlv.from_three(v.byteslice(1, 3))
          @reserved = v.getbyte(4)
          @max = Tlv.from_three(v.byteslice(5, 3))
        end
      end

      # Groups numbered by 32-bit word, each word's least significant bit
      # first (RFC 7308 section 2.2): group 32 is the low bit of the
      # second word.
      module Groups
        module_function

        def of(words) = words.each_with_index.flat_map { |w, i| (0..31).select { w[_1] == 1 }.map { (i * 32) + _1 } }

        def words(groups, count = nil)
          groups = Array(groups).map { Integer(_1) }
          n = count || (groups.empty? ? 0 : (groups.max / 32) + 1)
          out = Array.new(n, 0)
          groups.each do |g|
            raise ArgumentError, "group #{g} does not fit in #{n} words" if g.negative? || g / 32 >= n
            out[g / 32] |= 1 << (g % 32)
          end
          out
        end
      end

      # Administrative Group (RFC 3630 section 2.5.9; RFC 9492 section
      # 6.3): 32 bits, group 0 the least significant (RFC 7308 2.2).
      class AdminGroup < FixedAttribute
        TYPE = 19
        NAME = 'admin-group'
        SIZE = 4
        attr_reader :bits

        def groups = Groups.of([@bits])

        private

        def attribute_fields = { groups: groups }
        def attribute_s = "admin-group #{groups.join(' ')}"
        def set_attribute(f) = @bits = Groups.words(f.fetch(:groups, []), 1).first
        def attribute_value = [@bits].pack('N')
        def decode_attribute(v) = @bits = v.unpack1('N')
      end

      # Extended Administrative Group (RFC 7308 section 2.1; RFC 9492
      # section 6.3): any number of 32-bit words. +words+ is given when
      # it is more than the highest group needs.
      class ExtendedAdminGroup < WordsAttribute
        TYPE = 20
        NAME = 'extended-admin-group'

        def groups = Groups.of(@words)

        def fields
          h = { groups: groups }
          h[:words] = @words.size unless @words.size == Groups.words(groups).size
          words_fields(h)
        end

        def to_s = "#{name} #{groups.join(' ')}"

        private

        def set(f)
          @words = Groups.words(f.fetch(:groups, []), f[:words] && Integer(f[:words]))
          set_rest(f)
        end
      end

      # TE Metric (RFC 3630 section 2.5.5; RFC 9492 section 6.4): 4 octets.
      class TeMetric < FixedAttribute
        TYPE = 22
        NAME = 'te-metric'
        SIZE = 4
        attr_reader :metric

        private

        def attribute_fields = { metric: @metric }
        def attribute_s = "te-metric #{@metric}"
        def set_attribute(f) = @metric = Integer(f.fetch(:metric))
        def attribute_value = [@metric].pack('N')
        def decode_attribute(v) = @metric = v.unpack1('N')
      end

      # The link attributes RFC 9492 section 5 lists that ospfd reads, by
      # their Extended Link TLV sub-TLV numbers (section 6). The others
      # (14 to 18) are kept as Tlv::Unknown.
      ATTRIBUTES = [Srlg, LinkDelay, MinMaxLinkDelay, AdminGroup, ExtendedAdminGroup, TeMetric].to_h { [_1::TYPE, _1] }.freeze

      # The Application-Specific Link Attributes sub-TLV (RFC 9492 section
      # 5): type 10 under the Extended Link TLV.
      #
      #   | SABM Length | UDABM Length |   Reserved   |  SABM  UDABM  sub-TLVs
      #
      # Mask bits are numbered from the most significant bit of the first
      # octet. Standard bits 0 to 2 are R, S and F (section 5); bit 3 is
      # X, flex-algo (RFC 9350 section 12), so X is 0x10 of the first
      # octet. There is no L flag in OSPFv2.
      #
      # Each length is kept as it came, 0, 4, 8 or another: section 5's
      # "MUST be ignored" is the receiver's to decide. Masks longer than
      # the value keep the whole value as +short+, in hex.
      class Asla < Tlv
        TYPE = 10
        APPLICATIONS = %w[R S F X].freeze
        SUB_TLVS = ATTRIBUTES
        attr_reader :sabm_length, :udabm_length, :subs, :short

        # The standard applications set, by letter.
        def applications = APPLICATIONS.each_index.select { bit?(@sabm, _1) }.map { APPLICATIONS[_1] }
        def application?(letter) = applications.include?(letter.to_s.upcase)
        def flex_algo? = application?('X')
        def sabm_bits = bits(@sabm)
        def udabm_bits = bits(@udabm)

        # The attribute of +klass+, the first if several.
        def attribute(klass) = @subs.find { _1.is_a?(klass) }

        def fields
          return { short: @short.unpack1('H*') } if @short
          named = applications
          other = sabm_bits.reject { _1 < APPLICATIONS.size }
          h = {}
          h[:applications] = named unless named.empty?
          h[:sabm_bits] = other unless other.empty?
          h[:sabm_length] = @sabm_length unless @sabm_length == minimal(sabm_bits)
          h[:udabm] = udabm_bits unless udabm_bits.empty?
          h[:udabm_length] = @udabm_length unless @udabm_length == minimal(udabm_bits)
          h[:reserved] = @reserved unless @reserved.zero?
          h.merge(subs: @subs.map(&:to_hash))
        end

        def to_s
          return "asla, #{@short.bytesize} octets, shorter than its masks" if @short
          apps = applications + (udabm_bits.empty? ? [] : ["user #{udabm_bits.join(',')}"])
          (["asla #{apps.empty? ? 'any application' : apps.join(' ')}"] + @subs.map { "  #{_1}" }).join("\n")
        end

        private

        def bit?(octets, n) = octets.getbyte(n / 8).to_i.anybits?(0x80 >> (n % 8))
        def bits(octets) = (0...(octets.bytesize * 8)).select { bit?(octets, _1) }

        # Whole 4-octet words: section 5 allows 0, 4 or 8.
        def minimal(list) = list.empty? ? 0 : ((list.max / 32) + 1) * 4

        def mask(list, length)
          out = Array.new(length, 0)
          list.each do |n|
            raise ArgumentError, "bit #{n} does not fit in a #{length} octet mask" if n.negative? || n / 8 >= length
            out[n / 8] |= 0x80 >> (n % 8)
          end
          out.pack('C*')
        end

        def set(f)
          if f.key?(:short)
            @short = [f[:short]].pack('H*')
            return @subs = []
          end
          std = Array(f[:applications]).map do |l|
            APPLICATIONS.index(l.to_s.upcase) or raise ArgumentError, "no application #{l.inspect}; they are #{APPLICATIONS.join}"
          end + Array(f[:sabm_bits]).map { Integer(_1) }
          user = Array(f[:udabm]).map { Integer(_1) }
          @sabm_length = Integer(f.fetch(:sabm_length) { Tlv.computed('SABM length', minimal(std), 0xff) })
          @udabm_length = Integer(f.fetch(:udabm_length) { Tlv.computed('UDABM length', minimal(user), 0xff) })
          @sabm = mask(std, @sabm_length)
          @udabm = mask(user, @udabm_length)
          @reserved = Integer(f.fetch(:reserved, 0))
          @subs = Array(f[:subs]).map { _1.is_a?(Tlv) ? _1 : Tlv.from_hash(_1, SUB_TLVS) }
        end

        def value
          return @short if @short
          [@sabm_length, @udabm_length, @reserved].pack('CCn') + @sabm + @udabm + @subs.map(&:encode).join
        end

        def decode(v)
          if v.bytesize < 4 || v.bytesize < 4 + v.getbyte(0) + v.getbyte(1)
            @short = v
            return @subs = []
          end
          @sabm_length, @udabm_length, @reserved = v.unpack('CCn')
          @sabm = v.byteslice(4, @sabm_length)
          @udabm = v.byteslice(4 + @sabm_length, @udabm_length)
          @subs = Tlv.list(v.byteslice((4 + @sabm_length + @udabm_length)..), SUB_TLVS)
        end
      end

      # The link attributes are registered here too, with the same
      # numbers: one sent outside ASLA is decoded, and validation finds it
      # (docs/design/flex-algo.md, "Wire format").
      SUB_TLVS = { 2 => AdjSid, 3 => LanAdjSid, Asla::TYPE => Asla }.merge(ATTRIBUTES).freeze

      # The Extended Link TLV (RFC 7684 section 3.1): a link of the
      # router-LSA (RFC 2328 A.4.2: 1 p2p, 2 transit, 3 stub, 4 virtual).
      class Link < Tlv
        TYPE = 1
        attr_reader :link_type, :link_id, :link_data, :subs

        def adj_sids = @subs.grep(AdjSid).reject { _1.is_a?(LanAdjSid) }
        def lan_adj_sids = @subs.grep(LanAdjSid)
        def aslas = @subs.grep(Asla)
        def key = [@link_type, @link_id, @link_data]
        def fields = { link_type: @link_type, link_id: Addr.to_s(@link_id), link_data: Addr.to_s(@link_data),
                       subs: @subs.map(&:to_hash) }
        def to_s = (["link type #{@link_type} id #{Addr.to_s(@link_id)} data #{Addr.to_s(@link_data)}"] +
                    @subs.map(&:to_s)).join("\n")

        private

        def set(f)
          @link_type = Integer(f.fetch(:link_type))
          @link_id = Addr.to_i(f.fetch(:link_id))
          @link_data = Addr.to_i(f.fetch(:link_data))
          @subs = Array(f[:subs]).map { _1.is_a?(Tlv) ? _1 : Tlv.from_hash(_1, SUB_TLVS) }
        end

        def value = [@link_type, 0, 0, 0, @link_id, @link_data].pack('C4NN') + @subs.map(&:encode).join

        def decode(v)
          raise Error, "Extended Link TLV of #{v.bytesize} octets, less than 12" if v.bytesize < 12
          @link_type, _, _, _, @link_id, @link_data = v.unpack('C4NN')
          @subs = Tlv.list(v.byteslice(12..), SUB_TLVS)
        end
      end

      TLVS = { 1 => Link }.freeze

      class Body < Tlv::Body
        TLVS = ExtendedLink::TLVS

        def links = @tlvs.grep(Link)
      end
    end
  end
end
