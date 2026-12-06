# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'tmpdir'
require 'open3'
require 'rbconfig'
require 'ospfv2/fault'
require_relative 'frr_lab'

# A topology of TI-LFA's catalog (Fault::TI_LFA_TOPOLOGIES) on real
# routers (docs/design/ti-lfa.md, step 5): a network namespace per system,
# a veth pair per point-to-point link, a bridge per broadcast network, and
# the core in each (test/support/core_runner.rb), numbered as
# Fault.ti_lfa_area numbers them: system N has router ID and loopback
# 10.255.0.N with Node-SID index N, and the SRGB 16000 + 1000 N, size
# 1000. Point-to-point link i joins 10.1.0.0/30 + 4 i, a at .1 and b at
# .2; network j is 10.200.j.0/24, its mth member at .m. The DR of a
# network has priority 1, its other members 0, so it is the DR.
# max_metric routers have every interface at 65535 (RFC 6987). The PLR
# runs TI-LFA on its interface to the failure. Needs root, and runs only
# with OSPFV2_FRR=1, as the FRR tests.
#
#   lab = TiLfaLab.new('tl1', :ti_lfa_figure_1).start
#   lab.settled_repair # => { first_hop: 'N2', case: :p_and_q_apart, segments: [...] }
#   lab.stop
#
# X's interface toward Y is "toY", "toY2" for a second parallel link; its
# interface on network N is "lanN".
class TiLfaLab
  ROOT = FrrLab::ROOT
  BASE_SRGB = 16_000
  SRGB_SIZE = 1_000
  SRLB = [15_000, 1_000].freeze
  # Hellos every second, dead after 10: three dozen cores on a few CPUs
  # must not lose adjacencies while they flood.
  HELLO = 1
  DEAD = 10

  # One interface: its name, address/len, type, cost, priority, peer (a
  # system or a network), and its number among its links to that peer.
  Iface = Struct.new(:name, :address, :type, :cost, :priority, :peer, :n, keyword_init: true)

  attr_reader :entry, :systems, :dir

  def initialize(prefix, name)
    @prefix = prefix
    @name = name.to_sym
    @entry = OSPFv2::Fault.ti_lfa_topology(@name)
    @topology = @entry[:topology]
    @systems = OSPFv2::Fault.ti_lfa_systems(@name)
    @dir = Dir.mktmpdir("ospfv2-#{prefix}")
    @pids = {}
  end

  def plr = @entry[:plr]
  def number(name) = @systems.index(name) + 1
  def router_id(name) = "10.255.0.#{number(name)}"
  def srgb(name) = BASE_SRGB + (SRGB_SIZE * number(name))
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
    @systems.each { start_core(_1) }
    self
  end

  def stop
    cleanup
    FileUtils.rm_rf(@dir)
  end

  def state(name)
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
  # neighbors, and each loopback the PLR has no route to.
  def unsettled
    out = {}
    @systems.each do |s|
      up = Array(state(s)['neighbors']).count { _1['state'].to_s == 'full' }
      out["#{s} full"] = "#{up} of #{full_wanted(s)}" if up < full_wanted(s)
    end
    routes = state(plr)['routes'] || {}
    missing = (@systems - [plr]).map { "#{router_id(_1)}/32" } - routes.keys
    out['missing routes'] = missing unless missing.empty?
    out
  end

  # Waits until every adjacency is full and the PLR has a route to every
  # loopback, then reads the repair twice, 3 s apart, until both agree.
  def settled_repair(timeout = 180)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    readings = []
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      next unless wait_for(left) { unsettled.empty? }

      first = plr_repair
      sleep 3
      second = plr_repair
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
  # Anything else is [:unknown, label].
  def segments_of(labels, first_hop)
    at = first_hop
    Array(labels).map do |label|
      next [:unknown, label] unless at

      base = srgb(at)
      if label > base && label < base + SRGB_SIZE && (n = @systems[label - base - 1])
        at = n
        [:node, n]
      elsif (e = Array(state(at)['labels']).find { _1['kind'].to_s == 'adj_sid' && _1['label'] == label })
        from = at
        at = @systems.find { router_id(_1) == e['fec'].to_s }
        [:adj, from, at || e['fec']]
      else
        [:unknown, label]
      end
    end
  end

  def report
    Dir[File.join(@dir, '*.log')].map { |f| "--- #{File.basename(f)}\n#{File.read(f).lines.last(10).join}" }.join("\n")
  end

  private

  def state_file(name) = File.join(@dir, "#{name}.state.json")

  def start_core(name)
    n = number(name)
    ifaces = interfaces(name).map do |f|
      { name: f.name, address: f.address, type: f.type, cost: f.cost, priority: f.priority, hello: HELLO, dead: DEAD,
        area: '0.0.0.0' }
    end
    ifaces << { name: 'lo', address: "#{router_id(name)}/32", passive: true, area: '0.0.0.0' }
    cfg = { router_id: router_id(name), interfaces: ifaces, opaque: true,
            segment_routing: { srgb: [srgb(name), SRGB_SIZE], srlb: SRLB, index: n } }
    cfg[:ti_lfa] = { interfaces: ti_lfa_interfaces } if name == plr
    file = File.join(@dir, "#{name}.json")
    File.write(file, JSON.generate(cfg))
    @pids[name] = Process.spawn('ip', 'netns', 'exec', ns(name), RbConfig.ruby, "-I#{ROOT}/lib",
                                "#{ROOT}/test/support/core_runner.rb", file, state_file(name),
                                %i[out err] => [File.join(@dir, "#{name}.log"), 'a'])
  end

  def cleanup
    @pids.each_value do |pid|
      Process.kill('TERM', pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    @pids.clear
    (@systems.map { ns(_1) } + lans.keys.map { lan_ns(_1) }).each { |n| system("ip netns del #{n} 2>/dev/null") }
  end

  def sh(cmd)
    system(cmd) or raise "failed: #{cmd}"
  end
end
