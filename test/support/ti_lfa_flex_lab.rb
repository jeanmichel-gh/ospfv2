# frozen_string_literal: true

require_relative 'ti_lfa_lab'

# TI-LFA per algorithm (docs/design/ti-lfa-flex-algo.md, step 8b) on real
# routers: the ti_lfa_fa_* entries of Fault::FLEX_ALGO_TOPOLOGIES, the
# core at every system, in network namespaces. TiLfaLab with the flex
# catalog's numbering, which is TiLfaLab's: system N has router ID and
# loopback 10.255.0.N, Prefix-SID index N for algorithm 0 and 100 + N for
# FLEX_ALGO, the SRGB 16000 + 1000 N. Each system takes part in
# FLEX_ALGO unless the topology says not, with the entry's FAD, and its
# links' attributes (affinity, delay) as the entry gives them. S, the
# PLR, protects its link to the entry's failure, or that router.
#
#   lab = TiLfaFlexLab.new('tf1', :ti_lfa_fa_constraint).start
#   lab.settled_repair # => { flex: { via: 'B', labels: [21103] }, zero: { via: 'A', labels: [20003] } }
#   lab.stop
#
# sender: true adds the host H behind S (TiLfaLab), and puts every
# system's routes and label routes in its kernel, with MPLS input on
# each interface, so a labelled packet goes the whole way to D.
# hold_spf: true gives S RFC 8405's delays of HELD_SPF, and every system
# its link watch, so a lost carrier takes the repair at once while S's
# SPF waits.
class TiLfaFlexLab < TiLfaLab
  K = OSPFv2::Fault::FLEX_ALGO
  HELD_SPF = { initial: 30, short: 30, long: 30 }.freeze

  def initialize(prefix, name, sender: false, hold_spf: false) # rubocop:disable Lint/MissingSuper
    @prefix = prefix
    @frr = []
    @sender = sender
    @hold_spf = hold_spf
    @name = name.to_sym
    @entry = OSPFv2::Fault.flex_algo_topology(@name)
    raise ArgumentError, "#{@name} is no TI-LFA entry" unless @entry[:expect][:ti_lfa]

    @topology = @entry[:topology]
    @systems = OSPFv2::Fault.flex_algo_systems(@name)
    @dir = Dir.mktmpdir("ospfv2-#{prefix}")
    @pids = {}
  end

  def plr = 'S'
  def destination_prefix = "#{router_id('D')}/32"
  def want = @entry[:expect][:ti_lfa]

  # Each point-to-point link: [a, b, metric, index].
  def links = @topology[:links].each_with_index.map { |(a, b, m), i| [a, b, Integer(m), i] }

  # The interfaces of +name+: TiLfaLab's, with a network's member as the
  # flex catalog writes it, [router, metric, attributes].
  def interfaces(name)
    count = Hash.new(0)
    out = links.filter_map do |a, b, m, i|
      next unless [a, b].include?(name)

      peer = a == name ? b : a
      n = count[peer] += 1
      Iface.new(name: n == 1 ? "to#{peer}" : "to#{peer}#{n}", address: link_address(i, a == name ? 1 : 2),
                type: 'p2p', cost: m, priority: 1, peer: peer, n: n)
    end
    lans.each_with_index do |(lan, l), j|
      m = l[:members].index { _1.first == name } or next
      out << Iface.new(name: "lan#{lan}", address: "10.200.#{j}.#{m + 1}/24", type: 'broadcast',
                       cost: l[:members][m][1], priority: l[:dr] == name ? 1 : 0, peer: lan, n: 1)
    end
    out
  end

  def link_address(index, host) = "10.1.#{(4 * index) / 256}.#{((4 * index) % 256) + host}/30"

  # +name+'s link attributes by interface: a's on link i, b's the same
  # unless the link gives b's back; a member's on its network.
  def link_attributes(name)
    out = {}
    @topology[:links].each_with_index do |(a, b, _, there, back), i|
      next unless [a, b].include?(name)

      at = a == name ? there : (back || there)
      f = interfaces(name).find { _1.address == link_address(i, a == name ? 1 : 2) }
      out[f.name] = at unless at.nil? || at.empty?
    end
    lans.each do |lan, l|
      member = l[:members].find { _1.first == name } or next
      out["lan#{lan}"] = member[2] unless member[2].nil? || member[2].empty?
    end
    out
  end

  # +name+'s flex-algo statements, as the unit tests give them.
  def flex_algo(name)
    return {} if Array(@topology[:not_taking_part]).include?(name)

    f = @entry[:fads][name]
    definition = f && { metric_type: f.fetch(:metric_type, 0), priority: f.fetch(:priority),
                        exclude_any: f.fetch(:exclude_any, []), include_any: f.fetch(:include_any, []),
                        include_all: f.fetch(:include_all, []), exclude_srlg: f.fetch(:exclude_srlg, []) }
    index = Array(@topology[:no_flex_sid]).include?(name) ? nil : 100 + number(name)
    { K => { participate: true, definition: definition, index: index } }
  end

  # S's interface to the failure: its link to that router, or its
  # network whose DR it is.
  def ti_lfa_interfaces
    f = interfaces(plr).find { |i| i.type == 'broadcast' ? lans[i.peer][:dr] == want[:failure] : i.peer == want[:failure] }
    raise "#{@name}: no interface of #{plr} to #{want[:failure]}" unless f

    { f.name => want[:mode].to_s }
  end

  # TiLfaLab's, and S's tree for FLEX_ALGO reaching D, with a backup for
  # it.
  def unsettled
    out = super
    flex = state(plr).dig('flex', K.to_s) || {}
    out["#{K}'s route to D"] = 'missing' unless (flex['routes'] || {}).key?(destination_prefix)
    out["#{K}'s backup for D"] = 'missing' unless (flex['ti_lfa'] || {}).key?(destination_prefix)
    out
  end

  # S's backups of D's label routes, as the entry writes them: { flex:,
  # zero: }, each { via:, labels: } or { unprotected: reason }; nil
  # before both are there.
  def plr_repair
    st = state(plr)
    flex = st.dig('flex', K.to_s, 'ti_lfa', destination_prefix) or return nil
    zero = (st['ti_lfa'] || {})[destination_prefix] or return nil
    { flex: view(flex), zero: view(zero) }
  end

  # The entry's expectation with each Adj-SID's label read from its
  # owner, as plr_repair gives it.
  def expected
    w = want
    { flex: wanted(w[:flex]), zero: wanted(w[:zero]) }
  end

  # A state of +name+ taken after +moment+, a CLOCK_MONOTONIC reading:
  # the core runner stamps each state on its loop thread when it reads
  # it, so its SPF fields are from after that moment, whenever the file
  # was written.
  def state_after(name, moment, timeout = 5)
    got = nil
    wait_for(timeout) { (got = state(name))['sampled_at'].to_f > moment } or
      raise "#{name} took no state after #{moment} in #{timeout} s"
    got
  end

  # The in-label of D's SID for FLEX_ALGO at S.
  def flex_in_label = state(plr).dig('flex', K.to_s, 'in_labels', destination_prefix)

  # The label route for +label+ in +name+'s kernel, one line, without its
  # protocol, which iproute2 names from the host's rt_protos.
  def kernel_label_route(name, label) = `ip -n #{ns(name)} -f mpls route show #{label}`.strip.sub(/ proto \S+\z/, '')

  # IcmpInEchos in +name+'s kernel: echo requests it took in.
  def in_echos(name)
    head, values = `ip netns exec #{ns(name)} cat /proc/net/snmp`.lines.select { _1.start_with?('Icmp:') }
    head.split.zip(values.split).to_h.fetch('InEchos').to_i
  end

  # An ICMP echo request from H to D's loopback under +label+, as a
  # frame's [ether_type, payload]. The label's TTL is 64, bottom of
  # stack; the IP TTL 64.
  def echo_frame(label, seq)
    icmp = [8, 0, 0, 0x8b, seq].pack('CCnnn') + "ti-lfa #{K} #{seq}".b
    icmp[2, 2] = [checksum(icmp)].pack('n')
    src = OSPFv2::Core::Addr.to_i('10.9.0.2')
    dst = OSPFv2::Core::Addr.to_i(router_id('D'))
    ip = [0x45, 0, 20 + icmp.bytesize, seq, 0, 64, 1, 0, src, dst].pack('CCnnnCCnNN')
    ip[10, 2] = [checksum(ip)].pack('n')
    [0x8847, [(label << 12) | 0x100 | 64].pack('N') + ip + icmp]
  end

  # The labels of a captured MPLS frame, top first, and the IP packet's
  # protocol and destination under them; nil for anything else.
  def self.read_labelled(type, payload)
    return nil unless type == 0x8847

    labels = []
    loop do
      word = payload.byteslice(4 * labels.size, 4)&.unpack1('N') or return nil
      labels << (word >> 12)
      break if word.anybits?(0x100)
    end
    ip = payload.byteslice((4 * labels.size)..)
    { labels: labels, protocol: ip.getbyte(9), destination: OSPFv2::Core::Addr.to_s(ip.byteslice(16, 4).unpack1('N')) }
  end

  private

  def checksum(octets)
    octets += "\0" if octets.bytesize.odd?
    sum = octets.unpack('n*').sum
    sum = (sum & 0xffff) + (sum >> 16) while sum > 0xffff
    ~sum & 0xffff
  end

  def view(b)
    return { ecmp: true } if b['ecmp']
    return { unprotected: b['unprotected'].to_sym } if b['unprotected']

    f = interfaces(plr).find { _1.name == b['interface'] } or return { interface: b['interface'] }
    hop = f.type == 'p2p' ? f.peer : lan_member(f.peer, b['gateway'])
    { via: hop, labels: b['labels'] }
  end

  def wanted(w)
    return w if w[:unprotected]

    { via: w[:via], labels: w[:labels].map { adj_label(_1) } }
  end

  # A label of the entry: a number, or { adj: [from, to, link] }, the
  # Adj-SID +from+ gave its adjacency to +to+ on link number +link+.
  def adj_label(label)
    return label if label.is_a?(Integer)

    from, to, link = label[:adj]
    a, = @topology[:links][link]
    f = interfaces(from).find { _1.address == link_address(link, a == from ? 1 : 2) }
    hit = Array(state(from)['adj_labels']).find { |ifname, rid, _| ifname == f.name && rid == router_id(to) }
    hit&.last or raise "#{from} has no Adj-SID to #{to} on #{f.name}"
  end

  def start_core(name)
    ifaces = interfaces(name).map do |f|
      { name: f.name, address: f.address, type: f.type, cost: f.cost, priority: f.priority, hello: HELLO, dead: DEAD,
        area: '0.0.0.0' }
    end
    ifaces << { name: 'lo', address: "#{router_id(name)}/32", passive: true, area: '0.0.0.0' }
    cfg = { router_id: router_id(name), interfaces: ifaces, opaque: true,
            segment_routing: { srgb: [srgb(name), SRGB_SIZE], srlb: [srlb(name), SRLB_SIZE], index: number(name),
                               link_attributes: link_attributes(name), flex_algo: flex_algo(name) } }
    cfg[:ti_lfa] = { interfaces: ti_lfa_interfaces } if name == plr
    cfg[:spf] = HELD_SPF if name == plr && @hold_spf
    cfg[:link_watch] = true if @hold_spf
    cfg[:fib] = true if @sender
    file = File.join(@dir, "#{name}.json")
    File.write(file, JSON.generate(cfg))
    @pids[name] = Process.spawn('ip', 'netns', 'exec', ns(name), RbConfig.ruby, "-I#{ROOT}/lib",
                                "#{ROOT}/test/support/core_runner.rb", file, state_file(name),
                                %i[out err] => [File.join(@dir, "#{name}.log"), 'a'])
  end

  # Every system's kernel forwards labels, as the PLR's does in
  # TiLfaLab: the packet goes past the repair's first hop to D. Reverse
  # path filtering off, since nothing routes back to H.
  def prepare_forwarding
    @systems.each do |s|
      n = ns(s)
      sh "ip netns exec #{n} sysctl -qw net.mpls.platform_labels=#{srgb(@systems.last) + SRGB_SIZE}"
      sh "ip netns exec #{n} sysctl -qw net.ipv4.ip_forward=1"
      names = interfaces(s).map(&:name) + (s == plr ? ['toH'] : [])
      names.each do |i|
        sh "ip netns exec #{n} sysctl -qw net.mpls.conf.#{i}.input=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{i}.ignore_routes_with_linkdown=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{i}.rp_filter=0"
      end
      %w[all default].each do
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{_1}.ignore_routes_with_linkdown=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{_1}.rp_filter=0"
      end
    end
  end
end
