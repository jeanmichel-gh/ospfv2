# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'ospfv2/fib'
require 'ospfv2/daemon'
require 'support/core_lab'

# TI-LFA per algorithm (docs/design/ti-lfa-flex-algo.md, step 8a): each
# TI-LFA entry of Fault::FLEX_ALGO_TOPOLOGIES on Core instances, on the
# fake clock. S's backup for the label route of D's Prefix-SID for 128,
# and for algorithm 0's, are held to what the entry expects, written from
# RFC 9855 by hand. Then the graph's edges against SPF's.
class TestCoreTiLfaFlexAlgo < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  A = ->(s) { Addr.to_i(s) }
  K = Fault::FLEX_ALGO

  ENTRIES = Fault.flex_algo_topologies.select { _1[:name].start_with?('ti_lfa_fa_') }

  ENTRIES.each do |e|
    define_method("test_#{e[:name]}") { check(e) }
  end

  def check(entry)
    lab(entry)
    want = entry[:expect][:ti_lfa]
    dest = "#{rid('D')}/32"
    b = @s.ti_lfa_backups
    held_to(entry, b.flex[[K, dest]], want[:flex], 'algorithm 128')
    held_to(entry, b.routes[dest], want[:zero], 'algorithm 0')
    flex_in = @s.sr_labels.flex_sids[[K, dest]][:in_label]
    assert_same b.flex[[K, dest]], b.labels[flex_in], "#{entry[:name]}: 128's label route has 128's backup"
    assert_equal [16_000 + (1000 * num('S')) + 100 + num('D')], [flex_in], 'its in-label: 128 index in our SRGB'
  end

  def held_to(entry, got, want, which)
    what = "#{entry[:name]}, #{which}: #{entry[:description]}"
    refute_nil got, what
    if want[:unprotected]
      assert_equal [false, want[:unprotected]], [got.protected?, got.respond_to?(:reason) && got.reason], what
      return
    end
    assert_instance_of TiLfa::Backups::Backup, got, "#{what}: #{got.inspect}"
    assert_equal [want[:via], want[:labels].map { label(_1) }], [router_at(got.gateway), got.labels], what
  end

  # The edges of 128's TI-LFA graph are those Calculation#links gives for
  # 128, each direction at its cost: no more, no fewer (rule 1).
  ENTRIES.each do |e|
    define_method("test_edges_#{e[:name]}") do
      lab(e)
      calc = @s.flex_calculations[[0, K]]
      lsas = @s.areas[0].lsdb.live
      want = Spf.links(lsas, algorithm: calc).reject { |_, _, _, l| l&.type == 4 }
                .map { |f, t, c, l| [f, t, l&.data, c] }.sort_by(&:to_s)
      g = TiLfa::Graph.from_instance(@s, 0, algorithm: K)
      got = g.nodes.flat_map { |f| g.neighbors(f).flat_map { |t| g.keys(f, t).map { |k| [f, t, k, g.metric(f, t, k)] } } }
      assert_equal want, got.sort_by(&:to_s), e[:name].to_s
      Array(e[:topology][:not_taking_part]).each do |n|
        assert_not_include g.nodes, [:router, A[rid(n)]], "#{e[:name]}: #{n} takes no part, so is no node"
      end
      next unless e[:name] == :ti_lfa_fa_one_way

      a, b = [:router, A[rid('A')]], [:router, A[rid('B')]]
      assert_equal [true, false], [g.neighbors(a).include?(b), g.neighbors(b).include?(a)],
                   '128 keeps A to B and prunes B to A'
      zero = TiLfa::Graph.from_instance(@s, 0)
      assert(zero.neighbors(a).include?(b) && zero.neighbors(b).include?(a), 'algorithm 0 has both')
    end
  end

  # The property, flex-algo step 5's for TI-LFA: an IGP FAD with no
  # rules, every router taking part, protects as algorithm 0 does. On 300
  # random areas, against each of the root's links: the same decision
  # for each destination, and the same segments as identities, never
  # labels (N's Prefix-SIDs differ from algorithm 0's on the same path).
  def test_igp_and_no_rules_protects_as_algorithm_0
    rng = Random.new(9855)
    300.times do |i|
      lsas, root = random_area(rng)
      every = lsas.select { _1.type == 1 }.map(&:advr)
      alg = Spf::Algorithm.new(number: K, metric_type: 0, exclude_any: [], include_any: [], include_all: [],
                               exclude_srlg: [], participants: every, attributes: {})
      zero = TiLfa::Graph.from_area(lsas)
      flex = TiLfa::Graph.from_area(lsas, algorithm: alg)
      zero = with_sids(zero, lsas)
      flex = with_sids(flex, lsas, algorithm: alg)
      me = [:router, A[root]]
      t0 = TiLfa.new(zero, root: me)
      tn = TiLfa.new(flex, root: me)
      zero.neighbors(me).each do |w|
        assert_equal decisions(t0.protect(t0.link(w))), decisions(tn.protect(tn.link(w))), "area #{i}, link to #{w}"
      end
    end
  end

  # The same through Backups, on Core instances: 20 random rings with
  # chords, TI-LFA on every link of router 1. Each of 128's label routes
  # takes the decision and segments algorithm 0's route takes.
  def test_igp_and_no_rules_backs_up_as_algorithm_0
    rng = Random.new(128)
    20.times do |i|
      s = random_lab(rng)
      b = s.ti_lfa_backups
      assert_not_empty b.flex, "lab #{i}"
      b.flex.each do |(_, dest), got|
        want = b.routes[dest] or next
        assert_equal identity(want), identity(got), "lab #{i}, #{dest}"
      end
      counts = ->(zero) { b.summaries.select { _1.algorithm.zero? == zero }.map { _1.to_h.except(:algorithm) } }
      assert_equal counts.(true), counts.(false), "lab #{i}: the counts"
    end
  end

  # Rule 4: a failure on the fake clock. BFD says Down on S's link to F,
  # carrier kept: 128's label route for D takes its repair at once, by B
  # with D's 103 in B's SRGB, and the kernel has it. It loses the repair
  # when 128's tree moves the route, which then goes by B on the tree.
  def test_bfd_down_takes_128s_repair
    failure(:bfd)
  end

  # The same on a lost carrier: the interface goes (RFC 2328 9.2). 128's
  # tree keeps the route out of it until SPF runs (flex-algo.md, "8.
  # Time"), so the repair is what moves the traffic.
  def test_a_lost_carrier_takes_128s_repair
    failure(:carrier)
  end

  def failure(how)
    entry = Fault.flex_algo_topology(:ti_lfa_fa_constraint)
    lab(entry, fib: true)
    dest = "#{rid('D')}/32"
    in_label = @s.sr_labels.flex_sids[[K, dest]][:in_label]
    to_b = @ifname[['S', 4]]
    b_addr = A['10.1.0.18']
    assert_equal 'eth0', @ifname[['S', 0]]
    if how == :bfd
      @hubs[0].drop_if { true }
      @s.interfaces['eth0'].neighbors.each_value.first.kill(Bfd::EVENT)
    else
      @s.remove_interface('eth0')
    end
    @s.compute_labels
    b = @s.ti_lfa_backups
    assert @s.spf.pending?, 'SPF has not run'
    assert_equal ['eth0'], @s.flex_trees[[0, K]].routes[[A[rid('D')], 32]].next_hops.map(&:interface), 'not moved yet'
    taken = b.flex_repairs[[K, dest]]
    assert_instance_of TiLfa::Backups::Backup, taken
    assert_equal [to_b, b_addr, [21_103]], b.label_repairs[in_label], "D's 103 in B's SRGB"
    assert_equal [true, K], backup_view(in_label).values_at(:active, :algorithm)
    ev = @s.events.select { _1.kind == :ti_lfa && _1.data[:repair] }
    reason = how == :bfd ? 'BFD down' : 'InterfaceDown'
    assert_equal [{ interface: 'eth0', neighbor: rid('F'), reason: reason, routes: 2, algorithm: K }],
                 ev.map { _1.data[:repair] }.select { _1[:algorithm] == K }, "one event for 128: F's and D's label routes"
    assert_equal "label #{in_label} swap 21103 via 10.1.0.18 dev #{to_b}",
                 @kernel.dump_labels.map(&:to_s).find { _1.start_with?("label #{in_label} ") }
    assert @lab.run_until(30) { @s.flex_trees[[0, K]].routes[[A[rid('D')], 32]].next_hops.map(&:interface) == [to_b] }
    assert_empty @s.ti_lfa_backups.flex_repairs
    ended = @s.events.select { _1.kind == :ti_lfa && _1.data.dig(:repair, :ended) && _1.data.dig(:repair, :algorithm) == K }
    assert_equal 1, ended.size, "128's repair over"
    refute @s.ti_lfa_backups.label_repairs.key?(in_label)
    assert_equal 'swap', @s.sr_labels.entries[in_label].op.to_s, "on 128's tree now"
  end

  # ---- rule 5: a held backup and N's constraints, SPF pending ----
  #
  # S's SPF held 30 s. BFD Down on S's link to F: 128's label route for
  # D takes its repair. Then something changes under it while SPF still
  # waits. In ti_lfa_fa_adj_sid the repair goes by P and pushes P's
  # Adj-SID over link 5 to Q, alone: Q is D's penultimate node and D's
  # SID asks for PHP (RFC 9855 section 7.1, rule 1). The IP form of the
  # backup has D's 103 in Q's SRGB after it.
  HELD = { initial: 30, short: 30, long: 30 }.freeze

  def held_repair(name = :ti_lfa_fa_adj_sid, how: :bfd)
    lab(Fault.flex_algo_topology(name), fib: true, spf: HELD)
    assert @lab.run_until(120) { !@s.spf.pending? }
    @dest = "#{rid('D')}/32"
    @in = @s.sr_labels.flex_sids[[K, @dest]][:in_label]
    @adj5 = label({ adj: ['P', 'Q', 5] }) if name == :ti_lfa_fa_adj_sid
    @hubs[0].drop_if { true }
    f = @s.interfaces['eth0'].neighbors.each_value.first
    how == :bfd ? f.kill(Bfd::EVENT) : f.one_way_received
    @lab.advance(1)
    assert @s.spf.pending?
    want = name == :ti_lfa_fa_adj_sid ? [@adj5] : [21_106, 22_103]
    assert_equal want, @s.ti_lfa_backups.label_repairs[@in]&.last, 'the repair taken'
    assert_equal want, kernel_stack
  end

  # The out-labels of the kernel's label route for 128's in-label, or nil.
  def kernel_stack
    l = @kernel.labels[@in] or return nil
    l.next_hops.map { _1[2] }.first.then { Array(_1) }
  end

  def flex_backup = @s.ti_lfa_backups.flex[[K, @dest]]

  def pushes?(label)
    b = @s.ti_lfa_backups
    b.flex.values.any? { _1.is_a?(TiLfa::Backups::Backup) && _1.labels.include?(label) } ||
      b.label_repairs.values.any? { _1.last.include?(label) }
  end

  # P colors link 5 red, which the FAD excludes: the Adj-SID the repair
  # pushes belongs to a pruned link (RFC 9350 section 14.1). The backup
  # is dropped, constraints_changed, and the label route withdrawn: not
  # the repair, not SPF's last route out F. SPF then finds D cut off in
  # 128, both of P's links to Q being red.
  def test_rule_5_a_pruned_adj_sid
    held_repair
    p = @routers['P']
    p.segment_routing = p.segment_routing.merge(link_attributes: { @ifname[['P', 4]] => { affinity: [Fault::RED] },
                                                                   @ifname[['P', 5]] => { affinity: [Fault::RED] } })
    assert @lab.run_until(10) { flex_backup.is_a?(TiLfa::Backups::Unprotected) }
    assert @s.spf.pending?, 'SPF still waits'
    assert_equal :constraints_changed, flex_backup.reason
    refute pushes?(@adj5), 'no backup or repair pushes the pruned Adj-SID'
    refute @s.ti_lfa_backups.label_repairs.key?(@in)
    assert_include @s.ti_lfa_backups.withdrawn, @in
    assert_nil @kernel.labels[@in], 'withdrawn'
    assert_operator @s.ti_lfa_backups.to_data.find { _1[:algorithm] == K }[:unprotected]['constraints_changed'].to_i, :>, 0,
                    'show.ti_lfa counts it'
    assert @lab.run_until(40) { !@s.spf.pending? }
    assert_nil @s.flex_trees[[0, K]].routes[[A[rid('D')], 32]], 'D cut off in 128'
    assert_nil @kernel.labels[@in]
  end

  # F leaves Full but stays known (1-WayReceived, RFC 2328 10.3): the
  # label table still has 128's label route out to F, SPF's last. When
  # the repair is dropped, the FIB withdraws the label route rather than
  # put that one back.
  def test_rule_5_withdrawn_while_the_neighbor_is_known
    held_repair(how: :one_way)
    assert @s.sr_labels.entries.key?(@in), "SPF's last route, out to F"
    p = @routers['P']
    p.segment_routing = p.segment_routing.merge(link_attributes: { @ifname[['P', 5]] => { affinity: [Fault::RED] } })
    assert @lab.run_until(10) { flex_backup.is_a?(TiLfa::Backups::Unprotected) }
    assert @s.spf.pending?
    assert_nil @kernel.labels[@in], 'not the repair, not the route out to F'
  end

  # D's FAD changes: it excludes nothing now. Every held backup of 128
  # fails and the label route is withdrawn; SPF brings it back on 128's
  # new tree, by P over link 4.
  def test_rule_5_another_fad
    held_repair
    d = @routers['D']
    fad = d.segment_routing[:flex_algo][K][:definition].merge(exclude_any: [])
    d.segment_routing = d.segment_routing.merge(flex_algo: { K => d.segment_routing[:flex_algo][K].merge(definition: fad) })
    assert @lab.run_until(10) { flex_backup.is_a?(TiLfa::Backups::Unprotected) }
    assert @s.spf.pending?
    assert_equal :constraints_changed, flex_backup.reason
    assert_nil @kernel.labels[@in], 'withdrawn until SPF'
    assert @lab.run_until(40) { !@s.spf.pending? && @kernel.labels[@in] }
    p_addr = @gateways.key('P')
    assert_equal [[@ifname[['S', 3]], p_addr]], @kernel.labels[@in].next_hops.map { _1.first(2) }, "on 128's new tree, by P"
  end

  # ti_lfa_fa_metric: the repair pushes C's 106 in B's SRGB, then D's
  # 103 in C's. C moves its SRGB: D's 103 in it is a new label. The
  # backup is encoded again and stays protected; the kernel's repair
  # takes the new label.
  def test_rule_5_an_srgb_moves
    held_repair(:ti_lfa_fa_metric)
    c = @routers['C']
    c.segment_routing = c.segment_routing.merge(srgb: [30_000, 1000])
    assert @lab.run_until(10) { kernel_stack == [21_106, 30_103] }
    assert @s.spf.pending?
    assert_instance_of TiLfa::Backups::Backup, flex_backup
    assert_equal [21_106, 30_103], flex_backup.labels
    assert flex_backup.held
  end

  # P moves its SRLB: its Adj-SID over link 5 gets a new label, the
  # adjacency up and the link in 128. Encoded again, as above.
  def test_rule_5_an_adj_sid_label_moves
    held_repair
    p = @routers['P']
    p.segment_routing = p.segment_routing.merge(srlb: [25_000, 1000])
    assert @lab.run_until(10) { (l = label({ adj: ['P', 'Q', 5] })) && l != @adj5 }
    new = label({ adj: ['P', 'Q', 5] })
    assert @lab.run_until(10) { kernel_stack == [new] }
    assert @s.spf.pending?
    assert_equal [new, 20_103], flex_backup.labels
  end

  # P's adjacency over link 5 goes down: its Adj-SID is gone, so the
  # backup is dropped and the label route withdrawn. It comes back, and
  # the dropped repair is not put back: withdrawn until SPF.
  def test_rule_5_an_adjacency_down_and_back
    held_repair
    link5 = @hubs[5]
    link5.drop_if { true }
    @routers['P'].interfaces[@ifname[['P', 5]]].neighbors.each_value.first.kill(Bfd::EVENT)
    assert @lab.run_until(10) { flex_backup.is_a?(TiLfa::Backups::Unprotected) }
    assert_equal :constraints_changed, flex_backup.reason
    assert_nil @kernel.labels[@in]
    link5.drop_if { false }
    assert @lab.run_until(15) { @lab.full?(@routers['P'], @routers['Q']) && @routers['P'].adj_labels.size == 3 }
    @lab.advance(2)
    assert @s.spf.pending?, 'SPF still waits'
    assert_nil @kernel.labels[@in], 'not put back'
    assert @lab.run_until(40) { !@s.spf.pending? && @kernel.labels[@in] }
  end

  # Rule 5 reads N as it is now once per computation, not once per held
  # route: each read is a selection and an SPF run on the loop.
  def test_rule_5_reads_n_once_per_computation
    held_repair
    held = @s.ti_lfa_backups.flex.values.count { _1.is_a?(TiLfa::Backups::Backup) && _1.held }
    assert_operator held, :>=, 2, 'several held backups of 128'
    calls = 0
    @s.singleton_class.prepend(Module.new do
      define_method(:flex_now) do |*args|
        calls += 1
        super(*args)
      end
    end)
    @s.compute_labels
    assert @s.spf.pending?
    assert_equal 1, calls, 'once for [area 0, 128]'
  end

  # A route of 128 that never had a backup keeps SPF's last route when
  # its next hop fails, as algorithm 0's does. Only a repair that rule 5
  # dropped withdraws its label route. In ti_lfa_fa_no_sid, 128 has no
  # repair for D: no_sid. F leaves Full but stays known, so the label
  # table keeps the route out to F.
  def test_an_unprotected_route_is_not_withdrawn
    lab(Fault.flex_algo_topology(:ti_lfa_fa_no_sid), fib: true, spf: HELD)
    assert @lab.run_until(120) { !@s.spf.pending? }
    dest = "#{rid('D')}/32"
    in_label = @s.sr_labels.flex_sids[[K, dest]][:in_label]
    assert_equal :no_sid, @s.ti_lfa_backups.flex[[K, dest]].reason
    @hubs[0].drop_if { true }
    @s.interfaces['eth0'].neighbors.each_value.first.one_way_received
    @lab.advance(1)
    assert @s.sr_labels.entries.key?(in_label), "SPF's last route, out to F"
    assert @s.spf.pending?
    assert_empty @s.ti_lfa_backups.withdrawn
    assert @kernel.labels[in_label], "SPF's last route, until SPF moves it"
  end

  # Algorithm 128's repair first shows in a later computation than
  # algorithm 0's: its event is still sent, once.
  def test_a_later_repair_of_128_is_told
    lab(Fault.flex_algo_topology(:ti_lfa_fa_constraint), fib: true)
    first = true
    @s.singleton_class.prepend(Module.new do
      define_method(:announce_repairs) do |was|
        if first && !failed_adjacencies.empty?
          first = false
          @ti_lfa_backups.define_singleton_method(:flex_repairs) { {} }
        end
        super(was)
      end
    end)
    @hubs[0].drop_if { true }
    @s.interfaces['eth0'].neighbors.each_value.first.kill(Bfd::EVENT)
    @s.compute_labels
    refute first, 'the first computation saw no repair of 128'
    tell = -> { @s.events.select { _1.kind == :ti_lfa && _1.data.dig(:repair, :algorithm) == K && !_1.data.dig(:repair, :ended) } }
    assert_empty tell.call
    assert_equal 1, @s.events.count { _1.kind == :ti_lfa && _1.data.dig(:repair, :algorithm)&.zero? && !_1.data.dig(:repair, :ended) }
    @s.compute_labels
    @s.compute_labels
    assert_equal [2], tell.call.map { _1.data.dig(:repair, :routes) }, "told once, F's and D's label routes"
  end

  def backup_view(label)
    b = @s.ti_lfa_backups.labels[label]
    d = Daemon::Views.allocate.send(:backup_fields, @s, b)
    d[:backup]
  end

  private

  def identity(b)
    case b
    when TiLfa::Backups::Backup then [:backup, b.interface, b.gateway, b.repair.segments, b.repair.case]
    when TiLfa::Backups::Ecmp then [:ecmp]
    else [:unprotected, b.reason]
    end
  end

  def decisions(found)
    found.transform_values do |r|
      case r
      when TiLfa::Repair then [:repair, r.first_hop, r.segments, r.case, r.p, r.q]
      when TiLfa::Ecmp then [:ecmp]
      else [:unprotected, r.reason]
      end
    end
  end

  # Every router a Node-SID, and every edge between routers, or across a
  # network, an Adj-SID: no repair is short of a SID, so the decisions
  # are the graph's alone.
  def with_sids(g, lsas, algorithm: nil)
    routers = g.nodes.reject { g.pseudonode?(_1) }
    adj = {}
    routers.each do |f|
      g.neighbors(f).each do |w|
        if g.pseudonode?(w)
          g.neighbors(w).each { |t| adj[[f, t, nil]] = 1 unless t == f }
        else
          g.keys(f, w).each { |k| adj[[f, w, k]] = 1 }
        end
      end
    end
    TiLfa::Graph.from_area(lsas, node_sids: routers.to_h { [_1, 1] }, adj_sids: adj, algorithm: algorithm)
  end

  # 3 to 8 routers, a spanning chain plus random links, some over one
  # network; random metrics. Router 1 is the root.
  def random_area(rng)
    n = rng.rand(3..8)
    rid = ->(x) { "10.255.0.#{x}" }
    pairs = (2..n).map { [rng.rand(1...(_1)), _1] }
    rng.rand(0..n).times do
      a, b = rng.rand(1..n), rng.rand(1..n)
      pairs << [a, b] unless a == b
    end
    links = Hash.new { |h, k| h[k] = [] }
    pairs.each_with_index do |(a, b), i|
      m = rng.rand(1..20)
      base = A['10.1.0.0'] + (4 * i)
      [[a, b, base + 1], [b, a, base + 2]].each do |from, to, mine|
        links[from] << { type: 1, id: rid.(to), data: Addr.to_s(mine), metric: m }
        links[from] << { type: 3, id: Addr.to_s(base), data: '255.255.255.252', metric: m }
      end
    end
    nets = []
    members = (1..n).to_a.sample(rng.rand(0..3), random: rng).sort
    if members.size >= 2
      dr = "10.200.0.#{members.first}"
      members.each { |x| links[x] << { type: 2, id: dr, data: "10.200.0.#{x}", metric: rng.rand(1..20) } }
      nets << Lsa.network(dr_address: dr, advr: rid.(members.first), mask: Addr.mask(24),
                          attached: members.map { rid.(_1) }, seq: 1)
    end
    routers = (1..n).map do |x|
      Lsa.router(advr: rid.(x), seq: 1, links: links[x] + [{ type: 3, id: rid.(x), data: '255.255.255.255', metric: 0 }])
    end
    [routers + nets, rid.(1)]
  end

  # A ring of 4 to 6 routers with a chord or two, random costs, each
  # router taking part in 128 under router 2's IGP FAD with no rules.
  # TI-LFA on every link of router 1.
  def random_lab(rng)
    n = rng.rand(4..6)
    pairs = (1..n).map { [_1, (_1 % n) + 1] }
    rng.rand(1..2).times do
      a, b = rng.rand(1..n), rng.rand(1..n)
      pairs << [a, b] unless a == b || pairs.include?([a, b]) || pairs.include?([b, a])
    end
    lab = CoreLab.new(seed: rng.rand(1000))
    ifaces = Hash.new { |h, k| h[k] = [] }
    pairs.each_with_index do |(a, b), i|
      hub = lab.segment
      cost = rng.rand(1..20)
      ifaces[a] << [hub, "10.1.#{i}.1/30", { type: :p2p, cost: cost }]
      ifaces[b] << [hub, "10.1.#{i}.2/30", { type: :p2p, cost: cost }]
    end
    fad = { metric_type: 0, priority: 100, exclude_any: [], include_any: [], include_all: [], exclude_srlg: [] }
    all = (1..n).map do |x|
      r = lab.router("10.255.0.#{x}", *ifaces[x], [:passive, "10.255.0.#{x}/32"])
      r.opaque = true
      r.segment_routing = { srgb: [16_000 + (1000 * x), 1000], srlb: [15_000, 1000], index: x,
                            flex_algo: { K => { participate: true, index: 100 + x, definition: x == 2 ? fad : nil } } }
      r
    end
    s = all.first
    lab.start
    up = lab.run_until(600) do
      lab.synced?(*all) && lab.quiet?(*all) && s.sr_labels&.nodes&.size == n &&
        (2..n).all? { |x| s.flex_trees[[0, K]]&.routes&.key?([A["10.255.0.#{x}"], 32]) }
    end
    assert up, 'random lab did not converge'
    lab.advance(10)
    lab.run_until(60) { lab.quiet?(*all) }
    s.ti_lfa = { interfaces: s.interfaces.each_value.reject(&:passive?).to_h { [_1.name, :link] } }
    s
  end

  def num(name) = @systems.index(name) + 1
  def rid(name) = "10.255.0.#{num(name)}"

  # A label as the entry writes it: a number, or an Adj-SID of +from+ on
  # the link numbered +link+, as its SRLB gave it.
  def label(l)
    return l if l.is_a?(Integer)

    from, to, link = l[:adj]
    r = @routers[from]
    r.adj_labels.fetch([@ifname[[from, link]], A[rid(to)]])
  end

  def router_at(gateway) = @gateways.fetch(gateway)

  # The entry on a CoreLab, converged, then TI-LFA at S on its link to the
  # entry's failure.
  def lab(entry, fib: false, spf: {})
    t = entry[:topology]
    @systems = Fault.flex_algo_systems(entry[:name])
    lab = @lab = CoreLab.new
    @hubs = []
    ifaces = Hash.new { |h, k| h[k] = [] }
    attrs = Hash.new { |h, k| h[k] = {} }
    @ifname = {}
    @gateways = {}
    t[:links].each_with_index do |(a, b, metric, there, back), i|
      hub = lab.segment
      @hubs << hub
      base = A['10.1.0.0'] + (4 * i)
      [[a, base + 1, there || {}], [b, base + 2, back || there || {}]].each do |n, addr, at|
        name = "eth#{ifaces[n].size}"
        ifaces[n] << [hub, "#{Addr.to_s(addr)}/30", { type: :p2p, cost: metric }]
        attrs[n][name] = at unless at.empty?
        @ifname[[n, i]] = name
        @gateways[addr] = n
      end
    end
    (t[:lans] || {}).each_with_index do |(_, l), j|
      hub = lab.segment
      l[:members].each_with_index do |(n, metric, at), m|
        name = "eth#{ifaces[n].size}"
        ifaces[n] << [hub, "10.200.#{j}.#{m + 1}/24", { cost: metric, priority: n == l[:dr] ? 10 : 1 }]
        attrs[n][name] = at unless at.nil? || at.empty?
        @ifname[[n, "lan#{j}"]] = name
        @gateways[A["10.200.#{j}.#{m + 1}"]] = n
      end
    end
    @routers = @systems.to_h do |n|
      i = num(n)
      r = lab.router("10.255.0.#{i}", *ifaces[n], [:passive, "10.255.0.#{i}/32"], spf: n == 'S' ? spf : {})
      r.opaque = true
      fad = entry[:fads][n] && Fault.flex_algo_fad(entry[:fads][n])
      definition = fad && { metric_type: fad.metric_type, priority: fad.priority,
                            exclude_any: entry[:fads][n].fetch(:exclude_any, []), include_any: [], include_all: [],
                            exclude_srlg: [] }
      flex = Array(t[:not_taking_part]).include?(n) ? {} : { K => { participate: true, definition: definition,
                                                                    index: Array(t[:no_flex_sid]).include?(n) ? nil : 100 + i } }
      r.segment_routing = { srgb: [16_000 + (1000 * i), 1000], srlb: [15_000, 1000], index: i,
                            link_attributes: attrs[n], flex_algo: flex }
      [n, r]
    end
    @s = @routers['S']
    all = @routers.values
    if fib
      @kernel = Fib::Memory.new
      Fib::Manager.new(loop: lab.loop, backend: @kernel, reconcile: 3600).attach(@s)
    end
    lab.start
    dest = [A[rid('D')], 32]
    up = lab.run_until(300) do
      @s.routes[dest] && @s.flex_trees[[0, K]]&.routes&.key?(dest) && lab.synced?(*all) && lab.quiet?(*all) &&
        @s.sr_labels&.nodes&.size == all.size
    end
    assert up, "#{entry[:name]}: no route"
    lab.advance(10)
    assert lab.run_until(60) { lab.quiet?(*all) }
    want = entry[:expect][:ti_lfa]
    name = if t[:lans]&.values&.any? { |l| l[:dr] == want[:failure] && l[:members].any? { _1[0] == 'S' } }
             @ifname[['S', 'lan0']]
           else
             i = t[:links].index { _1.first(2).sort == ['S', want[:failure]].sort }
             @ifname[['S', i]]
           end
    @s.ti_lfa = { interfaces: { name => want[:mode] } }
  end
end
