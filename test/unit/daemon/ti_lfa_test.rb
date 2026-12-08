# frozen_string_literal: true

require 'test/unit'
require 'tmpdir'
require 'ospfv2/daemon'
require 'ospfv2/daemon/api'
require 'ospfv2/command_line/shell'

# TI-LFA in ospfd, step 2a of docs/design/ti-lfa.md: the statements, the
# backups in show.routes and show.labels, show.ti_lfa and the ti_lfa
# event; and 2b, the backups in the kernel (Fib::Memory) at the metric
# plus 100, the sysctls, show.fib's rows. On the fake clock over Hub.
#
#   ospfd 1.1.1.1 --eth1 [LAN 10.0.0.0/24]-- 2.2.2.2
#        |  eth2 10.0.13.0/30                  | 10.0.23.0/30
#        +---------------- 3.3.3.3 ------------+
#
# Every link at 10. TI-LFA on eth1, the LAN: 2.2.2.2's loopback is
# repaired through 3.3.3.3, the neighbor case, with 2.2.2.2's index in
# 3.3.3.3's SRGB.
class TestDaemonTiLfa < Test::Unit::TestCase
  include OSPFv2

  BASE = ['set routing-options router-id 1.1.1.1',
          'set protocols ospf area 0 interface eth1 metric 10',
          'set protocols ospf area 0 interface eth2 interface-type p2p',
          'set protocols ospf area 0 interface eth2 metric 10',
          'set protocols ospf area 0 interface lo passive',
          'set protocols ospf source-packet-routing node-segment ipv4-index 1'].freeze
  TI_LFA = ['set protocols ospf backup-spf-options use-post-convergence-lfa',
            'set protocols ospf backup-spf-options use-source-packet-routing',
            'set protocols ospf area 0 interface eth1 post-convergence-lfa'].freeze

  def setup
    @dir = Dir.mktmpdir('ospfd-ti-lfa')
    @path = File.join(@dir, 'ospfd.conf')
    @loop = EventLoop.new(clock: Clock::Fake.new, on_error: ->(e) { raise e })
    lan = Transport::Hub.new
    p13 = Transport::Hub.new
    p23 = Transport::Hub.new
    @system = Daemon::FakeSystem.new
    @system.set('eth1', '10.0.0.1/24')
    @system.set('eth2', '10.0.13.1/30')
    @system.set('lo', '1.1.1.1/32')
    @hubs = { 'eth1' => lan, 'eth2' => p13 }
    @b = peer('2.2.2.2', 1, ['e0', '10.0.0.2/24', lan, {}], ['e1', '10.0.23.1/30', p23, { type: :p2p }])
    @c = peer('3.3.3.3', 2, ['e0', '10.0.13.2/30', p13, { type: :p2p }], ['e1', '10.0.23.2/30', p23, { type: :p2p }])
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def peer(rid, i, *links)
    r = Core::Instance.new(router_id: rid, loop: @loop)
    links.each do |name, addr, hub, opts|
      r.add_interface(name: name, address: addr, transport: Transport::Loopback.new(hub, addr.split('/').first),
                      cost: 10, **opts)
    end
    r.add_interface(name: 'lo', address: "#{rid}/32", passive: true)
    r.opaque = true
    r.segment_routing = { srgb: [16_000 + (1000 * i), 8_000], srlb: [15_000, 1_000], index: i + 1 }
    r.start
    r
  end

  def daemon(lines)
    File.write(@path, lines.join("\n"))
    @d = Daemon.new(config_path: @path, loop: @loop, system: @system,
                    transport: ->(name, ip) { Transport::Loopback.new(@hubs.fetch(name), ip) }, logger: ->(*) {})
    @d.start
    ok = @loop.run_until(180) do
      r = @d.instance
      r && r.neighbors.count(&:full?) == 2 && r.sr_labels&.nodes&.size == 3 &&
        r.routes.key?([Core::Addr.to_i('2.2.2.2'), 32]) && @b.neighbors.count(&:full?) == 2
    end
    assert ok, @d.views.neighbors.inspect
    @loop.advance(30)
  end

  def route(prefix) = @d.views.routes[:routes].find { _1[:prefix] == prefix }

  def test_backups_in_the_views
    daemon(BASE + TI_LFA)
    r = route('2.2.2.2/32')
    assert_equal({ address: '10.0.13.2', interface: 'eth2', labels: [18_002], case: 'neighbor', protects: 'link',
                   path: ['1.1.1.1', '3.3.3.3', '2.2.2.2'], p: '3.3.3.3', q: '3.3.3.3' }, r[:backup])
    refute route('3.3.3.3/32').key?(:backup), 'not through eth1'
    refute route('10.0.0.0/24').key?(:backup), 'our own network on eth1'

    label = @d.views.labels.find { _1[:fec] == '2.2.2.2/32' }
    assert_equal r[:backup], label[:backup], "the Prefix-SID's label route"

    t = @d.views.ti_lfa
    assert_equal [true, true, 30, ['eth1']], t.values_at(:enabled, :kernel, :maximum_labels, :interfaces)
    row = t[:areas]['0.0.0.0'][:protecting].first
    assert_equal({ interface: 'eth1', neighbor: '2.2.2.2:10.0.0.2', mode: 'link', protected: 1, ecmp: 1, fallback: 0,
                   unprotected: {}, algorithm: 0 }, row, 'the network by its show.topology id; 10.0.23.0/30 at 20 both ways')
    assert_operator t[:areas]['0.0.0.0'][:trees], :>, 0

    # One event each time the summary changed while the area converged;
    # none while it stays.
    ev = -> { @loop.call { @d.instance.events.select { _1.kind == :ti_lfa } } }
    last = ev.().last
    assert_equal 'TI-LFA: eth1 network 10.0.0.2: 1 protected, 1 ecmp (RFC 9855)', last.message
    assert_equal [true, 1, 1], [last.data[:enabled], last.data[:protecting].first[:protected], last.data[:protecting].first[:ecmp]]
    n = ev.().size
    @loop.advance(60)
    assert_equal n, ev.().size
  end

  def test_off_by_commit
    daemon(BASE + TI_LFA)
    assert @d.views.ti_lfa[:enabled]
    assert_empty @d.configure(['delete protocols ospf area 0 interface eth1 post-convergence-lfa'])
    assert @d.commit[:ok]
    assert_equal({ enabled: false }, @d.views.ti_lfa)
    refute route('2.2.2.2/32').key?(:backup)
  end

  def test_a_commit_without_backup_spf_options_is_refused
    daemon(BASE)
    assert_empty @d.configure(['set protocols ospf area 0 interface eth1 post-convergence-lfa'])
    r = @d.commit
    refute r[:ok]
    assert_include r[:errors].join("\n"), 'needs backup-spf-options use-post-convergence-lfa'
    assert_equal({ enabled: false }, @d.views.ti_lfa)
  end

  def test_api_info_lists_it
    assert_include Daemon::Api::METHODS.keys, 'show.ti_lfa'
    assert_include Daemon::Events::KINDS, 'ti_lfa'
  end

  # ospf-cli: Junos's and IOS XE's names, ospfd's own tables.
  def test_ospf_cli_forms
    daemon(BASE + TI_LFA)
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    cov = sh.execute('show ospf backup coverage')
    assert_match(/at most 30 labels; backups in the kernel/, cov)
    assert_match(/^Interface\s+Neighbor\s+Mode\s+Algo\s+Protected/, cov)
    assert_match(/^eth1\s+2\.2\.2\.2:10\.0\.0\.2\s+link\s+0\s+1\s+1\s+0\s+-$/, cov)
    assert_equal cov, sh.execute('show ip ospf fast-reroute prefix-summary')
    spf = sh.execute('show ospf backup spf')
    assert_match(%r{^2\.2\.2\.2/32\s+10\.0\.13\.2\s+eth2\s+18002\s+neighbor, P 3\.3\.3\.3, Q 3\.3\.3\.3$}, spf)
    assert_match(%r{^  path 1\.1\.1\.1 3\.3\.3\.3 2\.2\.2\.2$}, spf)
    assert_match(%r{^10\.0\.23\.0/30\s+another primary next hop \(ECMP\)$}, spf)
    assert_equal spf, sh.execute('show ip ospf rib')
    assert_equal 'TI-LFA is off', CommandLine::Format.render(:ti_lfa, :junos, { 'enabled' => false })
  end

  # ---- step 2b: the kernel ----

  def kernel = @d.fib.backend.table

  def backup_route
    kernel[[Core::Addr.to_i('2.2.2.2'), 32, 120]]
  end

  # The backup beside its route, at 20 + 100, one next hop pushing its
  # labels; the sysctls asked for the TI-LFA interface; show.fib's row.
  def test_the_backup_goes_into_the_kernel
    daemon(BASE + TI_LFA)
    assert_equal [['eth1']], @system.ti_lfa_calls.uniq
    primary = kernel[[Core::Addr.to_i('2.2.2.2'), 32, 20]]
    assert_equal [['eth1', Core::Addr.to_i('10.0.0.2'), nil]], primary.next_hops
    assert_equal [['eth2', Core::Addr.to_i('10.0.13.2'), 18_002]], backup_route.next_hops
    refute kernel.key?([Core::Addr.to_i('10.0.23.0'), 30, 120]), 'ECMP: no backup route'
    row = @d.views.fib[:routes].find { _1[:prefix] == '2.2.2.2/32' && _1[:metric] == 120 }
    assert_equal [true, :installed, [{ interface: 'eth2', gateway: '10.0.13.2', labels: [18_002] }]],
                 row.values_at(:backup, :state, :want)
    refute @d.views.fib[:routes].find { _1[:prefix] == '2.2.2.2/32' && _1[:metric] == 20 }.key?(:backup)
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    assert_match(%r{^2\.2\.2\.2/32 +\*\[OSPF/10\] metric 20, TI-LFA backup, kernel metric 120, push 18002$},
                 sh.execute('show route protocol ospf'))
    assert_match(/via 10\.0\.13\.2, eth2, TI-LFA backup, kernel metric 120, push 18002$/, sh.execute('show ip route ospf'))
  end

  # The host refuses the sysctls: computed and shown, not installed, and
  # said once.
  def test_without_the_sysctls_nothing_is_installed
    @system.ti_lfa_answer = 'Permission denied'
    daemon(BASE + TI_LFA)
    assert_nil backup_route
    assert_equal false, @d.views.ti_lfa[:kernel]
    assert route('2.2.2.2/32')[:backup], 'still computed'
  end

  # A backup that pushes labels needs the host to take MPLS.
  def test_without_mpls_a_labelled_backup_stays_out
    @system.mpls_answer = 'no mpls_router'
    daemon(BASE + TI_LFA)
    assert_nil backup_route
  end

  # Off by commit, or the route gone: its backup leaves the kernel.
  def test_a_backup_is_withdrawn
    daemon(BASE + TI_LFA)
    assert backup_route
    @loop.call { @b.remove_interface('lo') }
    assert @loop.run_until(60) { backup_route.nil? }
    refute kernel.key?([Core::Addr.to_i('2.2.2.2'), 32, 20])
  end

  def test_off_by_commit_withdraws_the_backups
    daemon(BASE + TI_LFA)
    assert backup_route
    assert_empty @d.configure(['delete protocols ospf area 0 interface eth1 post-convergence-lfa'])
    assert @d.commit[:ok]
    assert_nil backup_route
    assert_equal false, @d.fib.backups_on
  end

  # 3.3.3.3 moves its SRGB: only the backup's label changes, no route and
  # no label of ours, and the kernel follows.
  def test_a_backup_alone_changes
    daemon(BASE + TI_LFA)
    assert_equal 18_002, backup_route.next_hops[0][2]
    @loop.call { @c.segment_routing = { srgb: [19_000, 8_000], srlb: [15_000, 1_000], index: 3 } }
    # Within seconds, not at the FIB's reconcile (60 s), which would hide it.
    assert @loop.run_until(10) { backup_route&.next_hops&.dig(0, 2) == 19_002 }, backup_route.inspect
  end

  # ---- step 2c: carrier loss ----

  # eth1 loses carrier. The kernel takes the backup by itself (the root
  # test, kernel_backup_test.rb); ospfd kills the neighbor at once and
  # converges onto eth2, so labelled traffic does not wait for the dead
  # interval. The backup then has nothing left to protect.
  def test_carrier_loss_converges_at_once
    daemon(BASE + TI_LFA)
    @system.carrier('eth1', false)
    to_b = -> { kernel[[Core::Addr.to_i('2.2.2.2'), 32, 20]]&.next_hops }
    moved = -> { @d.instance.routes[[Core::Addr.to_i('2.2.2.2'), 32]].next_hops.map(&:interface) == ['eth2'] }
    assert @loop.run_until(1) { moved.() && backup_route.nil? }, to_b.().inspect
    assert_equal [['eth2', Core::Addr.to_i('10.0.13.2'), 18_002]], to_b.()
    label = @d.views.labels.find { _1[:fec] == '2.2.2.2/32' }
    assert_equal ['eth2'], label[:next_hops].map { _1[:interface] }, 'the label route too'
  end

  # eth1 loses carrier right after another change
  # (docs/design/ti-lfa-held-backups.md). The change put SPF in the RFC
  # 8405 back-off's long wait, and our router-LSA within MinLSInterval
  # (RFC 2328 section 12.4) of its last origination. The route to
  # 2.2.2.2 stays on eth1 in the table until SPF runs, 5 s later, and its
  # backup stays in the kernel all that time. The kernel route takes the
  # backup's next hop at once (docs/design/ti-lfa-repair-on-detection.md).
  # Then SPF moves the route to eth2 and the backup goes.
  def test_carrier_loss_in_the_long_wait_keeps_the_backup
    daemon(BASE + TI_LFA)
    assert_empty @d.configure(['set protocols ospf area 0 interface eth2 metric 11'])
    assert @d.commit[:ok]
    spf = @d.instance.spf
    assert @loop.run_until(5) { spf.state == :long_wait && !spf.pending? }, spf.state.inspect
    held = backup_route.next_hops
    assert_equal [['eth2', Core::Addr.to_i('10.0.13.2'), 18_002]], held
    @system.carrier('eth1', false)
    to_b = -> { kernel[[Core::Addr.to_i('2.2.2.2'), 32, 20]]&.next_hops }
    assert @loop.run_until(1) { !@d.instance.interfaces.key?('eth1') }
    @loop.advance(1)
    assert spf.pending?, 'SPF waits out the long delay'
    assert_equal ['eth1'], @d.instance.routes[[Core::Addr.to_i('2.2.2.2'), 32]].next_hops.map(&:interface),
                 'the table still goes out eth1'
    assert_equal held, to_b.(), 'the kernel route is repaired'
    assert_equal held, backup_route&.next_hops, 'its backup is still in the kernel'
    assert_equal({ address: '10.0.13.2', interface: 'eth2', labels: [18_002], case: 'neighbor', protects: 'link',
                   path: ['1.1.1.1', '3.3.3.3', '2.2.2.2'], p: '3.3.3.3', q: '3.3.3.3', held: true, active: true },
                 route('2.2.2.2/32')[:backup])
    row = @d.views.ti_lfa[:areas]['0.0.0.0'][:protecting].first
    assert_equal ['eth1', true], row.values_at(:interface, :held)
    ev = @loop.call { @d.instance.events.select { _1.kind == :ti_lfa && _1.data[:protecting] } }.last
    assert_match(/held until SPF/, ev.message)
    assert @loop.run_until(6) { backup_route.nil? }, backup_route.inspect
    assert_equal [['eth2', Core::Addr.to_i('10.0.13.2'), 18_002]], to_b.(), 'SPF moved the route'
    assert_empty @d.views.ti_lfa[:areas].values.flat_map { _1[:protecting] }
  end

  # The label route for 2.2.2.2's Prefix-SID in our SRGB, as the kernel
  # holds it.
  def label_to_b
    label = @loop.call { @d.instance.sr_labels.in_labels['2.2.2.2/32'] }
    @d.fib.backend.labels[label]&.next_hops
  end

  # SPF in its long wait, as above. Then the LAN goes silent, carrier
  # kept, and BFD says Down (docs/design/ti-lfa-repair-on-detection.md):
  # ospfd kills 2.2.2.2 (RFC 5882 section 10.1.2). The kernel would keep
  # the route out eth1, so ospfd takes the repair itself, at once (RFC
  # 5286 section 4, RFC 9855 section 1): the route and its label route go
  # out eth2 with the backup's labels. SPF, 5 s later, ends the repair.
  def test_bfd_down_in_the_long_wait_takes_the_repair
    daemon(BASE + TI_LFA)
    assert_equal [['eth1', Core::Addr.to_i('10.0.0.2'), nil]], label_to_b, 'PHP toward 2.2.2.2'
    assert_empty @d.configure(['set protocols ospf area 0 interface eth2 metric 11'])
    assert @d.commit[:ok]
    spf = @d.instance.spf
    assert @loop.run_until(5) { spf.state == :long_wait && !spf.pending? }, spf.state.inspect
    @hubs['eth1'].drop_if { true }
    @loop.call do
      nbr = @d.instance.interfaces['eth1'].neighbors.each_value.find { _1.router_id == Core::Addr.to_i('2.2.2.2') }
      nbr.kill(Core::Bfd::EVENT)
    end
    to_b = -> { kernel[[Core::Addr.to_i('2.2.2.2'), 32, 20]]&.next_hops }
    repaired = [['eth2', Core::Addr.to_i('10.0.13.2'), 18_002]]
    assert @loop.run_until(1) { to_b.() == repaired }, to_b.().inspect
    assert spf.pending?, 'SPF waits out the long delay'
    assert @d.instance.interfaces['eth1'].up?, 'carrier kept'
    assert_equal repaired, label_to_b, "2.2.2.2's SID in 3.3.3.3's SRGB (RFC 9855 section 7.1)"
    assert_equal repaired, backup_route&.next_hops, 'the backup stays'
    assert_equal true, route('2.2.2.2/32')[:backup][:active]
    ev = @loop.call { @d.instance.events.select { _1.kind == :ti_lfa && _1.data[:repair] } }.last
    # 2.2.2.2/32 and 10.0.23.0/30: at metric 11 on eth2, the latter is no
    # longer ECMP.
    assert_match(/repairing 2 routes after BFD down of 2\.2\.2\.2 on eth1/, ev.message)
    assert_equal({ interface: 'eth1', neighbor: '2.2.2.2', reason: 'BFD down', routes: 2, algorithm: 0 }, ev.data[:repair])
    assert_equal true, @d.views.fib[:routes].find { _1[:prefix] == '2.2.2.2/32' && _1[:metric] == 20 }[:repair]
    row = @d.views.labels.find { _1[:fec] == '2.2.2.2/32' }
    assert_equal [{ address: '10.0.13.2', interface: 'eth2', label: 18_002, backup: true }], row[:next_hops]
    assert_equal true, row[:backup][:active]
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    assert_match(%r{^2\.2\.2\.2/32 +\*\[OSPF/10\] metric 20, TI-LFA repair until SPF, push 18002$},
                 sh.execute('show route protocol ospf'))
    assert_match(/via 10\.0\.13\.2, eth2, TI-LFA repair until SPF, push 18002$/, sh.execute('show ip route ospf'))
    # SPF moves the route: the same next hop, now the primary's own.
    assert @loop.run_until(6) { !spf.pending? && @d.instance.routes[[Core::Addr.to_i('2.2.2.2'), 32]].next_hops.map(&:interface) == ['eth2'] }
    assert_equal repaired, to_b.()
    assert_nil backup_route
    refute route('2.2.2.2/32').key?(:backup)
    assert_equal repaired, label_to_b
  end

  # ---- step 3: node protection ----

  # node-protection on eth1 by commit, with no restart. 2.2.2.2's own
  # loopback has nothing that avoids 2.2.2.2: the link's backup, marked
  # fallback. The row names the neighbor, not the network.
  def test_node_protection_by_commit
    daemon(BASE + TI_LFA)
    assert_empty @d.configure(['set protocols ospf area 0 interface eth1 post-convergence-lfa node-protection'])
    assert @d.commit[:ok]
    assert_equal({ address: '10.0.13.2', interface: 'eth2', labels: [18_002], case: 'neighbor', protects: 'link',
                   path: ['1.1.1.1', '3.3.3.3', '2.2.2.2'], p: '3.3.3.3', q: '3.3.3.3', fallback: true },
                 route('2.2.2.2/32')[:backup])
    row = @d.views.ti_lfa[:areas]['0.0.0.0'][:protecting].first
    assert_equal({ interface: 'eth1', neighbor: '2.2.2.2', mode: 'node', protected: 1, ecmp: 1, fallback: 1,
                   unprotected: {}, algorithm: 0 }, row)
    ev = @loop.call { @d.instance.events.select { _1.kind == :ti_lfa } }.last
    assert_equal 'TI-LFA: eth1 2.2.2.2 (node): 1 protected, 1 ecmp, 1 fallback (RFC 9855)', ev.message
    assert backup_route, 'the fallback goes into the kernel as any backup'
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    assert_match(/^eth1\s+2\.2\.2\.2\s+node\s+0\s+1\s+1\s+1\s+-$/, sh.execute('show ospf backup coverage'))
    assert_match(%r{^2\.2\.2\.2/32\s+10\.0\.13\.2\s+eth2\s+18002\s+neighbor, P 3\.3\.3\.3, Q 3\.3\.3\.3, fallback$},
                 sh.execute('show ospf backup spf'))
  end
end
