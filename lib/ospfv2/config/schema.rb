# frozen_string_literal: true

module OSPFv2
  module Config
    class Error < StandardError; end

    # The shape of the configuration: which words may follow which, and
    # what values they take. The parser, the CLI completion and the help
    # text all come from here.
    #
    #   container 'protocols' do
    #     container 'ospf' do
    #       list 'area', key: :area_id do ... end
    #     end
    #   end
    module Schema
      # A node in the schema. Kinds:
      #   :container  a word followed by more words           protocols { ... }
      #   :list       a word, a key, then more words          area 0.0.0.0 { ... }
      #   :leaf       a word and one value                    metric 10;
      #   :flag       a word alone                            passive;
      #   :keyed_leaf a word, a key and one sub-leaf value    md5 1 key "s";
      #   :map        a word, a name and its value, many      admin-groups red 1;
      class Node
        attr_reader :name, :kind, :help, :type, :children, :secret, :sub

        def initialize(name, kind, help: nil, type: nil, secret: false, sub: nil)
          @name = name
          @kind = kind
          @help = help
          @type = type
          @secret = secret
          @sub = sub
          @children = {}
        end

        def container(name, help: nil, &block) = add(Node.new(name, :container, help: help), &block)
        def list(name, key:, help: nil, &block) = add(Node.new(name, :list, help: help, type: key), &block)
        def leaf(name, type, help: nil, secret: false) = add(Node.new(name, :leaf, help: help, type: type, secret: secret))
        def flag(name, help: nil) = add(Node.new(name, :flag, help: help))

        # md5 <id> key <secret>: a list whose entries hold one leaf.
        def keyed_leaf(name, key:, sub:, type:, help: nil, secret: false)
          add(Node.new(name, :keyed_leaf, help: help, type: key, sub: [sub, type], secret: secret))
        end

        # admin-groups <name> <value>: names, each with one value.
        def map(name, key:, type:, help: nil) = add(Node.new(name, :map, help: help, type: key, sub: type))

        def child(word) = @children[word]

        # Children whose name starts with +prefix+.
        def matches(prefix)
          return [@children[prefix]] if @children.key?(prefix)
          @children.values.select { |c| c.name.start_with?(prefix) }
        end

        def inner? = %i[container list].include?(@kind)

        private

        def add(node, &block)
          @children[node.name] = node
          node.instance_eval(&block) if block
          node
        end
      end

      # Value types: a parser returning the canonical value, or raising
      # Config::Error with a message for the user.
      module Types
        module_function

        def ipv4(v)
          raise Error, "invalid IPv4 address '#{v}'" unless v.match?(/\A\d{1,3}(\.\d{1,3}){3}\z/) && v.split('.').all? { |o| o.to_i <= 255 }
          v.split('.').map(&:to_i).join('.')
        end

        # Area: dotted quad or a plain number, shown dotted (Junos style).
        def area(v)
          return [v.to_i].pack('N').unpack('C4').join('.') if v.match?(/\A\d+\z/) && v.to_i <= 0xffff_ffff
          ipv4(v)
        rescue Error
          raise Error, "invalid area '#{v}': use a number or a dotted quad"
        end

        def range(lo, hi)
          lambda do |v|
            raise Error, "'#{v}' is not a number" unless v.match?(/\A\d+\z/)
            raise Error, "value #{v} is not within range (#{lo}..#{hi})" unless v.to_i.between?(lo, hi)
            v.to_i
          end
        end

        # "10.1.0.0/16", returned with the host bits cleared.
        def prefix(v)
          ip, len = v.split('/', 2)
          raise Error, "invalid prefix '#{v}': use a.b.c.d/len" unless len&.match?(/\A\d{1,2}\z/) && len.to_i <= 32
          n = ipv4(ip).split('.').map(&:to_i).inject(0) { |a, o| (a << 8) | o }
          mask = len.to_i.zero? ? 0 : (0xffff_ffff << (32 - len.to_i)) & 0xffff_ffff
          "#{[n & mask].pack('N').unpack('C4').join('.')}/#{len.to_i}"
        end

        # "/24" or "24", a prefix length.
        def prefix_length(v)
          raise Error, "invalid prefix length '#{v}'" unless v.match?(%r{\A/?\d{1,2}\z}) && v.delete('/').to_i <= 32
          v.delete('/').to_i
        end

        def name(v)
          raise Error, "invalid name '#{v}'" unless v.match?(/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z/)
          v
        end

        def interface_name(v)
          raise Error, "invalid interface name '#{v}'" unless v.match?(/\A[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}\z/)
          v
        end

        def string(max)
          lambda do |v|
            raise Error, 'value cannot be empty' if v.empty?
            raise Error, "value is longer than #{max} characters" if v.bytesize > max
            v
          end
        end

        def one_of(*words)
          lambda do |v|
            m = words.select { |w| w.start_with?(v) }
            m = [v] if words.include?(v)
            raise Error, "'#{v}' is not one of: #{words.join(', ')}" unless m.size == 1
            m.first
          end
        end
      end

      # Placeholder shown in help, per type.
      HINTS = {}.compare_by_identity

      def self.hint(type, text)
        HINTS[type] = text
        type
      end

      T = Types
      IPV4 = hint(T.method(:ipv4), '<a.b.c.d>')
      AREA = hint(T.method(:area), '<area-id>')
      IFNAME = hint(T.method(:interface_name), '<interface>')
      PREFIX = hint(T.method(:prefix), '<a.b.c.d/len>')
      NAME = hint(T.method(:name), '<name>')

      AUTH_ALGORITHMS = {
        'md5' => :md5, 'hmac-sha-1' => :hmac_sha1, 'hmac-sha-256' => :hmac_sha256,
        'hmac-sha-384' => :hmac_sha384, 'hmac-sha-512' => :hmac_sha512
      }.freeze

      # authentication { simple-password; md5/hmac-* ID key S; send-key },
      # for interfaces and virtual links alike.
      AUTHENTICATION = proc do
        container 'authentication', help: 'Packet authentication' do
          leaf 'simple-password', Schema.hint(T.string(8), '<password>'), help: 'Clear text password (RFC 2328)',
                                                                           secret: true
          AUTH_ALGORITHMS.each do |word, algo|
            max = algo == :md5 ? 16 : 255
            keyed_leaf word, key: Schema.hint(T.range(0, 255), '<key-id>'), sub: 'key',
                             type: Schema.hint(T.string(max), '<secret>'), secret: true,
                             help: algo == :md5 ? 'Keyed MD5 (RFC 2328)' : "HMAC-#{word.split('-', 2).last.upcase} (RFC 5709)"
          end
          leaf 'send-key', Schema.hint(T.range(0, 255), '<key-id>'), help: 'Key to sign with (default: highest id)'
        end
      end

      ROOT = Node.new('', :container).tap do |root|
        root.instance_eval do
          container 'routing-options', help: 'Protocol-independent routing options' do
            leaf 'router-id', IPV4, help: 'Router identifier'
            container 'kernel', help: 'Installing OSPF routes in the Linux routing table' do
              leaf 'metric', Schema.hint(T.range(1, 4_294_967_295), '<1..4294967295>'),
                   help: 'Kernel route metric (default 20; lower wins against other routes to the same prefix)'
              leaf 'protocol', Schema.hint(T.range(5, 255), '<5..255>'), help: 'Protocol id our routes carry (default 89)'
              leaf 'table', Schema.hint(T.range(1, 4_294_967_295), '<table-id>'), help: 'Kernel table (default 254, main)'
              flag 'no-install', help: 'Compute routes, do not install them'
            end
            # Junos's hierarchy: [edit routing-options flex-algorithm id
            # definition], as its OSPF flex-algo page puts it (read
            # 2026-12-06; its set lines did not load). metric-type's words
            # are Junos's; srlg exclude is ospfd's own. Calculation type 0,
            # SPF, always (docs/design/flex-algo.md, "Configuration").
            list 'flex-algorithm', key: Schema.hint(T.range(128, 255), '<128..255>'),
                                   help: 'A flexible algorithm (RFC 9350), for the IGPs that take part in it' do
              container 'definition', help: 'The definition (FAD) an IGP taking part sends' do
                leaf 'metric-type', Schema.hint(T.one_of('igp-metric', 'delay-metric', 'te-metric'),
                                                '<igp-metric|delay-metric|te-metric>'),
                     help: 'Metric the paths add up (default igp-metric)'
                leaf 'priority', Schema.hint(T.range(0, 255), '<0..255>'),
                     help: 'Highest wins among the definitions sent, then highest router ID (default 0)'
                container 'admin-groups', help: 'Link colors, names from protocols ospf admin-groups' do
                  list 'exclude', key: NAME, help: 'Prune links with this color'
                  list 'include-any', key: NAME, help: 'Keep links with any of these colors'
                  list 'include-all', key: NAME, help: 'Keep links with all of these colors'
                end
                container 'srlg', help: 'Shared risk link groups (RFC 4203)' do
                  list 'exclude', key: Schema.hint(T.range(0, 4_294_967_295), '<srlg>'), help: 'Prune links in this group'
                end
              end
            end
          end
          container 'policy-options', help: 'Routing policy' do
            list 'policy-statement', key: NAME, help: 'A named policy' do
              list 'term', key: NAME, help: 'A term, tried in order' do
                container 'from', help: 'Conditions; all must match' do
                  leaf 'protocol', Schema.hint(T.one_of('direct', 'static'), '<direct|static>'),
                       help: 'direct: the host\'s own networks; static: static routes in the kernel'
                  list 'route-filter', key: PREFIX, help: 'Prefix to match' do
                    flag 'exact', help: 'This prefix only (the default)'
                    flag 'orlonger', help: 'This prefix and any longer one inside it'
                    flag 'longer', help: 'Longer prefixes inside it, not this one'
                    leaf 'upto', Schema.hint(T.method(:prefix_length), '</len>'), help: 'Inside it, up to this length'
                  end
                end
                container 'then', help: 'Actions' do
                  leaf 'metric', Schema.hint(T.range(0, 16_777_214), '<0..16777214>'), help: 'External metric (default 20)'
                  container 'external', help: 'External route options' do
                    leaf 'type', Schema.hint(T.range(1, 2), '<1|2>'), help: 'External type (default 2)'
                  end
                  leaf 'tag', Schema.hint(T.range(0, 4_294_967_295), '<tag>'), help: 'Route tag'
                  flag 'accept', help: 'Export the route'
                  flag 'reject', help: 'Do not export it'
                end
              end
            end
          end
          container 'protocols', help: 'Routing protocols' do
            container 'ospf', help: 'OSPF version 2' do
              leaf 'export', NAME, help: 'Policy choosing routes to advertise as AS externals'
              # ospfd's own. Junos names admin groups under [edit protocols
              # mpls] admin-groups, 0 to 31; ospfd has no MPLS tree, and
              # takes 0 to 1023, the range isisd took from FRR's affinity-map
              # (docs/design/flex-algo.md, "Configuration").
              map 'admin-groups', key: NAME, type: Schema.hint(T.range(0, 1023), '<0..1023>'),
                                  help: 'Names for administrative groups (link colors), by bit'
              # ospfd's own, as FRR's capability opaque: Junos has no statement for it.
              flag 'opaque', help: 'Opaque LSAs (RFC 5250): set the O bit in DDs, hold and flood types 9 to 11'
              # SR-MPLS (RFC 8665). node-segment ipv4-index is Junos's; srgb,
              # srlb and no-adjacency-sid are ospfd's own (Junos's OSPF page
              # has none of them), as FRR's global-block and local-block.
              container 'source-packet-routing', help: 'Segment routing over MPLS (RFC 8665); turns opaque on' do
                container 'srgb', help: 'Segment Routing Global Block (default 16000, 8000 labels)' do
                  leaf 'start-label', Schema.hint(T.range(16, 1_048_575), '<16..1048575>'), help: 'First label'
                  leaf 'index-range', Schema.hint(T.range(1, 1_048_560), '<labels>'), help: 'Number of labels'
                end
                container 'srlb', help: 'Segment Routing Local Block, for Adj-SIDs (default 15000, 1000 labels)' do
                  leaf 'start-label', Schema.hint(T.range(16, 1_048_575), '<16..1048575>'), help: 'First label'
                  leaf 'index-range', Schema.hint(T.range(1, 1_048_560), '<labels>'), help: 'Number of labels'
                end
                # Junos's: "Configure E and P bits in all prefix segment
                # identifier (SID) advertisements"; in OSPF the P bit is NP.
                flag 'explicit-null', help: 'Set NP and E on our Node-SID: the hop before us sends explicit null'
                container 'node-segment', help: 'The Node-SID on the router ID\'s /32, a passive interface\'s address' do
                  leaf 'ipv4-index', Schema.hint(T.range(0, 1_048_559), '<index>'), help: 'Index in the SRGB'
                end
                # Junos's place for an IGP's flex-algorithms, as its IS-IS
                # has it; no-participate is ospfd's own (isisd's participate:
                # false).
                list 'flex-algorithm', key: Schema.hint(T.range(128, 255), '<128..255>'),
                                       help: 'Take part in a flexible algorithm (RFC 9350)' do
                  flag 'no-participate', help: 'Configured, not taking part: no SIDs, no routes; the definition is still sent'
                  container 'node-segment', help: 'A Node-SID for this algorithm on the router ID\'s /32' do
                    leaf 'ipv4-index', Schema.hint(T.range(0, 1_048_559), '<index>'), help: 'Index in the SRGB'
                  end
                end
              end
              # Junos's [edit protocols ospf backup-spf-options], the three
              # statements TI-LFA takes (docs/design/ti-lfa.md,
              # "Configuration"). maximum-labels is ospfd's range: Junos's is
              # 2 to 5, default 3, which would refuse RFC 9855 Figure 1's four.
              container 'backup-spf-options', help: 'Backup paths for the routes the protected interfaces carry' do
                flag 'use-post-convergence-lfa', help: 'TI-LFA (RFC 9855): backups along the post-convergence path'
                flag 'use-source-packet-routing', help: 'Backups as SR label stacks (source-packet-routing)'
                leaf 'maximum-labels', Schema.hint(T.range(2, 30), '<2..30>'),
                     help: 'Most labels a backup pushes (default 30, the most the kernel takes)'
              end
              # Junos's [edit protocols ospf spf-options microloop-avoidance
              # post-convergence-path] delay: its local case only, a local
              # link down at a TI-LFA interface (docs/design/ti-lfa-hold.md,
              # "Configuration", questions 2 and 3). Off when absent.
              container 'spf-options', help: 'SPF options' do
                container 'microloop-avoidance', help: 'Avoid micro-loops after a failure' do
                  container 'post-convergence-path', help: 'Keep the post-convergence path, the TI-LFA repair, after SPF' do
                    leaf 'delay', Schema.hint(T.range(100, 60_000), '<100..60000>'),
                         help: 'Milliseconds a repair is held after SPF; local link down only'
                  end
                end
              end
              list 'area', key: AREA, help: 'OSPF area' do
                container 'virtual-link', help: 'Virtual links to area border routers (backbone only)' do
                  list 'neighbor-id', key: IPV4, help: 'Router id of the other end' do
                    leaf 'transit-area', AREA, help: 'Non-backbone area the link crosses'
                    leaf 'hello-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Hello interval'
                    leaf 'dead-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Dead interval'
                    leaf 'retransmit-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'LSA retransmit interval'
                    leaf 'transit-delay', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Transmit delay'
                    instance_eval(&Schema::AUTHENTICATION)
                  end
                end
                container 'stub', help: 'No external routes here; area border routers send a default instead' do
                  leaf 'default-metric', Schema.hint(T.range(1, 16_777_214), '<1..16777214>'),
                       help: 'Cost of the default route the ABR sends (default 1)'
                  flag 'no-summaries', help: 'Totally stubby: only the default route, no summaries'
                end
                container 'nssa', help: 'Not-so-stubby area (RFC 3101): no AS externals, but routers here may bring routes in' do
                  container 'default-lsa', help: 'The ABR sends a type 7 default route into the area' do
                    leaf 'default-metric', Schema.hint(T.range(1, 16_777_214), '<1..16777214>'), help: 'Its metric (default 1)'
                    leaf 'metric-type', Schema.hint(T.range(1, 2), '<1|2>'), help: 'Its external type (default 2)'
                  end
                  flag 'no-summaries', help: 'Only a default route from the ABR, no summaries'
                end
                list 'interface', key: IFNAME, help: 'Interface in this area' do
                  leaf 'interface-type', Schema.hint(T.one_of('broadcast', 'p2p'), '<broadcast|p2p>'), help: 'Network type'
                  leaf 'metric', Schema.hint(T.range(1, 65_535), '<1..65535>'), help: 'Interface cost'
                  leaf 'priority', Schema.hint(T.range(0, 255), '<0..255>'), help: 'Designated router priority'
                  leaf 'hello-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Hello interval'
                  leaf 'dead-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Dead interval'
                  leaf 'retransmit-interval', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'LSA retransmit interval'
                  leaf 'transit-delay', Schema.hint(T.range(1, 65_535), '<seconds>'), help: 'Transmit delay'
                  leaf 'mtu', Schema.hint(T.range(576, 65_535), '<576..65535>'), help: 'MTU used in database description packets (default: the kernel interface MTU)'
                  flag 'mtu-ignore', help: 'Do not check the neighbor MTU'
                  flag 'passive', help: 'Advertise the subnet, form no adjacency'
                  flag 'no-adjacency-sid', help: 'Send no Adj-SID for the neighbors here (source-packet-routing)'
                  # Junos's: TI-LFA for the neighbors here. Link protection,
                  # or with node-protection the neighbor, falling back to
                  # the link (docs/design/ti-lfa.md, "Node protection").
                  container 'post-convergence-lfa', help: 'TI-LFA link protection for the routes through here (RFC 9855)' do
                    flag 'node-protection', help: 'Protect against the neighbor failing, else the link'
                  end
                  # Link attributes for flex-algo (RFC 9492), sent in ASLA
                  # with X (source-packet-routing). ospfd's own leaves:
                  # Junos's OSPF pages for them could not be read
                  # (docs/design/flex-algo.md, decision 3).
                  list 'admin-group', key: NAME, help: 'Administrative group of this link, a name from admin-groups'
                  leaf 'delay-metric', Schema.hint(T.range(1, 16_777_215), '<microseconds>'),
                       help: 'Link delay in microseconds, sent as min, max and average (RFC 7471)'
                  leaf 'te-metric', Schema.hint(T.range(1, 4_294_967_295), '<1..4294967295>'),
                       help: 'Traffic engineering metric (RFC 3630)'
                  list 'srlg', key: Schema.hint(T.range(0, 4_294_967_295), '<srlg>'), help: 'Shared risk link group (RFC 4203)'
                  flag 'disable', help: 'Keep the configuration, do not run OSPF here'
                  instance_eval(&Schema::AUTHENTICATION)
                  # Junos: [edit protocols ospf area area-id interface
                  # interface-name] bfd-liveness-detection, with these two of
                  # its options. Without them, bfdd4r's defaults.
                  container 'bfd-liveness-detection', help: 'BFD for the neighbors here (RFC 5882), through bfdd4r' do
                    leaf 'minimum-interval', Schema.hint(T.range(1, 255_000), '<milliseconds>'),
                         help: 'Transmit and receive interval, 1..255000 ms (default: bfdd4r\'s)'
                    leaf 'multiplier', Schema.hint(T.range(1, 255), '<1..255>'),
                         help: 'Packets missed before the session goes down (default 3)'
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
