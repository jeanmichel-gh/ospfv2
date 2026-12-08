# frozen_string_literal: true

require_relative 'ti_lfa_lab'

# TI-LFA's inter-area and external entries (Fault::TI_LFA_AREAS) on real
# routers (docs/design/ti-lfa-inter-area.md, step 7b): TiLfaLab with an
# area per link, so ABRs and ASBRs are real routers. Numbered as
# TiLfaLab numbers: system N has router ID and loopback 10.255.0.N, index
# N, the SRGB 16000 + 1000 N, as Fault.ti_lfa_area_systems orders them.
# A loopback is in Fault.ti_lfa_area_loopback's area. A stub is a dummy
# interface, passive. Externals and virtual links are the core runner's
# (core_runner.rb). FRR may be any system with no externals.
#
#   lab = TiLfaAreaLab.new('ta1', :ti_lfa_ia_one_abr).start
#   lab.settled_repair # => { exit: 'B', first_hop: 'C', labels: [20003, 19005] }
#   lab.stop
class TiLfaAreaLab < TiLfaLab
  def initialize(prefix, name, frr: [], sender: false) # rubocop:disable Lint/MissingSuper
    @prefix = prefix
    @frr = Array(frr).map(&:to_s)
    @sender = sender
    @name = name.to_sym
    @entry = OSPFv2::Fault.ti_lfa_area_entry(@name)
    @topology = @entry[:topology]
    @systems = OSPFv2::Fault.ti_lfa_area_systems(@entry)
    @dir = Dir.mktmpdir("ospfv2-#{prefix}")
    @pids = {}
    bad = @frr.select { externals(_1).any? }
    raise "#{@name}: FRR as #{bad.join(', ')}, which have externals" unless bad.empty?
  end

  def destination_prefix = @entry[:route]
  def externals(name) = Array((@topology[:externals] || {})[name])
  def stubs(name) = Array((@topology[:stubs] || {})[name])
  def virtual_links(name) = Array(@topology[:virtual_links]).filter_map { |a, b, t| [a == name ? b : a, t] if [a, b].include?(name) }
  def area_s(area) = OSPFv2::Core::Addr.to_s(area.to_i)
  def loopback_area(name) = OSPFv2::Fault.ti_lfa_area_loopback(@entry, name)

  # Each link's area, as a dotted quad, by its index.
  def link_area(index) = area_s(@topology[:links][index][3] || 0)

  def interfaces(name)
    count = Hash.new(0)
    links.filter_map do |a, b, m, i|
      next unless [a, b].include?(name)

      peer = a == name ? b : a
      n = count[peer] += 1
      host = a == name ? 1 : 2
      Iface.new(name: n == 1 ? "to#{peer}" : "to#{peer}#{n}", address: "10.1.#{(4 * i) / 256}.#{((4 * i) % 256) + host}/30",
                type: 'p2p', cost: m, priority: 1, peer: peer, n: n, area: link_area(i))
    end
  end

  # The PLR's interface to the failed neighbor.
  def ti_lfa_interfaces
    to = (@entry[:failure] - [plr]).first
    f = interfaces(plr).find { _1.peer == to } or raise "#{@name}: no interface of #{plr} to #{to}"
    { f.name => 'link' }
  end

  # Full neighbors wanted: one per link, and each virtual link full.
  def full_wanted(name) = interfaces(name).size

  def unsettled
    out = {}
    @systems.each do |s|
      st = state(s)
      up = Array(st['neighbors']).count { _1['state'].to_s == 'full' }
      out["#{s} full"] = "#{up} of #{full_wanted(s)}" if up < full_wanted(s)
      next if frr?(s)

      vl = Array(st['virtual_links']).count { _1['full'] }
      out["#{s} virtual links"] = "#{vl} of #{virtual_links(s).size}" if vl < virtual_links(s).size
    end
    routes = state(plr)['routes'] || {}
    missing = ((@systems - [plr]).map { "#{router_id(_1)}/32" } + [destination_prefix]) - routes.keys
    out['missing routes'] = missing unless missing.empty?
    short = short_router_lsas
    out['short router-LSAs'] = short unless short.empty?
    out['SPF pending at the PLR'] = true if state(plr)['spf_pending']
    out
  end

  # Each system and area whose router-LSA, in the databases the core
  # systems hold, has fewer links to a router than the system has
  # interfaces in that area: { "name area" => "links of interfaces" }.
  def short_router_lsas
    held = Hash.new(0)
    (@systems - @frr).each do |viewer|
      (state(viewer)['lsas'] || {}).each do |area, list|
        list.each do |hex|
          lsa = OSPFv2::Core::Lsa.parse([hex].pack('H*'))
          next unless lsa.type == 1

          key = [area, lsa.advr]
          held[key] = [held[key], lsa.router_links.count { _1.type == 1 }].max
        end
      end
    end
    @systems.each_with_object({}) do |s, out|
      interfaces(s).group_by(&:area).each do |area, list|
        have = held[[area, OSPFv2::Core::Addr.to_i(router_id(s))]]
        out["#{s} #{area}"] = "#{have} of #{list.size}" if have < list.size
      end
    end
  end

  # The core PLR's backup of the entry's route, as the entry writes it:
  # { exit:, first_hop:, labels: }, or { unprotected: reason }, or {
  # ecmp: true }; nil before there is one. FRR's is TiLfaLab's.
  def plr_repair
    return frr_repair if frr?(plr)

    b = (state(plr)['ti_lfa'] || {})[destination_prefix] or return nil
    return { ecmp: true } if b['ecmp']
    return { unprotected: b['unprotected'].to_sym } if b['unprotected']

    f = interfaces(plr).find { _1.name == b['interface'] } or return nil
    { exit: @systems.find { router_id(_1) == b['exit'] } || b['exit'], first_hop: f.peer, labels: b['labels'] }
  end

  # Whether an FRR PLR holds the Prefix-SID of each system in its areas.
  def frr_sr_whole?
    return true unless frr?(plr)

    mine = interfaces(plr).map(&:area)
    near = @systems.select { |s| interfaces(s).any? { mine.include?(_1.area) } }
    nodes = Array(frr_json(plr, 'show ip ospf database segment-routing')['srNodes'])
    near.all? { |s| nodes.any? { _1['routerID'] == router_id(s) && Array(_1['extendedPrefix']).any? } }
  end

  private

  def start_core(name)
    n = number(name)
    ifaces = interfaces(name).map do |f|
      { name: f.name, address: f.address, type: f.type, cost: f.cost, priority: f.priority, hello: HELLO, dead: DEAD,
        area: f.area }
    end
    ifaces << { name: 'lo', address: "#{router_id(name)}/32", passive: true, area: area_s(loopback_area(name)) }
    add_stubs(name).each { |dev, prefix, area| ifaces << { name: dev, address: prefix, passive: true, area: area_s(area) } }
    cfg = { router_id: router_id(name), interfaces: ifaces, opaque: true,
            segment_routing: { srgb: [srgb(name), SRGB_SIZE], srlb: [srlb(name), SRLB_SIZE], index: n } }
    vls = virtual_links(name)
    cfg[:virtual_links] = vls.map { |peer, t| { neighbor: router_id(peer), transit_area: area_s(t) } } if vls.any?
    cfg[:externals] = externals(name) if externals(name).any?
    if name == plr
      cfg[:ti_lfa] = { interfaces: ti_lfa_interfaces, maximum_labels: @topology[:maximum_labels] }.compact
      cfg[:fib] = true if @sender
    end
    file = File.join(@dir, "#{name}.json")
    File.write(file, JSON.generate(cfg))
    @pids[name] = Process.spawn('ip', 'netns', 'exec', ns(name), RbConfig.ruby, "-I#{ROOT}/lib",
                                "#{ROOT}/test/support/core_runner.rb", file, state_file(name),
                                %i[out err] => [File.join(@dir, "#{name}.log"), 'a'])
  end

  # A dummy interface in +name+'s namespace for each of its stubs:
  # [[device, prefix, area]].
  def add_stubs(name)
    stubs(name).each_with_index.map do |(prefix, area), k|
      dev = "stub#{k}"
      sh "ip -n #{ns(name)} link add #{dev} type dummy"
      sh "ip -n #{ns(name)} addr add #{prefix} dev #{dev}"
      sh "ip -n #{ns(name)} link set #{dev} up"
      [dev, prefix, area]
    end
  end

  def start_frr(name)
    add_stubs(name)
    super
  end

  # FRR's configuration, as TiLfaLab's, with each interface in its area,
  # the stubs passive, and the virtual links.
  def frr_conf(name)
    ifaces = interfaces(name).map do |f|
      ["interface #{f.name}", " ip ospf area #{f.area}", " ip ospf cost #{f.cost}",
       " ip ospf hello-interval #{HELLO}", " ip ospf dead-interval #{DEAD}", ' ip ospf network point-to-point'].join("\n")
    end
    stubs(name).each_with_index { |(_, area), k| ifaces << "interface stub#{k}\n ip ospf area #{area_s(area)}\n ip ospf passive" }
    vls = virtual_links(name).map { |peer, t| " area #{area_s(t)} virtual-link #{router_id(peer)}" }
    <<~CONF
      hostname #{name}
      log file #{frr_run(name)}/frr.log informational
      #{ifaces.join("\n")}
      interface lo
       ip ospf area #{area_s(loopback_area(name))}
      router ospf
       ospf router-id #{router_id(name)}
       capability opaque
       router-info area
       segment-routing on
       segment-routing global-block #{srgb(name)} #{srgb(name) + SRGB_SIZE - 1} local-block #{srlb(name)} #{srlb(name) + SRLB_SIZE - 1}
       segment-routing prefix #{router_id(name)}/32 index #{number(name)}
      #{vls.join("\n")}
    CONF
  end
end
