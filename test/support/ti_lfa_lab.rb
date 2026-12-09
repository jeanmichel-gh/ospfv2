# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'rbconfig'
require 'ospfv2/fault'
require 'ospfv2/core'
require_relative 'frr_lab'

# A topology of TI-LFA's catalog (Fault::TI_LFA_TOPOLOGIES) on real
# routers (docs/design/ti-lfa.md, step 5): a network namespace per system,
# a veth pair per point-to-point link, a bridge per broadcast network, and
# the core in each (test/support/core_runner.rb), numbered as
# Fault.ti_lfa_area numbers them: system N has router ID and loopback
# 10.255.0.N with Node-SID index N, the SRGB 16000 + 1000 N, size 1000,
# and the SRLB 10000 + 100 N, size 100. Point-to-point link i joins 10.1.0.0/30 + 4 i, a at .1 and b at
# .2; network j is 10.200.j.0/24, its mth member at .m. The DR of a
# network has priority 1, its other members 0, so it is the DR.
# max_metric routers have every interface at 65535 (RFC 6987). The PLR
# runs TI-LFA on its interface to the failure. Needs root, and runs only
# with OSPFV2_FRR=1, as the FRR tests.
#
# frr: names the systems that run FRR's zebra and ospfd instead of the
# core (step 5b): the PLR, a bystander, or both. FRR turns TI-LFA on for
# the whole router, node-protection for a node failure. Each FRR system
# has its own pathspace, the system's namespace name.
#
#   lab = TiLfaLab.new('tl1', :ti_lfa_figure_1).start
#   lab.settled_repair # => { first_hop: 'N2', case: :p_and_q_apart, segments: [...] }
#   lab.stop
#
# X's interface toward Y is "toY", "toY2" for a second parallel link; its
# interface on network N is "lanN".
class TiLfaLab
  # A capture whose socket was not bound in time: no frames were missed
  # by forwarding, the capture never ran.
  class CaptureNotStarted < StandardError; end

  ROOT = FrrLab::ROOT
  BASE_SRGB = 16_000
  SRGB_SIZE = 1_000
  # Each system's SRLB its own, SRLB_BASE + SRLB_SIZE N, so an Adj-SID
  # label names one router: with one SRLB for all, the PLR's own Adj-SID
  # can be its first hop's to somewhere else, and FRR's repair on
  # ti_lfa_ecmp read as either, by the order labels were handed out
  # (2026-12-07). FRR takes two per adjacency; ti_lfa_too_deep's F has 33.
  SRLB_BASE = 10_000
  SRLB_SIZE = 100
  # Hellos every second, dead after 10: three dozen cores on a few CPUs
  # must not lose adjacencies while they flood.
  HELLO = 1
  DEAD = 10

  # One interface: its name, address/len, type, cost, priority, peer (a
  # system or a network), its number among its links to that peer, and
  # its area (TiLfaAreaLab; nil is the backbone).
  Iface = Struct.new(:name, :address, :type, :cost, :priority, :peer, :n, :area, keyword_init: true)

  attr_reader :entry, :systems, :dir

  def initialize(prefix, name, frr: [], sender: false)
    @prefix = prefix
    @frr = Array(frr).map(&:to_s)
    @sender = sender
    @name = name.to_sym
    @entry = OSPFv2::Fault.ti_lfa_topology(@name)
    @topology = @entry[:topology]
    @systems = OSPFv2::Fault.ti_lfa_systems(@name)
    @dir = Dir.mktmpdir("ospfv2-#{prefix}")
    @pids = {}
  end

  def plr = @entry[:plr]
  def frr?(name) = @frr.include?(name)
  def number(name) = @systems.index(name) + 1
  def router_id(name) = "10.255.0.#{number(name)}"
  def srgb(name) = BASE_SRGB + (SRGB_SIZE * number(name))
  def srlb(name) = SRLB_BASE + (SRLB_SIZE * number(name))
  def ns(name) = "#{@prefix}-#{name}"
  def lan_ns(lan) = "#{@prefix}-L#{lan}"
  def lans = @topology[:lans] || {}
  def max_metric?(name) = Array(@topology[:max_metric]).include?(name)

  # Each point-to-point link: [a, b, metric, index].
  def links = @topology[:links].each_with_index.map { |(a, b, m), i| [a, b, Integer(m), i] }

  # The interfaces of +name+, in the order of the topology.
  def interfaces(name)
    count = Hash.new(0)
    out = links.filter_map do |a, b, m, i|
      next unless [a, b].include?(name)

      peer = a == name ? b : a
      n = count[peer] += 1
      host = a == name ? 1 : 2
      Iface.new(name: n == 1 ? "to#{peer}" : "to#{peer}#{n}", address: "10.1.#{(4 * i) / 256}.#{((4 * i) % 256) + host}/30",
                type: 'p2p', cost: cost(name, m), priority: 1, peer: peer, n: n)
    end
    lans.each_with_index do |(lan, l), j|
      m = l[:members].index { _1.first == name } or next
      out << Iface.new(name: "lan#{lan}", address: "10.200.#{j}.#{m + 1}/24", type: 'broadcast',
                       cost: cost(name, l[:members][m].last), priority: l[:dr] == name ? 1 : 0, peer: lan, n: 1)
    end
    out
  end

  def cost(name, metric) = max_metric?(name) ? 0xffff : metric

  # The PLR's TI-LFA interfaces: the failure's link, or each link to the
  # failed neighbor, or its nth; a network's own interface. :link or :node.
  def ti_lfa_interfaces
    kind, target, more = @entry[:failure]
    mine = interfaces(plr)
    picked = if kind == :node && more then mine.select { _1.peer == more }
             elsif more then mine.select { _1.peer == target && _1.n == more }
             else mine.select { _1.peer == target }
             end
    raise "#{@name}: no interface of #{plr} for #{@entry[:failure].inspect}" if picked.empty?

    picked.to_h { [_1.name, kind.to_s] }
  end

  def start
    cleanup
    @systems.each do |s|
      sh "ip netns add #{ns(s)}"
      sh "ip -n #{ns(s)} link set lo up"
      sh "ip -n #{ns(s)} addr add #{router_id(s)}/32 dev lo"
    end
    links.each do |a, b, _, i|
      ia = interfaces(a).find { _1.address.start_with?("10.1.#{(4 * i) / 256}.#{((4 * i) % 256) + 1}/") }
      ib = interfaces(b).find { _1.address.start_with?("10.1.#{(4 * i) / 256}.#{((4 * i) % 256) + 2}/") }
      sh "ip link add #{ia.name} netns #{ns(a)} type veth peer name #{ib.name} netns #{ns(b)}"
      [[a, ia], [b, ib]].each do |s, f|
        sh "ip -n #{ns(s)} addr add #{f.address} dev #{f.name}"
        sh "ip -n #{ns(s)} link set #{f.name} up"
      end
    end
    lans.each_key do |lan|
      sh "ip netns add #{lan_ns(lan)}"
      sh "ip -n #{lan_ns(lan)} link add br0 type bridge"
      sh "ip -n #{lan_ns(lan)} link set br0 up"
      lans[lan][:members].each do |s, _|
        f = interfaces(s).find { _1.peer == lan }
        sh "ip link add #{f.name} netns #{ns(s)} type veth peer name m#{s} netns #{lan_ns(lan)}"
        sh "ip -n #{lan_ns(lan)} link set m#{s} master br0"
        sh "ip -n #{lan_ns(lan)} link set m#{s} up"
        sh "ip -n #{ns(s)} addr add #{f.address} dev #{f.name}"
        sh "ip -n #{ns(s)} link set #{f.name} up"
      end
    end
    prepare
    @systems.each { frr?(_1) ? start_frr(_1) : start_core(_1) }
    self
  end

  def stop
    cleanup
    FileUtils.rm_rf(@dir)
  end

  # The core's state file; for an FRR system, its neighbors and routes in
  # the same shape, read through vtysh.
  def state(name)
    return frr_state(name) if frr?(name)

    JSON.parse(File.read(state_file(name)))
  rescue Errno::ENOENT, JSON::ParserError
    {}
  end

  def wait_for(timeout = 60)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.5
    end
    true
  end

  # How many full neighbors +name+ has when the lab is whole: one per
  # point-to-point link; on a network, each other member for its DR, the
  # DR alone for the others (priority 0, so no BDR).
  def full_wanted(name)
    interfaces(name).sum do |f|
      next 1 if f.type == 'p2p'

      lans[f.peer][:dr] == name ? lans[f.peer][:members].size - 1 : 1
    end
  end

  # What keeps the lab from being whole: each router short of full
  # neighbors, each loopback the PLR has no route to, each router whose
  # router-LSA, as the PLR holds it, lacks some of its links, and an SPF
  # run due at the PLR. Its back-off can hold a run 5 s (RFC 8405's long
  # delay), longer than settled_repair's 3 s between readings, so two
  # readings of a repair computed before the last LSA agree. On a slow
  # runner, ti_lfa_too_deep's was read that way (CI, #106).
  def unsettled
    out = {}
    @systems.each do |s|
      up = Array(state(s)['neighbors']).count { _1['state'].to_s == 'full' }
      out["#{s} full"] = "#{up} of #{full_wanted(s)}" if up < full_wanted(s)
    end
    routes = state(plr)['routes'] || {}
    missing = (@systems - [plr]).map { "#{router_id(_1)}/32" } - routes.keys
    out['missing routes'] = missing unless missing.empty?
    short = short_router_lsas
    out['short router-LSAs'] = short unless short.empty?
    out['SPF pending at the PLR'] = true if state(plr)['spf_pending']
    out
  end

  # Each system whose router-LSA, in the database a core system holds (the
  # PLR's, or the first core system's when FRR is the PLR), has fewer links
  # to a router or a transit network (types 1 and 2) than it has
  # interfaces: { name => "links of interfaces" }. A router sends a new
  # router-LSA after an adjacency comes up only once MinLSInterval (5 s,
  # RFC 2328 12.4) has passed since its last; until then every adjacency
  # can be Full and the PLR compute on an area that lacks the link.
  def short_router_lsas
    viewer = frr?(plr) ? (@systems - @frr).first : plr
    return {} unless viewer

    held = Array(state(viewer)['lsas']&.values&.flatten).filter_map do |hex|
      lsa = OSPFv2::Core::Lsa.parse([hex].pack('H*'))
      [lsa.advr, lsa.router_links.count { [1, 2].include?(_1.type) }] if lsa.type == 1
    end.to_h
    @systems.filter_map do |s|
      have = held.fetch(OSPFv2::Core::Addr.to_i(router_id(s)), 0)
      [s, "#{have} of #{interfaces(s).size}"] if have < interfaces(s).size
    end.to_h
  end

  # Waits until every adjacency is full and the PLR has a route to every
  # loopback, then reads the repair twice, 3 s apart, until both agree.
  # An FRR PLR whose ospfd has stopped gives { crashed: true }.
  def settled_repair(timeout = 180)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    readings = []
    crashed = -> { frr?(plr) && !frr_ospfd?(plr) }
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      next unless wait_for(left) { (unsettled.empty? && frr_sr_whole?) || crashed.call }
      return { crashed: true } if crashed.call

      frr_ti_lfa_on

      first = plr_repair
      sleep 3
      second = plr_repair
      return { crashed: true } if crashed.call
      return second if first && first == second && unsettled.empty?

      readings = [first, second]
    end
    raise "#{plr}'s repair did not settle in #{timeout} s: #{{ unsettled: unsettled, readings: readings }.inspect}\n#{report}"
  end

  def destination_prefix = "#{router_id(@entry[:destination])}/32"

  # The PLR's backup to the destination, read back as the routers forward
  # it: { first_hop:, case:, segments: } (and link: n among the PLR's links
  # to the first hop, fallback: true), or { ecmp: true }, or {
  # unprotected: reason }; nil before there is one.
  def plr_repair
    return frr_repair if frr?(plr)

    b = (state(plr)['ti_lfa'] || {})[destination_prefix] or return nil
    return { ecmp: true } if b['ecmp']
    return { unprotected: b['unprotected'].to_sym } if b['unprotected']

    f = interfaces(plr).find { _1.name == b['interface'] } or return nil
    hop = f.type == 'p2p' ? f.peer : lan_member(f.peer, b['gateway']) or return nil
    out = { first_hop: hop, case: b['case'].to_sym, segments: segments_of(b['labels'], hop) }
    out[:link] = f.n if interfaces(plr).count { _1.peer == f.peer } > 1
    out[:fallback] = true if b['fallback']
    out
  end

  # FRR's backup to the destination, from zebra's route (FRR's own "show
  # ip ospf route" has none): the backup of the primary next hop through
  # the failure, read as plr_repair reads the core's; { none: true } when
  # that next hop has no backup, or no primary goes through the failure.
  # FRR on a point-to-point PLR only, so the first hop is the interface's
  # peer. nil before FRR has a route.
  def frr_repair
    route = Array(frr_json(plr, "show ip route #{destination_prefix}")[destination_prefix]).first or return nil
    failed = ti_lfa_interfaces.keys
    nh = Array(route['nexthops']).find { failed.include?(_1['interfaceName']) } or return { none: true }
    i = Array(nh['backupIndex']).first or return { none: true }
    b = route.fetch('backupNexthops', [])[i] or return nil
    f = interfaces(plr).find { _1.name == b['interfaceName'] } or return nil
    out = { first_hop: f.peer, segments: segments_of(Array(b['labels']), f.peer) }
    out[:link] = f.n if interfaces(plr).count { _1.peer == f.peer } > 1
    out
  end

  # The member of network +lan+ at +address+.
  def lan_member(lan, address)
    j = lans.keys.index(lan)
    m = address.to_s[/\A10\.200\.#{j}\.(\d+)\z/, 1] or return nil
    lans[lan][:members][m.to_i - 1]&.first
  end

  # A label stack, top first, read as the routers forward it from
  # +first_hop+: a label in the current router's SRGB is a Node-SID,
  # [:node, the system of that index], and the packet goes on toward it;
  # one of the current router's Adj-SIDs is [:adj, router, neighbor].
  # Anything else is [:unknown, whose(label)]: the router drops the packet,
  # so every label after it is unknown too.
  def segments_of(labels, first_hop)
    at = first_hop
    Array(labels).map do |label|
      next [:unknown, whose(label)] unless at

      base = srgb(at)
      if label > base && label < base + SRGB_SIZE && (n = @systems[label - base - 1])
        at = n
        [:node, n]
      elsif (to = adj_sids(at)[label])
        from = at
        at = to if @systems.include?(to)
        [:adj, from, to]
      else
        at = nil
        [:unknown, whose(label)]
      end
    end
  end

  # What a label nobody on the path knows was, so a recorded answer does
  # not hang on the order labels were handed out: [:index, X, Y], Y's index
  # in X's SRGB; [:adj, the PLR, neighbor], one of the PLR's own Adj-SIDs;
  # or the label.
  def whose(label)
    owner = @systems.find { label > srgb(_1) && label < srgb(_1) + SRGB_SIZE }
    return [:index, owner, @systems[label - srgb(owner) - 1]] if owner && @systems[label - srgb(owner) - 1]

    (to = adj_sids(plr)[label]) ? [:adj, plr, to] : label
  end

  # --- The packets at the PLR (step 5c), with sender: true ---
  #
  # H, a host behind the PLR, 10.9.0.2 on its link toS to the PLR's toH,
  # 10.9.0.1, sends the catalog's packets (Fault::TI_LFA_PACKETS). The
  # PLR's kernel forwards: the core installs its routes, label routes and
  # backups (core_runner's fib), FRR through zebra.

  def sender_ns = "#{@prefix}-H"

  # Stops and resumes the daemons of +name+ (SIGSTOP, SIGCONT): the core,
  # or FRR's ospfd and zebra. With the PLR's stopped, its kernel alone
  # forwards what reaches it.
  def freeze(name) = daemon_pids(name).each { Process.kill('STOP', _1) }

  def thaw(name)
    daemon_pids(name).each { Process.kill('CONT', _1) }
  rescue Errno::ESRCH, Errno::ENOENT
    nil
  end

  def daemon_pids(name)
    return [@pids.fetch(name)] unless frr?(name)

    %w[ospfd zebra].map { File.read("#{frr_run(name)}/#{_1}.pid").to_i }
  end

  # Takes +to+'s end of its link from +from+ down, so +from+'s end loses
  # carrier.
  def far_end_down(from, to) = sh("ip -n #{ns(to)} link set to#{from} down")

  # "ip route get" in +name+'s namespace, its first line.
  def route_get(name, address) = `ip -n #{ns(name)} route get #{address}`.lines.first.to_s

  # The routes the PLR's kernel holds to the destination, one line each.
  def plr_kernel_routes = `ip -n #{ns(plr)} route show #{destination_prefix}`.lines.map(&:strip)

  # The PLR's Adj-SID toward +neighbor+, the lowest when there are two.
  def plr_adj_sid(neighbor)
    adj_sids(plr).select { |_, to| to == neighbor }.keys.min or raise "no Adj-SID of #{plr} to #{neighbor}"
  end

  def mac(netns, interface) = JSON.parse(`ip -n #{netns} -j link show #{interface}`).first['address']

  # How long a capture may take to bind its socket.
  CAPTURE_START = 15

  # What +netns+ receives on +interface+ while the block runs, not what it
  # sends: each frame as [ether_type, payload octets]. The capture starts
  # first: the block runs once frames.rb says its socket is bound, or the
  # capture fails to start, an error of its own. It stops a second after
  # the block.
  def capture(netns, interface)
    file = File.join(@dir, "capture-#{netns}-#{interface}.jsonl")
    ready = File.join(@dir, "capture-#{netns}-#{interface}.ready")
    FileUtils.rm_f(ready)
    pid = Process.spawn('ip', 'netns', 'exec', netns, RbConfig.ruby, "#{ROOT}/test/support/frames.rb", 'capture',
                        interface, ready, %i[out err] => file)
    started = wait_for(CAPTURE_START) { File.exist?(ready) || Process.wait(pid, Process::WNOHANG) }
    unless started && File.exist?(ready)
      begin
        Process.kill('TERM', pid)
        Process.wait(pid)
      rescue Errno::ESRCH, Errno::ECHILD
        nil
      end
      raise CaptureNotStarted, "capture on #{netns} #{interface} did not start in #{CAPTURE_START} s: " \
                               "#{File.read(file).lines.last(5).join.strip.inspect}"
    end
    yield
    sleep 1
    Process.kill('TERM', pid)
    Process.wait(pid)
    File.readlines(file).filter_map do |l|
      type, hex = JSON.parse(l)
      [type, [hex].pack('H*')]
    rescue JSON::ParserError
      nil
    end
  end

  # Sends +frames+, each [ether_type, payload], from H to the PLR.
  def send_from_sender(frames)
    file = File.join(@dir, 'frames.json')
    File.write(file, JSON.generate(frames.map { |t, octets| [t, octets.unpack1('H*')] }))
    sh "ip netns exec #{sender_ns} #{RbConfig.ruby} #{ROOT}/test/support/frames.rb send toS #{mac(ns(plr), 'toH')} #{file}"
  end

  # A captured frame, read as the catalog builds its packets: the entry
  # its UDP source port names, its labels top first, its IP TTL; or an
  # ICMP error, its type and code and the entry it quotes. nil for
  # anything else (OSPF, ARP, IPv6).
  def self.read_frame(type, payload)
    labels = []
    if type == 0x8847
      loop do
        word = payload.byteslice(4 * labels.size, 4)&.unpack1('N') or return nil
        labels << (word >> 12)
        break if word.anybits?(0x100)
      end
      payload = payload.byteslice((4 * labels.size)..)
    elsif type != 0x0800
      return nil
    end
    ihl = (payload.getbyte(0) & 0xf) * 4
    body = payload.byteslice(ihl..)
    case payload.getbyte(9)
    when 17
      { packet: OSPFv2::Fault.ti_lfa_packet_named_by(body.unpack1('n')), labels: labels, ttl: payload.getbyte(8) }
    when 1
      quoted = body.byteslice(8..)
      port = quoted.byteslice((quoted.getbyte(0) & 0xf) * 4, 2).unpack1('n')
      { icmp: body.unpack('CC'), quotes: OSPFv2::Fault.ti_lfa_packet_named_by(port) }
    end
  end

  # An FRR system's neighbors ('full' for FRR's Full, as the core writes
  # it) and its OSPF routes, in the core's state's keys.
  def frr_state(name)
    nbrs = frr_json(name, 'show ip ospf neighbor').fetch('neighbors', {}).flat_map do |id, list|
      Array(list).map { |n| { 'router_id' => id, 'state' => (n['nbrState'] || n['state']).to_s.split('/').first.downcase } }
    end
    routes = frr_json(name, 'show ip route ospf').transform_values { |_| {} }
    { 'neighbors' => nbrs, 'routes' => routes }
  end

  # +name+'s Adj-SIDs, label => the neighbor's system (or what names it
  # when no system does): the core's from its label table, by the
  # neighbor's router ID; FRR's from its own extended links in its SR
  # database, by the interface and next hop.
  def adj_sids(name)
    unless frr?(name)
      return Array(state(name)['labels']).select { _1['kind'].to_s == 'adj_sid' }.to_h do |e|
        [e['label'], @systems.find { router_id(_1) == e['fec'].to_s } || e['fec']]
      end
    end

    node = Array(frr_json(name, 'show ip ospf database segment-routing self-originate')['srNodes']).first || {}
    Array(node['extendedLink']).to_h do |l|
      f = interfaces(name).find { _1.name == l['interface'] }
      to = if f.nil? then l['nexthop']
           elsif f.type == 'p2p' then f.peer
           else lan_member(f.peer, l['nexthop']) || l['nexthop']
           end
      [l['inputLabel'], to]
    end
  end

  def vtysh(name, *cmds)
    out, = Open3.capture3('ip', 'netns', 'exec', ns(name), 'vtysh', '-N', ns(name), *cmds.flat_map { ['-c', _1] })
    out
  end

  def frr_json(name, cmd)
    JSON.parse(vtysh(name, "#{cmd} json"))
  rescue JSON::ParserError
    {}
  end

  # Whether an FRR PLR holds every system's Prefix-SID; true for the core.
  def frr_sr_whole?
    return true unless frr?(plr)

    nodes = Array(frr_json(plr, 'show ip ospf database segment-routing')['srNodes'])
    @systems.all? { |s| nodes.any? { _1['routerID'] == router_id(s) && Array(_1['extendedPrefix']).any? } }
  end

  # TI-LFA on an FRR PLR, once: for the whole router, node-protection for
  # a node failure. Given once FRR holds every Prefix-SID: FRR 10.5.1
  # computes its backups in SPF, and an SR LSA that comes after the last
  # SPF did not bring one; ti_lfa_overload had no backup in one run of
  # seven, when TI-LFA was in FRR's file (2026-12-07). The statement runs
  # an SPF.
  def frr_ti_lfa_on
    return if !frr?(plr) || @frr_ti_lfa

    kind, = @entry[:failure]
    vtysh(plr, 'configure', 'router ospf', "fast-reroute ti-lfa#{' node-protection' if kind == :node}")
    @frr_ti_lfa = true
    sleep 3
  end

  # Whether FRR's ospfd still runs on +name+: FRR 10.5.1's aborts in its
  # TI-LFA code on some topologies, and nothing here restarts it.
  def frr_ospfd?(name)
    pid = File.read("#{frr_run(name)}/ospfd.pid").to_i
    Process.kill(0, pid) && true
  rescue Errno::ENOENT, Errno::ESRCH
    false
  end

  def report
    logs = Dir[File.join(@dir, '*.log')] + @frr.map { "#{frr_run(_1)}/frr.log" }.select { File.exist?(_1) }
    out = logs.map { |f| "--- #{f.sub("#{@dir}/", '')}\n#{File.read(f).lines.last(10).join}" }
    out += @frr.reject { frr_ospfd?(_1) }.map { "--- FRR's ospfd on #{_1} is not running" }
    out.join("\n")
  end

  private

  def state_file(name) = File.join(@dir, "#{name}.state.json")

  # What the systems need before their daemons start: with sender: true,
  # H and the PLR's kernel. A subclass may add its own.
  def prepare
    return unless @sender

    link_sender
    prepare_forwarding
  end

  # More of the core's configuration for +name+ (core_runner.rb's keys),
  # for a subclass.
  def core_options(_name) = {}

  # More lines under FRR's "router ospf" for +name+, for a subclass.
  def frr_router_lines(_name) = []

  def start_core(name)
    n = number(name)
    ifaces = interfaces(name).map do |f|
      { name: f.name, address: f.address, type: f.type, cost: f.cost, priority: f.priority, hello: HELLO, dead: DEAD,
        area: '0.0.0.0' }
    end
    ifaces << { name: 'lo', address: "#{router_id(name)}/32", passive: true, area: '0.0.0.0' }
    cfg = { router_id: router_id(name), interfaces: ifaces, opaque: true,
            segment_routing: { srgb: [srgb(name), SRGB_SIZE], srlb: [srlb(name), SRLB_SIZE], index: n } }
    cfg[:ti_lfa] = { interfaces: ti_lfa_interfaces } if name == plr
    cfg[:fib] = true if name == plr && @sender
    cfg.merge!(core_options(name))
    file = File.join(@dir, "#{name}.json")
    File.write(file, JSON.generate(cfg))
    @pids[name] = Process.spawn('ip', 'netns', 'exec', ns(name), RbConfig.ruby, "-I#{ROOT}/lib",
                                "#{ROOT}/test/support/core_runner.rb", file, state_file(name),
                                %i[out err] => [File.join(@dir, "#{name}.log"), 'a'])
  end

  def link_sender
    sh "ip netns add #{sender_ns}"
    sh "ip link add toH netns #{ns(plr)} type veth peer name toS netns #{sender_ns}"
    sh "ip -n #{ns(plr)} addr add 10.9.0.1/24 dev toH"
    sh "ip -n #{sender_ns} addr add 10.9.0.2/24 dev toS"
    sh "ip -n #{ns(plr)} link set toH up"
    sh "ip -n #{sender_ns} link set lo up"
    sh "ip -n #{sender_ns} link set toS up"
    sh "ip -n #{sender_ns} route add default via 10.9.0.1"
  end

  # The PLR's kernel, as ospfd's Daemon::System#mpls and #ti_lfa set it,
  # and FRR's zebra needs it: a label table past every SRGB of the entry,
  # MPLS input on every interface (H's too), IPv4 forwarding, and routes
  # through a link that lost carrier passed over.
  def prepare_forwarding
    n = ns(plr)
    sh "ip netns exec #{n} sysctl -qw net.mpls.platform_labels=#{srgb(@systems.last) + SRGB_SIZE}"
    sh "ip netns exec #{n} sysctl -qw net.ipv4.ip_forward=1"
    (interfaces(plr).map(&:name) + ['toH']).each do |i|
      sh "ip netns exec #{n} sysctl -qw net.mpls.conf.#{i}.input=1"
      sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{i}.ignore_routes_with_linkdown=1"
    end
    %w[all default].each { sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{_1}.ignore_routes_with_linkdown=1" }
  end

  def frr_run(name) = "/var/run/frr/#{ns(name)}"
  def frr_etc(name) = "/etc/frr/#{ns(name)}"

  # FRR as +name+: zebra and ospfd in its namespace, under the pathspace
  # of its namespace's name.
  def start_frr(name)
    run = frr_run(name)
    etc = frr_etc(name)
    FileUtils.mkdir_p([run, etc])
    conf = File.join(etc, 'frr.conf')
    File.write(conf, frr_conf(name))
    sh "chown -R frr:frr #{run} #{etc}"
    %w[zebra ospfd].each do |d|
      FrrLab.start_daemon(ns(name), d, ns(name), conf, "#{run}/#{d}.pid", File.join(@dir, "#{name}-#{d}.start"))
    end
  end

  # FRR's configuration for +name+, as start_core's for the core: the same
  # addresses, costs, priorities and timers, SR with the same SRGB, SRLB
  # and index, and on the PLR TI-LFA (FRR has no per-interface statement).
  def frr_conf(name)
    ifaces = interfaces(name).map do |f|
      lines = ["interface #{f.name}", ' ip ospf area 0', " ip ospf cost #{f.cost}",
               " ip ospf hello-interval #{HELLO}", " ip ospf dead-interval #{DEAD}"]
      lines << (f.type == 'p2p' ? ' ip ospf network point-to-point' : " ip ospf priority #{f.priority}")
      lines.join("\n")
    end
    <<~CONF
      hostname #{name}
      log file #{frr_run(name)}/frr.log informational
      #{ifaces.join("\n")}
      interface lo
       ip ospf area 0
      router ospf
       ospf router-id #{router_id(name)}
       capability opaque
       router-info area
       segment-routing on
       segment-routing global-block #{srgb(name)} #{srgb(name) + SRGB_SIZE - 1} local-block #{srlb(name)} #{srlb(name) + SRLB_SIZE - 1}
       segment-routing prefix #{router_id(name)}/32 index #{number(name)}
      #{frr_router_lines(name).map { " #{_1}" }.join("\n")}
    CONF
  end

  def cleanup
    @frr.each do |name|
      %w[ospfd zebra].each do |d|
        f = "#{frr_run(name)}/#{d}.pid"
        next unless File.exist?(f)

        begin
          pid = File.read(f).to_i
          Process.kill('CONT', pid)
          Process.kill('TERM', pid)
        rescue Errno::ESRCH
          nil
        end
      end
    end
    sleep 0.3 unless @frr.empty?
    FileUtils.rm_rf(@frr.flat_map { [frr_run(_1), frr_etc(_1)] })
    # A stopped daemon (freeze) acts on TERM only once continued.
    @pids.each_value do |pid|
      Process.kill('CONT', pid)
      Process.kill('TERM', pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @pids.clear
    (@systems.map { ns(_1) } + lans.keys.map { lan_ns(_1) } + [sender_ns]).each { |n| system("ip netns del #{n} 2>/dev/null") }
  end

  def sh(cmd)
    system(cmd) or raise "failed: #{cmd}"
  end
end
