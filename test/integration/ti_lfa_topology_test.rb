# frozen_string_literal: true

require 'test/unit'
require 'stringio'
require 'timeout'
require 'ospfv2'
require 'ospfv2/core'
require 'ospfv2/core/ti_lfa'
require 'ospfv2/simulator'

# The catalog's TI-LFA topologies through the simulator
# (docs/design/ti-lfa.md, step 4b): the simulator floods each, behind
# itself, to the router core beside it, over the in-memory segment in
# real time. TI-LFA computed from the core's own database at the entry's
# PLR (Graph.from_instance: its LSAs, its label table, the extended links
# it decoded) must give what the entry expects. test/unit/fault_ti_lfa_test.rb
# holds the same entries to the LSAs as built; this holds them to what a
# router learns by flooding.
class TestTiLfaTopology < Test::Unit::TestCase
  include OSPFv2
  T = Core::TiLfa

  def setup
    LSDB::Link.reset
    @hub = Transport::Hub.new
    @sim_log = StringIO.new
    @core_log = []
    @loop = EventLoop.new(on_error: ->(e) { @core_log << "ERROR #{e.class}: #{e.message}" }).start
  end

  # The simulator with +file+'s routers, and the core beside it, Full.
  def start(file = {})
    t = Topology.from_hash({ 'simulator' => { 'router_id' => '1.1.1.1', 'interface' => '10.0.0.1/24', 'hello_interval' => 1,
                                              'network_type' => 'p2p' },
                             'segment_routing' => {} }.merge(file))
    @sim = Simulator.new(t, transport: Transport::Loopback.new(@hub, '10.0.0.1'), log: @sim_log, min_ls_interval: 0)
    @sim.start
    @core = Core::Instance.new(router_id: '9.9.9.9', loop: @loop, logger: ->(_level, msg) { @core_log << msg })
    @loop.call do
      @core.add_interface(name: 'eth0', address: '10.0.0.9/24', type: :p2p, hello_interval: 1,
                          transport: Transport::Loopback.new(@hub, '10.0.0.9'))
      @core.opaque = true
      @core.segment_routing = { srgb: [90_000, 1000], srlb: [89_000, 1000], index: 99 }
      @core.start
    end
    wait_for { @loop.call { @core.neighbors.first&.full? } && @sim.neighbor.adjacent? }
  end

  def teardown
    @sim&.stop
    @loop.call { @core&.stop }
    @loop.stop
  end

  def wait_for(timeout = 30)
    Timeout.timeout(timeout) { sleep 0.05 until yield }
  rescue Timeout::Error
    flunk "timed out#{@current && " loading #{@current}"}\ncore:\n#{@core_log.last(30).join("\n")}\nsim:\n#{@sim_log.string[-3000..]}"
  end

  # Loads +name+ and waits until the core holds every LSA of it, as built,
  # and has a Node-SID for every router in it.
  def load(name)
    @current = name
    @sim.ti_lfa_topology(name)
    want = Fault.ti_lfa_lsas(name, attach: '1.1.1.1').to_h { [[_1.type, _1.ls_id, _1.advr], _1.body] }
    systems = Fault.ti_lfa_systems(name).size
    wait_for(60) do
      @loop.call do
        have = @core.database.to_h { |_, l| [[l.type, l.ls_id, l.advr], l] }
        want.all? { |k, body| (l = have[k]) && !l.max_age? && l.body == body } &&
          (@core.sr_labels&.nodes || {}).count { |_, n| n.router_id.start_with?('10.255.0.') && n.index } == systems
      end
    end
  end

  def computed(name)
    e = Fault.ti_lfa_topology(name)
    area = Fault.ti_lfa_area(name)
    ids = area[:ids]
    names = ids.invert
    graph = @loop.call { T::Graph.from_instance(@core, 0) }
    ti = T.new(graph, root: ids.fetch(e[:plr]))
    kind, neighbor, more = e[:failure]
    failure = if kind == :node && more
                net = ids.fetch(more)
                ti.node(ids.fetch(neighbor), via: net, key: graph.keys(ids.fetch(e[:plr]), net).first)
              elsif kind == :node then ti.node(ids.fetch(neighbor))
              elsif more then ti.link(ids.fetch(neighbor), plr_links(e, area, neighbor).fetch(more - 1))
              else ti.link(ids.fetch(neighbor))
              end
    describe(ti.protect(failure)[ids.fetch(e[:destination])], e, area, names)
  end

  def plr_links(e, area, neighbor)
    n = 0
    e[:topology][:links].each_with_object([]) do |(a, b), out|
      next unless [a, b].include?(e[:plr])

      n += 1
      out << area[:addresses].fetch([e[:plr], n]) if [a, b].include?(neighbor)
    end
  end

  def describe(got, e, area, names)
    case got
    when T::Repair
      out = { case: got.case, first_hop: names[got.first_hop], p: names[got.p], q: names[got.q],
              segments: got.segments.map { |s| s[:node] ? [:node, names[s[:node]]] : [:adj, *s[:adj].map { names[_1] }] } }
      e[:expect].key?(:link) ? out.merge(link: plr_links(e, area, e[:expect][:first_hop]).index(got.key)&.+(1)) : out
    when T::Unprotected then { unprotected: got.reason }
    when T::Ecmp then { ecmp: got.next_hops.map { names[_1.node] }.uniq }
    else { none: got }
    end
  end

  # Every entry in turn, on one adjacency: each load flushes the one
  # before (fault_clear), as the console would.
  def test_every_topology_through_the_simulator
    start
    Fault.ti_lfa_names.each do |name|
      # The next load sends new instances of LSAs the core installed just
      # now; RFC 2328 section 13 (5a) has it discard one that comes within
      # MinLSArrival, 1 s.
      sleep 1.1
      load(name)
      assert_equal Fault.ti_lfa_topology(name)[:expect], computed(name), "#{name}: #{Fault.ti_lfa_topology(name)[:description]}"
    end
  end

  # The last one's LSAs leave with fault_clear, and the simulator's link
  # to its PLR.
  def test_cleared
    start
    load(:ti_lfa_pq_node)
    @sim.fault_clear
    wait_for do
      @loop.call { @core.database.none? { |_, l| Core::Addr.to_s(l.advr).start_with?('10.255.0.') && !l.max_age? } }
    end
    wait_for do
      sim_lsa = @loop.call { @core.database.find { |_, l| l.type == 1 && l.advr == Core::Addr.to_i('1.1.1.1') }&.last }
      sim_lsa.router_links.none? { _1.type == 1 && Core::Addr.to_s(_1.id).start_with?('10.255.0.') }
    end
  end

  # The route entries (Fault::TI_LFA_ROUTES): the core is the PLR, with
  # TI-LFA on its link to the simulator; the route through it is
  # unprotected for the entry's reason, before any repair is looked for.
  Fault.ti_lfa_routes.each do |e|
    define_method(:"test_#{e[:name]}") do
      start(e[:file])
      @loop.call { @core.ti_lfa = { interfaces: { 'eth0' => :link } } }
      key = [Core::Addr.to_i(e[:prefix].split('/').first), e[:prefix].split('/').last.to_i]
      wait_for { @loop.call { @core.routes.key?(key) && @core.ti_lfa_backups&.routes&.key?(e[:prefix]) } }
      got = @loop.call { @core.ti_lfa_backups.routes[e[:prefix]] }
      assert_equal e[:expect], { unprotected: got.reason }, e[:description]
    end
  end
end
