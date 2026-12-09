# frozen_string_literal: true

require 'time'

module OSPFv2
  module CommandLine
    # Turns the daemon's views (plain Hashes from the API, string keys)
    # into the tables a Junos or IOS user expects.
    module Format
      module_function

      # One line per streamed event, for monitor ospf events:
      #   03:18:31.004 neighbor  eth0 neighbor 2.2.2.2@10.99.0.20: loading -> full (loading_done)
      def event_line(ev)
        t = ev['time'] ? Time.iso8601(ev['time']).localtime.strftime('%H:%M:%S.%L') : '--:--:--.---'
        where = ev['interface'] ? "#{ev['interface']} " : ''
        warn = ev['level'] == 'warn' || ev['level'] == 'error' ? "#{ev['level']}: " : ''
        "#{t} #{ev['kind'].to_s.ljust(9)} #{where}#{warn}#{ev['message']}"
      end

      def render(view, style, data, detail: false, type: nil, router_id: nil)
        case view
        when :neighbors then style == :ios ? ios_neighbors(data, detail) : junos_neighbors(data, detail)
        when :interfaces then style == :ios ? ios_interfaces(data, detail, router_id) : junos_interfaces(data, detail)
        when :database
          data = data.select { |r| r['type'] == type } if type
          style == :ios ? ios_database(data, router_id) : junos_database(data, detail)
        when :overview then style == :ios ? ios_overview(data) : junos_overview(data)
        when :log then log(data)
        when :statistics then statistics(data)
        when :segment_routing then segment_routing(data)
        when :labels then labels(data)
        when :ti_lfa then ti_lfa(data, style)
        when :flex_algo then style == :ios ? ios_flex_algo(data) : junos_flex_algo(data)
        when :backups then backups(data)
        when :routes
          style == :ios ? ios_routes(data) : junos_routes(data, detail)
        when :fib then style == :ios ? ios_fib(data) : junos_fib(data)
        when :spf then style == :ios ? ios_spf(data, router_id) : junos_spf(data)
        when :spf_run then spf_run(data)
        when :timers then timers(data)
        when :topology then topology(data)
        else data.to_s
        end
      end

      # ---- neighbors ----

      def junos_neighbors(rows, detail)
        out = [row(%w[Address Interface State ID Pri Dead], [17, 23, 10, 17, -4, -5])]
        rows.each do |n|
          out << row([n['address'], n['interface'], cap(n['state']), n['router_id'], n['priority'], n['dead_in']],
                     [17, 23, 10, 17, -4, -5])
          next unless detail
          out << "  Area #{n['area']}, DR #{n['dr']}, BDR #{n['bdr']}, role #{n['role']}"
          out << "  Up #{duration(n['uptime'])}, #{n['state_changes']} state changes"
          out << "  Requests #{n['ls_request']}, retransmissions #{n['retransmit']}, summary #{n['db_summary']}"
        end
        out.join("\n")
      end

      def ios_neighbors(rows, detail)
        if detail
          return rows.map do |n|
            [" Neighbor #{n['router_id']}, interface address #{n['address']}",
             "    In the area #{n['area']} via interface #{n['interface']}",
             "    Neighbor priority is #{n['priority']}, State is #{ios_state(n)}, #{n['state_changes']} state changes",
             "    DR is #{n['dr']} BDR is #{n['bdr']}",
             "    Dead timer due in #{clock(n['dead_in'])}",
             "    Neighbor is up for #{clock(n['uptime'])}",
             "    Link State retransmission list length #{n['retransmit']}, request list length #{n['ls_request']}"].join("\n")
          end.join("\n\n")
        end
        out = [format('%-16s%3s   %-16s%-12s%-16s%s', 'Neighbor ID', 'Pri', 'State', 'Dead Time', 'Address', 'Interface')]
        rows.each do |n|
          out << format('%-16s%3s   %-16s%-12s%-16s%s', n['router_id'], n['priority'], ios_state(n),
                        clock(n['dead_in']), n['address'], n['interface'])
        end
        out.join("\n")
      end

      def ios_state(n)
        s = { 'two_way' => '2WAY', 'exstart' => 'EXSTART', 'exchange' => 'EXCHANGE', 'loading' => 'LOADING',
              'full' => 'FULL', 'init' => 'INIT', 'down' => 'DOWN', 'attempt' => 'ATTEMPT' }.fetch(n['state'].to_s, n['state'].to_s.upcase)
        "#{s}/#{n['role'] == '-' ? ' -' : n['role']}"
      end

      # ---- interfaces ----

      def junos_interfaces(rows, detail)
        widths = [20, 8, 16, 16, 16, -4]
        out = [row(['Interface', 'State', 'Area', 'DR ID', 'BDR ID', 'Nbrs'], widths)]
        rows.each do |i|
          if i['state'] == 'pending'
            out << row([i['name'], 'Pending', '', '', '', ''], widths)
            out << "  #{i['reason']}"
            next
          end
          state = i['passive'] ? 'Passive' : i['state_name']
          out << row([i['name'], state, i['area'], i['dr_id'], i['bdr_id'], i['neighbors']], widths)
          next unless detail
          addr, len = i['address'].split('/')
          type = { 'p2p' => 'P2P', 'virtual' => 'Virtual' }.fetch(i['type'], 'LAN')
          out << "  Virtual link to #{i['neighbor_id']} through area #{i['transit_area']}, peer #{i['remote']}" if i['type'] == 'virtual'
          out << "  Type: #{type}, Address: #{addr}, Mask: #{mask(len.to_i)}, " \
                 "MTU: #{i['mtu']}, Cost: #{i['cost']}"
          if i['passive']
            out << '  Passive: no hellos, advertised as a stub network'
            next
          end
          out << "  DR addr: #{i['dr']}, BDR addr: #{i['bdr']}, Priority: #{i['priority']}" unless %w[p2p virtual].include?(i['type'])
          out << "  Adj count: #{i['adjacent']}"
          out << "  Hello: #{i['hello_interval']}, Dead: #{i['dead_interval']}, ReXmit: #{i['rxmt_interval']}"
          out << "  Auth: #{i['auth']}"
        end
        out.join("\n")
      end

      def ios_interfaces(rows, detail, router_id)
        unless detail
          out = [format('%-13s%-6s%-16s%-19s%-6s%-6s%s', 'Interface', 'PID', 'Area', 'IP Address/Mask', 'Cost', 'State', 'Nbrs F/C')]
          rows.each do |i|
            next out << format('%-13s%-6s%-16s%-19s%-6s%-6s%s', i['name'], 1, '', '', '', 'PEND', '') if i['state'] == 'pending'
            out << format('%-13s%-6s%-16s%-19s%-6s%-6s%s', i['name'], 1, ios_area(i['area']), i['address'], i['cost'],
                          i['passive'] ? 'LOOP' : ios_if_state(i), "#{i['adjacent']}/#{i['neighbors']}")
          end
          return out.join("\n")
        end
        rows.map do |i|
          next "#{i['name']} is not running OSPF: #{i['reason']}" if i['state'] == 'pending'
          lines = ["#{i['name']} is up, line protocol is up",
                   "  Internet Address #{i['address']}, Area #{ios_area(i['area'])}",
                   "  Process ID 1, Router ID #{router_id}, Network Type " \
                   "#{{ 'p2p' => 'POINT_TO_POINT', 'virtual' => 'VIRTUAL_LINK' }.fetch(i['type'], 'BROADCAST')}, Cost: #{i['cost']}"]
          lines << "  Virtual link to router #{i['neighbor_id']}, transit area #{ios_area(i['transit_area'])}" if i['type'] == 'virtual'
          if i['passive']
            lines << '  No Hellos (Passive interface)'
          else
            lines << "  Transmit Delay is 1 sec, State #{ios_if_state(i)}, Priority #{i['priority']}"
            unless %w[p2p virtual].include?(i['type'])
              lines << "  Designated Router (ID) #{i['dr_id']}, Interface address #{i['dr']}"
              lines << "  Backup Designated router (ID) #{i['bdr_id']}, Interface address #{i['bdr']}"
            end
            lines << "  Timer intervals configured, Hello #{i['hello_interval']}, Dead #{i['dead_interval']}, " \
                     "Wait #{i['dead_interval']}, Retransmit #{i['rxmt_interval']}"
            lines << "    Hello due in #{clock(i['hello_due']&.ceil)}" if i['hello_due']
            lines << "  Neighbor Count is #{i['neighbors']}, Adjacent neighbor count is #{i['adjacent']}"
          end
          lines << (i['auth'] == 'none' ? '  No authentication' : "  Authentication: #{i['auth']}")
          lines.join("\n")
        end.join("\n")
      end

      def ios_if_state(i)
        { 'DROther' => 'DROTH', 'PtToPt' => 'P2P', 'Waiting' => 'WAIT', 'Down' => 'DOWN' }.fetch(i['state_name'], i['state_name'])
      end

      # ---- topology ----

      # show ospf topology: a line per node, then its neighbors and
      # prefixes. The same in both styles: neither Junos nor IOS has it.
      def topology(t)
        where = t['scope'] == 'as' ? 'AS external LSAs' : "area #{t['area']}"
        out = ["OSPF topology, #{where}, router #{t['router_id']}, SPF run #{t['run'] || '-'}", '']
        w = [24, 8, 10, 0]
        out << row(%w[Node Kind Reachable Flags], w)
        (t['nodes'] || []).each do |n|
          flags = [n['abr'] ? 'B' : nil, n['asbr'] ? 'E' : nil, n['dr'] ? "DR #{n['dr']}" : nil].compact.join(' ')
          out << row([n['id'], n['kind'], n['reachable'] ? 'yes' : 'no', flags], w)
          (n['neighbors'] || []).each do |x|
            addr = x['address'] && "#{x['address']} -> #{x['remote_address'] || '?'}"
            out << "  neighbor #{row([x['id'], x['type'] || '', "metric #{x['metric']}", addr], [24, 8, 12, 0])}"
          end
          (n['prefixes'] || []).each do |x|
            fwd = x['forwarding'] && x['forwarding'] != '0.0.0.0' ? "forwarding #{x['forwarding']}" : nil
            tag = x['tag'].to_i.positive? ? "tag #{x['tag']}" : nil
            out << "  prefix   #{row([x['prefix'], x['route_type'], "metric #{x['metric']}", [fwd, tag].compact.join(' ')], [24, 10, 12, 0])}"
          end
        end
        out << '(no nodes)' if (t['nodes'] || []).empty?
        out.join("\n")
      end

      # ---- database ----

      JUNOS_TYPES = { 1 => 'Router', 2 => 'Network', 3 => 'Summary', 4 => 'ASBRSum', 5 => 'Extern' }.freeze

      def junos_database(rows, detail)
        out = []
        rows.group_by { |r| r['area'] }.each do |area, lsas|
          out << ''
          out << (area ? "    OSPF database, Area #{area}" : '    OSPF AS SCOPE link state database')
          out << ' Type       ID               Adv Rtr           Seq      Age  Opt  Cksum  Len'
          lsas.sort_by { |r| [r['type'], ip(r['ls_id']), ip(r['advr'])] }.each do |r|
            out << format('%-8s%s%-17s%-17s%-11s%5d  %-4s %-6s %3d', JUNOS_TYPES.fetch(r['type'], r['type'].to_s),
                          r['self'] ? '*' : ' ', r['ls_id'], r['advr'], r['seq'], r['age'], r['options'],
                          r['checksum'], r['length'])
            out.concat(junos_detail(r)) if detail
            out << "  triggered SPF run #{r['spf_run']}" if detail && r['spf_run']
          end
        end
        out.join("\n")
      end

      def junos_detail(r)
        d = r['detail'] or return []
        case r['type']
        when 1
          flags = d['flags'].select { |_, v| v }.keys.map(&:upcase)
          ["  bits 0x#{format('%x', (d['flags']['b'] ? 1 : 0) | (d['flags']['e'] ? 2 : 0) | (d['flags']['v'] ? 4 : 0))}" \
           "#{flags.empty? ? '' : " (#{flags.join(' ')})"}, link count #{d['links'].size}"] +
            d['links'].map { |l| "  id #{l['id']}, data #{l['data']}, Type #{l['type'].capitalize} (#{link_code(l['type'])})\n    Topology count: 0, Default metric: #{l['metric']}" }
        when 2
          ["  mask #{d['mask']}"] + d['attached'].map { |a| "  attached router #{a}" }
        when 3, 4, 5
          ["  mask #{d['mask']}", "  Topology default (ID 0)",
           "    #{r['type'] == 5 ? "Type: #{d['external_type']}, " : ''}Metric: #{d['metric']}" \
           "#{r['type'] == 5 ? ", Fwd addr: #{d['forwarding']}, Tag: #{d['tag']}" : ''}"]
        else []
        end
      end

      def link_code(type) = { 'p2p' => 1, 'transit' => 2, 'stub' => 3, 'virtual' => 4 }.fetch(type, '?')

      IOS_SECTIONS = { 1 => 'Router Link States', 2 => 'Net Link States', 3 => 'Summary Net Link States',
                       4 => 'Summary ASB Link States', 5 => 'Type-5 AS External Link States' }.freeze

      def ios_database(rows, router_id)
        out = ['', "            OSPF Router with ID (#{router_id}) (Process ID 1)"]
        rows.group_by { |r| [r['type'], r['area']] }.sort_by { |(t, a), _| [a ? 0 : 1, a.to_s, t] }.each do |(type, area), lsas|
          out << ''
          out << "                #{IOS_SECTIONS.fetch(type, "Type-#{type}")}#{area ? " (Area #{ios_area(area)})" : ''}"
          out << ''
          last = { 1 => 'Link count', 5 => 'Tag' }.fetch(type, '')
          out << format('%-16s%-16s%-12s%-11s%-9s%s', 'Link ID', 'ADV Router', 'Age', 'Seq#', 'Checksum', last).rstrip
          lsas.sort_by { |r| [ip(r['ls_id']), ip(r['advr'])] }.each do |r|
            extra = case type
                    when 1 then r.dig('detail', 'links')&.size
                    when 5 then r.dig('detail', 'tag')
                    end
            out << format('%-16s%-16s%-12d%-11s0x%06X %s', r['ls_id'], r['advr'], r['age'], r['seq'],
                          r['checksum'].to_i(16), extra).rstrip
          end
        end
        out.join("\n")
      end

      # ---- overview ----

      def junos_overview(o)
        return 'OSPF is not configured (set routing-options router-id and an interface)' unless o['configured']
        out = ['Instance: master', "  Router ID: #{o['router_id']}", "  Up: #{duration(o['uptime'])}"]
        out << '  Area border router' if o['abr']
        out << "  AS boundary router, exporting #{o['exported']} routes" if o['asbr']
        o['areas'].each do |a|
          out << "  Area: #{a['area']}"
          out << "    Interfaces: #{a['interfaces']}, LSAs: #{a['lsas']}, checksum sum #{a['checksum_sum']}"
          out << '    Neighbors'
          out << "      Up (in full state): #{a['full_neighbors']}"
        end
        out << "  External LSAs: #{o['external_lsas']}"
        out << "  Kernel: #{fib_summary(o['fib'])}"
        spf = o['spf'] || {}
        out << "  SPF: #{spf['runs'].to_i} runs#{spf['last_ago'] ? ", last #{duration(spf['last_ago'])} ago" : ''}, " \
               "#{spf['routes'].to_i} routes"
        o['pending'].each { |name, why| out << "  Interface #{name} not running: #{why}" }
        out.join("\n")
      end

      def ios_overview(o)
        return '%OSPF: not configured' unless o['configured']
        out = [" Routing Process \"ospf 1\" with ID #{o['router_id']}",
               " Time elapsed: #{clock(o['uptime'])}",
               *(o['abr'] ? [' It is an area border router'] : []),
               *(o['asbr'] ? [" It is an autonomous system boundary router, redistributing #{o['exported']} routes"] : []),
               " Number of external LSA #{o['external_lsas']}",
               " Number of areas in this router is #{o['areas'].size}"]
        out << " Kernel routes: #{fib_summary(o['fib'])}"
        o['areas'].each do |a|
          name = a['area'] == '0.0.0.0' ? 'BACKBONE(0)' : "#{ios_area(a['area'])}"
          out << "    Area #{name}"
          out << "        Number of interfaces in this area is #{a['interfaces']}"
          out << "        Number of fully adjacent neighbors in this area is #{a['full_neighbors']}"
          out << "        SPF algorithm executed #{o.dig('spf', 'runs').to_i} times"
          out << "        Number of LSA #{a['lsas']}. Checksum Sum #{a['checksum_sum']}"
        end
        o['pending'].each { |name, why| out << " Interface #{name} not running: #{why}" }
        out.join("\n")
      end

      # ---- routes ----

      PATH_TYPES = { 'intra' => 'Intra', 'inter' => 'Inter', 'ext1' => 'Ext1', 'ext2' => 'Ext2' }.freeze

      # Junos "show ospf route": routers first, then networks.
      def junos_routes(data, detail)
        widths = [18, 5, 11, 4, -6, 13]
        out = ['Topology default Route Table:', '',
               row(['Prefix', 'Path', 'Route', 'NH', 'Metric', 'NextHop', 'Nexthop'], widths),
               row(['', 'Type', 'Type', 'Type', '', 'Interface', 'Address/LSP'], widths)]
        rows = data['routers'].map { |r| [r, r['router_id'], router_kind(r)] } +
               data['routes'].map { |r| [r, r['prefix'], 'Network'] }
        rows.each do |r, dest, kind|
          metric = r['path_type'] == 'ext2' ? r['type2_cost'] : r['cost']
          hops = r['next_hops'].empty? ? [{ 'interface' => '', 'gateway' => nil }] : r['next_hops']
          hops.each_with_index do |h, i|
            cells = i.zero? ? [dest, PATH_TYPES.fetch(r['path_type'], r['path_type']), kind, 'IP', metric] : ['', '', '', '', '']
            out << row(cells + [h['interface'], h['gateway']], widths)
          end
          next unless detail
          d = [r['area'] && "area #{r['area']}", "origin #{r['advr']}"].compact
          d << "type 2 metric #{r['type2_cost']}, internal #{r['cost']}" if r['path_type'] == 'ext2'
          d << "fwd addr #{r['forwarding']}" if r['forwarding']
          d << "tag #{r['tag']}" if r['tag'].to_i.positive?
          d << "set by SPF run #{r['spf_run']} (show ospf log run #{r['spf_run']})" if r['spf_run']
          out << "  #{d.join(', ')}"
        end
        out.join("\n")
      end

      def router_kind(r)
        "#{[('Area' if r['abr']), ('AS' if r['asbr'])].compact.join('/')} BR"
      end

      # "show ip ospf route", as FRR prints it.
      def ios_routes(data)
        nets, ext = data['routes'].partition { |r| %w[intra inter].include?(r['path_type']) }
        out = ['============ OSPF network routing table ============']
        nets.each do |r|
          out << format('%-4s %-18s    [%d] area: %s', r['path_type'] == 'inter' ? 'N IA' : 'N', r['prefix'], r['cost'], r['area'])
          out.concat(ios_hops(r))
        end
        out << '' << '============ OSPF router routing table ============='
        data['routers'].each do |r|
          kinds = [('ABR' if r['abr']), ('ASBR' if r['asbr'])].compact.join(', ')
          out << format('%-4s %-18s    [%d] area: %s, %s', r['path_type'] == 'inter' ? 'R IA' : 'R', r['router_id'],
                        r['cost'], r['area'], kinds)
          out.concat(ios_hops(r))
        end
        out << '' << '============ OSPF external routing table ==========='
        ext.each do |r|
          cost = r['path_type'] == 'ext2' ? "#{r['cost']}/#{r['type2_cost']}" : r['cost'].to_s
          out << format('%-4s %-18s    [%s] tag: %d', r['path_type'] == 'ext2' ? 'N E2' : 'N E1', r['prefix'], cost, r['tag'].to_i)
          out.concat(ios_hops(r))
        end
        out.join("\n")
      end

      def ios_hops(r)
        r['next_hops'].map do |h|
          (' ' * 27) + (h['gateway'] ? "via #{h['gateway']}, #{h['interface']}" : "directly attached to #{h['interface']}")
        end
      end

      IOS_CODES = { 'intra' => 'O', 'inter' => 'O IA', 'ext1' => 'O E1', 'ext2' => 'O E2' }.freeze

      # Why the kernel does not match, or nil when it does.
      def fib_problem(r)
        case r['state']
        when 'failed' then "not installed: #{r['error']}"
        when 'missing' then 'not in the kernel yet'
        when 'different' then "the kernel has #{fib_hops_s(r['have'])}"
        when 'extra' then 'in the kernel but OSPF no longer has it; the next sync removes it'
        when 'held' then 'kept from before a restart until OSPF converges'
        end
      end

      def fib_hops_s(hops) = hops.map { |h| "via #{h['gateway']} #{h['interface']}" }.join(', ')

      def fib_off(f)
        return 'OSPF is not configured' unless f['configured']
        return 'OSPF routes are not installed (routing-options kernel no-install)' unless f['install']
        return "OSPF routes are not installed: #{f['error']}" if f['error']
        nil
      end

      def fib_metric(r) = r['path_type'] == 'ext2' ? r['type2_cost'] : r['cost']

      # Junos "show route protocol ospf": what is in the kernel.
      def junos_fib(f)
        off = fib_off(f)
        return off if off
        rows = f['routes']
        active = rows.count { |r| r['have'] }
        name = f['table'] == 254 ? 'inet.0' : "table #{f['table']}"
        dests = rows.map { |r| r['prefix'] }.uniq.size
        out = ["#{name}: #{dests} destinations, #{rows.size} routes (#{active} active, 0 holddown, 0 hidden)",
               '+ = Active Route, - = Last Active, * = Both', '']
        rows.each do |r|
          inkernel = !r['have'].nil?
          pref = %w[ext1 ext2].include?(r['path_type']) ? 150 : 10
          metric = fib_metric(r)
          out << format('%-18s %s[OSPF/%d]%s%s', r['prefix'], inkernel ? '*' : ' ', pref, metric ? " metric #{metric}" : '',
                        kernel_metric_note(f, r))
          (r['have'] || r['want'] || []).each_with_index do |h, i|
            out << format('%20s%s  to %s via %s', '', i.zero? && inkernel ? '>' : ' ', h['gateway'], h['interface'])
          end
          problem = fib_problem(r)
          out << "                    #{problem}" if problem
        end
        out.join("\n")
      end

      # IOS "show ip route ospf": what is in the kernel. Anything that does
      # not match is listed after the table.
      def ios_fib(f)
        off = fib_off(f)
        return "% #{off}" if off
        out = ['Codes: O - OSPF, IA - OSPF inter area, E1 - OSPF external type 1, E2 - OSPF external type 2', '']
        notes = []
        f['routes'].each do |r|
          problem = fib_problem(r)
          notes << "% #{r['prefix']} #{problem}" if problem
          hops = r['have'] or next
          code = IOS_CODES.fetch(r['path_type'].to_s, 'O')
          lead = format('%-8s %s ', code, r['prefix'])
          metric = fib_metric(r) || '-'
          hops.each_with_index do |h, i|
            out << "#{i.zero? ? lead : ' ' * lead.size}[110/#{metric}] via #{h['gateway']}, #{h['interface']}" \
                   "#{i.zero? ? kernel_metric_note(f, r) : ''}"
          end
        end
        out << '' unless notes.empty?
        (out + notes).join("\n")
      end

      # The kernel metric, when it is not the configured one (a metric
      # change under way, routes held from before a restart). A TI-LFA
      # backup says so, with the labels it pushes, and a route on its
      # repair until SPF moves it (docs/design/ti-lfa-repair-on-detection.md).
      def kernel_metric_note(f, r)
        if r['repair']
          labels = (r['want'] || r['have'] || []).flat_map { Array(_1['label']) }
          return ", TI-LFA repair until SPF#{labels.empty? ? '' : ", push #{labels.join('/')}"}"
        end
        if r['backup']
          labels = (r['have'] || r['want'] || []).flat_map { _1['labels'] || [] }
          return ", TI-LFA backup, kernel metric #{r['metric']}#{labels.empty? ? '' : ", push #{labels.join('/')}"}"
        end
        r['metric'] && r['metric'] != f['metric'] ? ", kernel metric #{r['metric']}" : ''
      end

      def fib_summary(k)
        return 'unknown' unless k
        return 'routes not installed (no-install)' unless k['install']
        return "routes not installed: #{k['error']}" if k['error'] || k['installed'].nil?
        s = "#{k['installed']} routes installed, protocol #{k['protocol']}, table #{k['table']}"
        s += ", #{k['failed']} refused" if k['failed'].to_i.positive?
        s += ", #{k['held']} held from before a restart" if k['held'].to_i.positive?
        s
      end

      # ---- SPF ----

      def junos_spf(s)
        return 'OSPF is not configured' unless s['configured']
        st = s['settings']
        out = ["SPF runs: #{s['runs']}, state: #{s['state'].tr('_', ' ')}, routes: #{s['routes']}, " \
               "next run: #{s['next_run_in'] ? "in #{(s['next_run_in'] * 1000).round} ms" : 'none'}",
               "Back-off (RFC 8405): initial #{st['initial']} ms, short #{st['short']} ms, long #{st['long']} ms, " \
               "learn #{st['learn']} ms, holddown #{st['holddown']} ms", '',
               format('%5s %-23s %8s %9s %8s %6s  %-11s %s', 'Run', 'When', 'Wait ms', 'SPF ms', 'FIB ms', 'Routes', 'Changes', 'Trigger')]
        s['log'].each do |x|
          out << format('%5s %-23s %8s %9.3f %8s %6d  %-11s %s', x['run'], x['time'].sub('T', ' ').sub('Z', ''), ms(x['wait_ms']),
                        x['duration_ms'], ms(x['fib_ms']), x['routes'], "+#{x['added']} ~#{x['changed']} -#{x['removed']}",
                        x['reasons'].map { |y| [y['kind'], y['detail']].compact.join(' ') }.join(', '))
        end
        out.join("\n")
      end

      def ms(v) = v.nil? ? '-' : format('%.1f', v)

      # "show ospf log run N": one run, its triggers and route changes.
      def spf_run(s)
        return 'OSPF is not configured' unless s['configured']
        x = s['log'].first or return 'No such SPF run: the log keeps the last 100'
        out = ["SPF run #{x['run']} at #{x['started_at'].sub('T', ' ').sub('Z', '')}, #{x['delay'] || 'no'} delay",
               "  waited #{ms(x['wait_ms'])} ms after the first trigger, computed in #{format('%.3f', x['duration_ms'])} ms, " \
               "kernel in #{ms(x['fib_ms'])} ms",
               "  #{x['routes']} routes: +#{x['added']} ~#{x['changed']} -#{x['removed']}", '', 'Triggers']
        x['reasons'].each do |r|
          what = [r['kind'], r['detail']].compact.join(' ')
          what += " seq #{r.dig('lsa', 'seq')}" if r['lsa']
          src = r['source'] || {}
          from = case src['source']
                 when 'neighbor' then "flooded by #{src['router_id']} on #{src['interface']}"
                 when 'neighbor state' then "neighbor #{src['router_id']} #{src['from']} -> #{src['to']}"
                 when 'interface' then "interface #{src['interface']} #{[src['from'], src['to']].compact.join(' -> ')}"
                 when nil then nil
                 else src['source']
                 end
          out << "  #{r['at']&.sub('T', ' ')&.sub('Z', '')}  #{what}#{from ? ", #{from}" : ''}"
        end
        unless x['prefixes'].empty?
          out << '' << 'Route changes'
          x['prefixes'].each { |p| out << "  #{p}" }
          out << "  and #{x['more']} more" if x['more'].to_i.positive?
        end
        out.join("\n")
      end

      SPF_CODES = { 'router' => 'R', 'network' => 'N', 'summary' => 'SN', 'asbr_summary' => 'SA', 'external' => 'X',
                    'nssa' => 'X7', 'maxage' => 'MAXAGE', 'interface' => 'IF', 'neighbor' => 'NBR', 'area' => 'AREA',
                    'stop' => 'STOP', 'manual' => 'CLEAR', 'more' => '+' }.freeze

      # "show ip ospf statistics"
      def ios_spf(s, router_id)
        return '%OSPF: not configured' unless s['configured']
        out = ['', "            OSPF Router with ID (#{router_id}) (Process ID 1)", '',
               "  SPF algorithm executed #{s['runs']} times", '',
               '  SPF calculation time',
               format('%-10s %-8s %-7s %-10s %s', 'Delta T', 'Total', 'Routes', 'Changes', 'Reason')]
        s['log'].reverse_each do |x|
          codes = x['reasons'].map { |y| SPF_CODES.fetch(y['kind'], y['kind']) }.uniq
          out << format('%-10s %-8s %-7d %-10s %s', duration(x['ago']), x['duration_ms'].round, x['routes'],
                        "+#{x['added']} ~#{x['changed']} -#{x['removed']}", codes.join(', '))
        end
        out.join("\n")
      end

      # ---- log and statistics ----

      def log(rows)
        rows.map { |e| "#{e['time'].sub('T', ' ').sub('Z', '')} #{e['interface'] ? "#{e['interface']} " : ''}#{e['message']}" }.join("\n")
      end

      def statistics(stats)
        kinds = %w[hello dd ls_request ls_update ls_ack]
        out = []
        stats.each do |name, s|
          out << "Interface #{name}"
          out << format('  %-12s %10s %10s', 'Packet', 'Sent', 'Received')
          kinds.each { |k| out << format('  %-12s %10d %10d', k, s["tx_#{k}"] || 0, s["rx_#{k}"] || 0) }
          drops = s.select { |k, _| k.start_with?('drop_') }
          out << "  Dropped: #{drops.map { |k, v| "#{k.delete_prefix('drop_')} #{v}" }.join(', ')}" unless drops.empty?
        end
        out.join("\n")
      end

      # ---- segment routing ----

      def block(b) = b ? "#{b['start']}-#{b['start'] + b['size'] - 1}" : '-'

      # "show ospf segment-routing": the same table in both styles.
      def segment_routing(sr)
        return 'Segment routing is off' unless sr['enabled']
        out = ["SRGB #{sr['srgb'].map { block(_1) }.join(', ')}, SRLB #{block(sr['srlb'])}", '', 'Adj-SIDs:']
        out << format('  %-8s %-10s %-15s %-15s %s', 'Label', 'Interface', 'Neighbor', 'Address', 'LAN')
        sr['adj_sids'].each do |a|
          out << format('  %-8d %-10s %-15s %-15s %s', a['label'], a['interface'], a['neighbor'], a['address'], a['lan'] ? 'yes' : 'no')
        end
        out += ['', 'SR routers:']
        out << format('  %-10s %-15s %-14s %-14s %-10s %s', 'Area', 'Router ID', 'SRGB', 'SRLB', 'Algorithm', 'Node-SID')
        sr['nodes'].each do |n|
          sid = n['node_sid'] && "#{n['node_sid']['index']} (#{n['node_sid']['label'] || '-'}) #{n['node_sid']['prefix']}"
          out << format('  %-10s %-15s %-14s %-14s %-10s %s', n['area'], "#{n['router_id']}#{n['self'] ? '*' : ''}",
                        n['srgb'].map { block(_1) }.join(','), block(n['srlb']), n['algorithms'].join(','), sid || '-')
        end
        sr['findings'].each { |f| out << "Finding: #{f['subject']}: #{f['detail']}" }
        out.join("\n")
      end

      # "show mpls label": one line per next hop. Algo: 0, or the
      # flexible algorithm the label is for.
      def labels(rows)
        return 'No labels' if rows.empty?
        out = [format('%-8s %-6s %-11s %-5s %-19s %-10s %-15s %s', 'Label', 'Op', 'Kind', 'Algo', 'FEC', 'Interface',
                      'Next hop', 'Out')]
        rows.each do |r|
          hops = r['next_hops'].empty? ? [{}] : r['next_hops']
          hops.each_with_index do |h, i|
            out << format('%-8s %-6s %-11s %-5s %-19s %-10s %-15s %s', i.zero? ? r['label'] : '', i.zero? ? r['op'] : '',
                          i.zero? ? r['kind'] : '', i.zero? ? r['algorithm'] || 0 : '', i.zero? ? r['fec'] : '',
                          h['interface'] || '-', h['address'] || '-',
                          h['label'] == 3 ? 'pop' : (h['label'] || '-'))
          end
        end
        out.join("\n")
      end

      # ---- flex-algo ----

      def list_or_dash(a) = a.nil? || a.empty? ? '-' : a.join(' ')

      # "show ospf flex-algorithm": per area and algorithm, whether ospfd
      # takes part and why not, the winning definition, the candidates.
      def junos_flex_algo(data)
        rows = data['algorithms']
        return 'No flexible algorithm configured' if rows.empty?
        out = []
        rows.each do |r|
          state = r['participating'] ? 'taking part' : "not taking part, #{r['reason']}"
          out << '' unless out.empty?
          out << "Flex-algorithm #{r['algorithm']}, area #{r['area']}: #{state}"
          if (w = r['winner'])
            out << "  Winner #{w['router_id']}#{w['self'] ? ' (self)' : ''}, #{w['scope']} scope, priority #{w['priority']}, " \
                   "metric #{w['metric_type']}, calculation #{w['calc_type']}"
            out << "  Exclude any #{list_or_dash(w['exclude_any'])}; include any #{list_or_dash(w['include_any'])}; " \
                   "include all #{list_or_dash(w['include_all'])}; exclude SRLG #{list_or_dash(w['exclude_srlg'])}; " \
                   "flags #{list_or_dash(w['flags'])}"
            out << "  Candidates #{r['candidates'].map { "#{_1['router_id']} (#{_1['priority']})" }.join(', ')}"
          end
          flex_paths(r, out)
          r['findings'].each { |f| out << "  Finding: #{f['subject']}: #{f['detail']}" }
        end
        out.join("\n")
      end

      # An algorithm's routes, each with its label, and its pruned links.
      def flex_paths(r, out)
        (r['routes'] || []).each do |x|
          hops = x['next_hops'].map { [_1['address'], _1['interface']].compact.join(' ') }.join(', ')
          out << "  Route #{x['prefix']} metric #{x['metric']}, index #{x['index']}, label #{x['label'] || '-'}, via #{hops}"
        end
        (r['pruned'] || []).each do |x|
          out << "  Pruned #{x['router_id']} #{x['link_type']} link #{x['link_id']} data #{x['link_data']}: #{x['rule']}"
        end
      end

      # "show ip ospf flex-algo": the same, by area.
      def ios_flex_algo(data)
        rows = data['algorithms']
        return 'No flexible algorithm configured' if rows.empty?
        out = []
        rows.group_by { _1['area'] }.each do |area, list|
          out << '' unless out.empty?
          out << "Area #{area}"
          list.each do |r|
            out << " Flex-Algo #{r['algorithm']}: #{r['participating'] ? 'participating' : "not participating (#{r['reason']})"}"
            if (w = r['winner'])
              out << "  Winner FAD from #{w['router_id']}#{w['self'] ? ' (this router)' : ''}, priority #{w['priority']}, " \
                     "metric type #{w['metric_type']}, calculation type #{w['calc_type']}"
              out << "  Exclude-any #{list_or_dash(w['exclude_any'])}, include-any #{list_or_dash(w['include_any'])}, " \
                     "include-all #{list_or_dash(w['include_all'])}, exclude SRLG #{list_or_dash(w['exclude_srlg'])}, " \
                     "flags #{list_or_dash(w['flags'])}"
              out << "  FADs from #{r['candidates'].map { "#{_1['router_id']} (priority #{_1['priority']})" }.join(', ')}"
            end
            flex_paths(r, out)
            r['findings'].each { |f| out << "  Finding: #{f['subject']}: #{f['detail']}" }
          end
        end
        out.join("\n")
      end

      # ---- TI-LFA ----

      # "show ospf backup coverage", "show ip ospf fast-reroute
      # prefix-summary": per area, each protected interface, per
      # algorithm (docs/design/ti-lfa-flex-algo.md).
      def ti_lfa(t, style = :junos)
        return 'TI-LFA is off' unless t['enabled']
        out = ["TI-LFA, at most #{t['maximum_labels']} labels; " \
               "backups #{t['kernel'] ? 'in the kernel' : 'computed, not installed'}"]
        out.concat(style == :ios ? ios_hold(t) : junos_hold(t))
        widths = [10, 22, 5, -4, -9, -5, -8, 0]
        t['areas'].each do |area, a|
          out << '' << "Area #{area}: #{a['trees']} trees, #{ms(a['milliseconds'])} ms"
          out << row(%w[Interface Neighbor Mode Algo Protected ECMP Fallback Unprotected], widths)
          a['protecting'].each do |p|
            why = p['unprotected'].map { |k, v| "#{v} #{k}" }.join(', ')
            out << row([p['interface'], p['neighbor'], p['mode'], p['algorithm'] || 0, p['protected'], p['ecmp'], p['fallback'],
                        why.empty? ? '-' : why], widths)
          end
        end
        out.join("\n")
      end

      # The hold, docs/design/ti-lfa-hold.md: Junos's microloop-avoidance
      # post-convergence-path, its local case.
      def junos_hold(t)
        return [] unless (d = t['hold_delay_ms'])

        out = ["Microloop avoidance: post-convergence-path, delay #{d} ms (local link down only)"]
        h = t['hold'] or return out
        n = h['routes'].values.sum
        f = h['failure']
        what = "#{n} route#{n == 1 ? '' : 's'}, failure #{f['interface']} #{f['neighbor']} (#{f['mode']})"
        out << if h['state'] == 'holding'
                 "  Holding #{what} on the repair, #{format('%.3f', h['remaining_ms'] / 1000.0)} s left"
               else
                 "  Hold ended (#{h['reason']}): #{what}, waiting for SPF"
               end
      end

      def ios_hold(t)
        return [] unless (d = t['hold_delay_ms'])

        out = ["Microloop avoidance: enabled, post-convergence path, delay #{d} msec, local link down"]
        h = t['hold'] or return out
        n = h['routes'].values.sum
        f = h['failure']
        out << if h['state'] == 'holding'
                 "  Holding #{n} prefixes on the repair after #{f['interface']} #{f['neighbor']} down, " \
                   "#{h['remaining_ms']} msec remaining"
               else
                 "  Hold stopped (#{h['reason']}) after #{f['interface']} #{f['neighbor']} down, #{n} prefixes wait for SPF"
               end
      end

      # "show ospf backup spf", "show ip ospf rib": each route TI-LFA
      # covers, with its backup, or why it has none.
      def backups(data)
        rows = data['routes'].select { _1['backup'] || _1['unprotected'] }
        return 'No route has a TI-LFA backup' if rows.empty?
        widths = [18, 15, 10, 20, 0]
        out = [row(['Prefix', 'Backup via', 'Interface', 'Labels', 'Repair'], widths)]
        rows.each do |r|
          b = r['backup']
          out << if b.nil? then row([r['prefix'], "unprotected: #{r['unprotected']}"], [18, 0])
                 elsif b['ecmp'] then row([r['prefix'], 'another primary next hop (ECMP)'], [18, 0])
                 else
                   labels = b['labels'].empty? ? '-' : b['labels'].join(' ')
                   repair = "#{b['case']}, P #{b['p']}, Q #{b['q']}#{b['exit'] ? ", exit #{b['exit']}" : ''}" \
                            "#{b['fallback'] ? ', fallback' : ''}#{b['algorithm'] ? ", algorithm #{b['algorithm']}" : ''}"
                   row([r['prefix'], b['address'], b['interface'], labels, repair], widths)
                 end
          out << "  path #{b['path'].join(' ')}" if b && b['path']
        end
        out.join("\n")
      end

      # ---- timers ----

      def timers(data)
        widths = [16, 34, -9, -12, -6]
        out = [row(%w[Timer Owner Due Interval Fired], widths)]
        data['timers'].each do |t|
          due = t['armed'] ? format('%.3fs', t['due_in']) : 'idle'
          interval = t['interval'] ? "#{t['periodic'] ? 'every ' : ''}#{t['interval']}s" : ''
          out << row([t['name'], timer_owner(t['owner']), due, interval, t['fired']], widths)
        end
        unless data['near_maxage'].to_a.empty?
          out << '' << 'LSAs near MaxAge'
          data['near_maxage'].each { |l| out << "  type #{l['type']} #{l['ls_id']} #{l['advr']} age #{l['age']}, MaxAge in #{l['max_age_in']}s" }
        end
        out.join("\n")
      end

      def timer_owner(o)
        case o['kind']
        when 'interface' then "interface #{o['interface']}"
        when 'neighbor' then "neighbor #{o['router_id']} on #{o['interface']}"
        when 'lsa' then "LSA #{o['type']} #{o['ls_id']} #{o['advr']}"
        else o['kind'].to_s
        end
      end

      # ---- helpers ----

      def row(cells, widths)
        cells.zip(widths).map do |c, w|
          next c.to_s if w.nil? || w.zero?
          w.negative? ? c.to_s.rjust(-w) : c.to_s.ljust(w)
        end.join(' ').rstrip
      end

      def cap(s) = s.to_s.split('_').map(&:capitalize).join('-').sub('Two-Way', '2Way')

      def duration(secs)
        s = secs.to_i
        d, s = s.divmod(86_400)
        h, s = s.divmod(3600)
        m, s = s.divmod(60)
        d.positive? ? format('%dd %02d:%02d:%02d', d, h, m, s) : format('%02d:%02d:%02d', h, m, s)
      end

      def clock(secs)
        return '-' if secs.nil?
        duration(secs)
      end

      def mask(len) = [len.zero? ? 0 : (0xffff_ffff << (32 - len)) & 0xffff_ffff].pack('N').unpack('C4').join('.')

      def ip(s) = s.to_s.split('.').map(&:to_i)

      # IOS shows area 0.0.0.N as N.
      def ios_area(a)
        n = ip(a).inject(0) { |acc, o| (acc << 8) | o }
        n < 256 * 256 * 256 ? n.to_s : a
      end
    end
  end
end
