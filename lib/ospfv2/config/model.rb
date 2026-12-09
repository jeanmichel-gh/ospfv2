# frozen_string_literal: true

require_relative 'tree'
require_relative 'policy'

module OSPFv2
  module Config
    # What a configuration means for the router: its id and its OSPF
    # interfaces, checked as a whole. Building a Model is the commit check.
    #
    #   m = Model.new(tree)        # raises Config::Error listing every problem
    #   m.router_id                # => "1.1.1.1"
    #   m.interfaces["eth1"]       # => { area: "0.0.0.0", type: :p2p, cost: 10, auth: {...}, ... }
    class Model
      # Config words to Core::Interface options.
      OPTIONS = {
        'interface-type' => :type, 'metric' => :cost, 'priority' => :priority,
        'hello-interval' => :hello_interval, 'dead-interval' => :dead_interval,
        'retransmit-interval' => :rxmt_interval, 'transit-delay' => :transmit_delay,
        'mtu' => :mtu
      }.freeze

      DEFAULT_HELLO = 10 # as Core::Interface; checked by a test

      # Kernel route install defaults (routing-options kernel).
      KERNEL = { install: true, metric: 20, protocol: 89, table: 254 }.freeze
      KERNEL_TABLES = { 253 => 'default', 255 => 'local' }.freeze
      # Protocol ids others use (Linux rtnetlink.h and FRR). Routes under
      # our id are ours to delete, so these are refused.
      TAKEN_PROTOCOLS = {
        8 => 'gated', 9 => 'router advertisements', 10 => 'mrt', 11 => 'zebra', 12 => 'bird',
        13 => 'dnrouted', 14 => 'xorp', 15 => 'ntk', 16 => 'dhcp', 17 => 'mrouted', 18 => 'keepalived',
        42 => 'babel', 99 => 'openr', 186 => 'bgp', 187 => 'isis', 188 => 'ospf (FRR)', 189 => 'rip',
        192 => 'eigrp', 193 => 'ldp (FRR)', 194 => 'sharp (FRR)', 195 => 'pbr (FRR)', 196 => 'static (FRR)',
        197 => 'openfabric (FRR)', 198 => 'srte (FRR)'
      }.freeze

      attr_reader :router_id, :interfaces, :warnings, :kernel, :export, :areas, :virtual_links, :opaque, :sr, :ti_lfa

      SRGB = [16_000, 8_000].freeze # FRR's and isisd's default
      SRLB = [15_000, 1_000].freeze
      MAX_LABEL = 1_048_575

      def initialize(tree)
        @errors = []
        @warnings = []
        data = tree.data
        @router_id = data.dig('routing-options', 'router-id')
        @errors << 'routing-options router-id is required' unless @router_id
        @interfaces = {}
        @link_attributes = {}
        @admin_groups = data.dig('protocols', 'ospf', 'admin-groups') || {}
        @areas = {}
        @virtual_links = {}
        areas = data.dig('protocols', 'ospf', 'area') || {}
        areas.each do |area, a|
          (a['interface'] || {}).each { |name, i| interface(area, name, i) }
          area_options(area, a)
        end
        areas.each { |area, a| virtual_link_options(area, a.dig('virtual-link', 'neighbor-id') || {}) }
        @kernel = kernel_options(data.dig('routing-options', 'kernel') || {})
        unless @kernel[:install] || @virtual_links.empty?
          @warnings << 'virtual links send through the kernel routing table; with kernel no-install, ' \
                       'one whose other end is more than a hop away cannot come up'
        end
        @export = export_policy(data)
        @opaque = data.dig('protocols', 'ospf', 'opaque') == true
        @sr = segment_routing(data.dig('protocols', 'ospf', 'source-packet-routing'), areas,
                              data.dig('routing-options', 'flex-algorithm') || {})
        if @sr.nil? && !@link_attributes.empty?
          @errors << "interface #{@link_attributes.keys.join(', ')}: admin-group, delay-metric, te-metric and srlg " \
                     'are sent in extended link LSAs, and need source-packet-routing'
        end
        @ti_lfa = ti_lfa_options(data, areas)
        @warnings << 'no OSPF interfaces configured' if @interfaces.empty? && @errors.empty?
        raise Error, @errors.join("\n") unless @errors.empty?
        freeze
      end

      private

      def interface(area, name, i)
        if (other = @interfaces[name])
          @errors << "interface #{name} is in area #{other[:area]} and area #{area}; an interface belongs to one area"
          return
        end
        if i['disable']
          @warnings << "interface #{name} is disabled"
          return
        end
        opts = { area: area }
        OPTIONS.each { |word, key| opts[key] = i[word] if i.key?(word) }
        opts[:type] = opts[:type]&.to_sym || :broadcast
        opts[:mtu_ignore] = true if i['mtu-ignore']
        opts[:passive] = true if i['passive']
        hello = opts[:hello_interval] || DEFAULT_HELLO
        if opts[:dead_interval] && opts[:dead_interval] <= hello
          @errors << "interface #{name}: dead-interval #{opts[:dead_interval]} must be above hello-interval #{hello}"
        end
        auth = authentication(name, i['authentication'])
        opts[:auth] = auth if auth
        link_attributes(name, i, opts[:passive])
        if (b = i['bfd-liveness-detection'])
          if opts[:passive]
            @warnings << "interface #{name}: passive, so bfd-liveness-detection has no neighbor to run on"
          else
            opts[:bfd] = { minimum_interval: b['minimum-interval'], multiplier: b['multiplier'] }.compact.freeze
          end
        end
        @interfaces[name] = opts.freeze
      end

      VL_OPTIONS = { 'hello-interval' => :hello_interval, 'dead-interval' => :dead_interval,
                     'retransmit-interval' => :rxmt_interval, 'transit-delay' => :transmit_delay }.freeze

      # neighbor router id => { transit_area:, hello_interval:, ..., auth: }
      def virtual_link_options(area, links)
        links.each do |rid, v|
          where = "virtual-link neighbor-id #{rid}"
          if area != '0.0.0.0'
            @errors << "#{where}: virtual links belong under area 0.0.0.0, not #{area}"
            next
          end
          transit = v['transit-area']
          if transit.nil?
            @errors << "#{where}: transit-area is required"
            next
          end
          if transit == '0.0.0.0'
            @errors << "#{where}: the transit area cannot be the backbone"
            next
          end
          if @areas[transit]
            @errors << "#{where}: transit area #{transit} is a #{@areas[transit].keys.first}; virtual links cannot cross it"
            next
          end
          if rid == @router_id
            @errors << "#{where}: that is our own router id"
            next
          end
          unless @interfaces.any? { |_, i| i[:area] == transit }
            @warnings << "#{where}: no interface of ours in transit area #{transit}"
          end
          opts = { transit_area: transit }
          VL_OPTIONS.each { |word, key| opts[key] = v[word] if v.key?(word) }
          auth = authentication(where, v['authentication'])
          opts[:auth] = auth if auth
          @virtual_links[rid] = opts.freeze
        end
      end

      # area => { stub: { default_metric:, no_summaries: } }, areas with
      # options only.
      def area_options(area, a)
        stub = a['stub']
        nssa = a['nssa']
        return unless stub || nssa
        if area == '0.0.0.0'
          @errors << "area 0.0.0.0 is the backbone and cannot be #{stub ? 'a stub area' : 'an NSSA'}"
        elsif stub && nssa
          @errors << "area #{area} cannot be both stub and nssa"
        elsif stub
          @areas[area] = { stub: { default_metric: stub['default-metric'], no_summaries: stub['no-summaries'] == true } }
        else
          dl = nssa['default-lsa']
          @areas[area] = { nssa: { default_lsa: dl && { metric: dl['default-metric'] || 1, type: dl['metric-type'] || 2 },
                                   no_summaries: nssa['no-summaries'] == true } }
        end
      end

      def export_policy(data)
        name = data.dig('protocols', 'ospf', 'export') or return nil
        policy = data.dig('policy-options', 'policy-statement', name)
        unless policy
          @errors << "protocols ospf export: policy-statement #{name} is not defined under policy-options"
          return nil
        end
        p = Policy.from_config(name, policy)
        p.terms.each do |t|
          t.filters.each do |f|
            next unless f.upto && f.upto < f.prefix_len
            @errors << "policy-statement #{name} term #{t.name}: route-filter upto /#{f.upto} is shorter than " \
                       "the prefix /#{f.prefix_len}"
          end
        end
        @warnings << "policy-statement #{name} accepts nothing" if p.terms.none? { |t| t.action == :accept }
        p
      end

      # { srgb: [first, size], srlb: [first, size], index: or nil,
      #   no_adj_sid: [interface names], explicit_null:,
      #   link_attributes: { interface name => attributes },
      #   flex_algo: { algorithm => { participate:, index:, definition: } } },
      # or nil without the statement.
      # The blocks must fit in the label space, past the reserved labels 0
      # to 15, and not overlap; the index must be inside the SRGB.
      def segment_routing(c, areas, definitions = {})
        return nil if c.nil?
        block = lambda do |word, default|
          b = c[word] || {}
          r = [b['start-label'] || default[0], b['index-range'] || default[1]]
          @errors << "source-packet-routing #{word}: #{r[0]} + #{r[1]} labels passes the last label, #{MAX_LABEL}" if r.sum - 1 > MAX_LABEL
          r
        end
        srgb = block.('srgb', SRGB)
        srlb = block.('srlb', SRLB)
        if srgb[0] < srlb.sum && srlb[0] < srgb.sum
          @errors << "source-packet-routing: the srgb #{srgb[0]}-#{srgb.sum - 1} and the srlb #{srlb[0]}-#{srlb.sum - 1} overlap"
        end
        index = c.dig('node-segment', 'ipv4-index')
        if index && index >= srgb[1]
          @errors << "source-packet-routing node-segment ipv4-index #{index} is past the srgb's #{srgb[1]} labels"
        end
        no_adj = areas.flat_map { |_, a| (a['interface'] || {}).select { |_, i| i['no-adjacency-sid'] }.keys }
        { srgb: srgb, srlb: srlb, index: index, no_adj_sid: no_adj, explicit_null: c['explicit-null'] == true,
          link_attributes: @link_attributes.freeze, flex_algo: flex_algo(c['flex-algorithm'] || {}, definitions, srgb, index) }.freeze
      end

      METRIC_TYPES = { 'igp-metric' => 0, 'delay-metric' => 1, 'te-metric' => 2 }.freeze # RFC 9350 section 5.2

      # docs/design/flex-algo.md, "Configuration": each algorithm OSPF is
      # configured for, with routing-options' definition of it when there
      # is one. Indexes inside the SRGB, one per algorithm.
      def flex_algo(ospf, definitions, srgb, index)
        (definitions.keys - ospf.keys).each do |n|
          @warnings << "routing-options flex-algorithm #{n}: protocols ospf source-packet-routing has no flex-algorithm #{n}, " \
                       'so OSPF does not send it'
        end
        used = index ? { index => 0 } : {}
        ospf.sort.to_h do |n, f|
          i = f.dig('node-segment', 'ipv4-index')
          if i && i >= srgb[1]
            @errors << "source-packet-routing flex-algorithm #{n} node-segment ipv4-index #{i} is past the srgb's #{srgb[1]} labels"
          elsif i && used.key?(i)
            @errors << "source-packet-routing: ipv4-index #{i} is given to algorithms #{used[i]} and #{n}; each needs its own"
          end
          used[i] ||= n if i
          d = definitions.dig(n, 'definition')
          [n, { participate: !f['no-participate'], index: i, definition: d && definition(n, d) }.freeze]
        end.freeze
      end

      # A definition as ospfd sends it: colors as bits, by admin-groups.
      def definition(n, d)
        groups = lambda do |word|
          names = (d.dig('admin-groups', word) || {}).keys
          unknown = names.reject { @admin_groups.key?(_1) }
          unless unknown.empty?
            @errors << "routing-options flex-algorithm #{n} definition: admin-group #{unknown.join(', ')} is not defined " \
                       'under protocols ospf admin-groups'
          end
          names.filter_map { @admin_groups[_1] }.uniq.sort
        end
        { metric_type: METRIC_TYPES.fetch(d['metric-type'] || 'igp-metric'), priority: d['priority'] || 0,
          exclude_any: groups.('exclude'), include_any: groups.('include-any'), include_all: groups.('include-all'),
          exclude_srlg: (d.dig('srlg', 'exclude') || {}).keys.sort }.freeze
      end

      MAXIMUM_LABELS = 30 # the most labels Linux pushes; a push of 31 is refused
      MAX_KERNEL_METRIC = 4_294_967_295
      BACKUP_OFFSET = 100 # as Fib::Manager; checked by a test

      # TI-LFA (docs/design/ti-lfa.md, "Configuration"): { interfaces: {
      # name => :link }, maximum_labels:, hold: }, or nil when no interface has
      # post-convergence-lfa. As Junos, it needs backup-spf-options
      # use-post-convergence-lfa and use-source-packet-routing; and
      # source-packet-routing, since the backups are SR labels. +hold+: spf-
      # options microloop-avoidance post-convergence-path delay, in
      # seconds, or nil (docs/design/ti-lfa-hold.md).
      def ti_lfa_options(data, areas)
        names = areas.flat_map { |_, a| (a['interface'] || {}).select { |_, i| i.key?('post-convergence-lfa') }.keys }
        delay = data.dig('protocols', 'ospf', 'spf-options', 'microloop-avoidance', 'post-convergence-path', 'delay')
        if names.empty?
          @warnings << 'spf-options microloop-avoidance: no interface has post-convergence-lfa, so no repair is held' if delay
          return nil
        end
        opts = data.dig('protocols', 'ospf', 'backup-spf-options') || {}
        where = "interface #{names.join(', ')}: post-convergence-lfa"
        @errors << "#{where} needs backup-spf-options use-post-convergence-lfa" unless opts['use-post-convergence-lfa']
        @errors << "#{where} needs backup-spf-options use-source-packet-routing" unless opts['use-source-packet-routing']
        @errors << "#{where} needs source-packet-routing: TI-LFA's backups are SR labels" unless @sr
        names = names.select do |n|
          next false unless @interfaces[n] # disabled, warned already
          next true unless @interfaces[n][:passive]
          @warnings << "interface #{n}: passive, so post-convergence-lfa has no neighbor to protect"
          false
        end
        top = MAX_KERNEL_METRIC - BACKUP_OFFSET
        if @kernel[:install] && @kernel[:metric] > top
          @errors << "#{where}: backups go into the kernel at the metric plus #{BACKUP_OFFSET}, " \
                     "so routing-options kernel metric must be #{top} or less"
        end
        modes = areas.each_with_object({}) do |(_, a), h|
          (a['interface'] || {}).each { |n, i| h[n] = i.dig('post-convergence-lfa', 'node-protection') ? :node : :link }
        end
        { interfaces: names.to_h { [_1, modes[_1]] }.freeze,
          maximum_labels: opts['maximum-labels'] || MAXIMUM_LABELS, hold: delay && delay / 1000.0 }.freeze
      end

      LINK_ATTRIBUTES = %w[admin-group delay-metric te-metric srlg].freeze

      # An interface's link attributes for flex-algo (docs/design/flex-algo.md,
      # "Configuration"): { affinity: [groups], delay:, te_metric:, srlg: [] },
      # those configured. Admin group names come from admin-groups.
      def link_attributes(name, i, passive)
        given = LINK_ATTRIBUTES.select { i.key?(_1) }
        return if given.empty?
        if passive
          @warnings << "interface #{name}: passive, so #{given.join(', ')} describe no link and are not sent"
          return
        end
        unknown = (i['admin-group'] || {}).keys.reject { @admin_groups.key?(_1) }
        unless unknown.empty?
          @errors << "interface #{name}: admin-group #{unknown.join(', ')} is not defined under protocols ospf admin-groups"
        end
        a = {}
        a[:affinity] = (i['admin-group'] || {}).keys.filter_map { @admin_groups[_1] }.uniq.sort if i['admin-group']
        a[:delay] = i['delay-metric'] if i['delay-metric']
        a[:te_metric] = i['te-metric'] if i['te-metric']
        a[:srlg] = i['srlg'].keys.sort if i['srlg']
        @link_attributes[name] = a.freeze
      end

      def kernel_options(k)
        out = KERNEL.merge(k.slice('metric', 'protocol', 'table').transform_keys(&:to_sym))
        out[:install] = false if k['no-install']
        if (name = KERNEL_TABLES[out[:table]])
          @errors << "routing-options kernel table #{out[:table]} is the kernel's #{name} table; pick another"
        end
        if (who = TAKEN_PROTOCOLS[out[:protocol]])
          @errors << "routing-options kernel protocol #{out[:protocol]} is #{who}'s; pick an unused id"
        end
        out.freeze
      end

      def authentication(name, a)
        return nil if a.nil? || a.empty?
        keys = []
        Schema::AUTH_ALGORITHMS.each do |word, algo|
          (a[word] || {}).each { |id, secret| keys << { id: id, algorithm: algo, secret: secret } }
        end
        password = a['simple-password']
        if password && !keys.empty?
          @errors << "interface #{name}: use either simple-password or keys, not both"
          return nil
        end
        dup = keys.group_by { |k| k[:id] }.select { |_, v| v.size > 1 }.keys
        @errors << "interface #{name}: key id #{dup.join(', ')} used by two algorithms" unless dup.empty?
        send_key = a['send-key']
        if send_key && keys.none? { |k| k[:id] == send_key }
          @errors << "interface #{name}: send-key #{send_key} is not a configured key"
        end
        return { type: :simple, password: password } if password
        if keys.empty?
          @errors << "interface #{name}: send-key without keys" if send_key
          return nil
        end
        { type: :crypto, keys: keys, send_key: send_key }.compact
      end
    end
  end
end
