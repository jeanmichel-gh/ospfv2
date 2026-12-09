# frozen_string_literal: true

require 'test/unit'
require 'tmpdir'
require 'ospfv2/daemon'
require 'ospfv2/daemon/api'
require 'ospfv2/command_line/shell'

# The hold in ospfd (docs/design/ti-lfa-hold.md, Part A, step 9b): the
# statement, show.ti_lfa's hold, the ti_lfa event, show.timers, ospf-cli's
# coverage forms, and the kernel (Fib::Memory). RFC 5286 Figure 5, ospfd
# as S, on the fake clock over Hub:
#
#   S 1.1.1.1 --eth0 1-- E 2.2.2.2 --1-- D 3.3.3.3
#     |eth1 1                             |  |
#   N2 4.4.4.4 -------------10------------+  |
#     S --eth2 10-- N1 5.5.5.5 -----10-------+
#
# eth0 loses carrier. S's new primary for D is N2, not loop-free before;
# D's routes stay on the repair, N2's Adj-SID to D, for the delay.
class TestDaemonTiLfaHold < Test::Unit::TestCase
  include OSPFv2
  A = ->(s) { Core::Addr.to_i(s) }

  BASE = ['set routing-options router-id 1.1.1.1',
          'set protocols ospf area 0 interface eth0 interface-type p2p',
          'set protocols ospf area 0 interface eth0 metric 1',
          'set protocols ospf area 0 interface eth1 interface-type p2p',
          'set protocols ospf area 0 interface eth1 metric 1',
          'set protocols ospf area 0 interface eth2 interface-type p2p',
          'set protocols ospf area 0 interface eth2 metric 10',
          'set protocols ospf area 0 interface lo passive',
          'set protocols ospf source-packet-routing node-segment ipv4-index 1',
          'set protocols ospf backup-spf-options use-post-convergence-lfa',
          'set protocols ospf backup-spf-options use-source-packet-routing',
          'set protocols ospf area 0 interface eth0 post-convergence-lfa'].freeze
  HOLD = 'set protocols ospf spf-options microloop-avoidance post-convergence-path delay 2000'

  def setup
    @dir = Dir.mktmpdir('ospfd-ti-lfa-hold')
    @path = File.join(@dir, 'ospfd.conf')
    @loop = EventLoop.new(clock: Clock::Fake.new, on_error: ->(e) { raise e })
    se, sn2, sn1, ed, n2d, n1d = Array.new(6) { Transport::Hub.new }
    @system = Daemon::FakeSystem.new
    @system.set('eth0', '10.0.0.1/30')
    @system.set('eth1', '10.0.1.1/30')
    @system.set('eth2', '10.0.2.1/30')
    @system.set('lo', '1.1.1.1/32')
    @hubs = { 'eth0' => se, 'eth1' => sn2, 'eth2' => sn1 }
    @e = peer('2.2.2.2', 2, ['e0', '10.0.0.2/30', se, 1], ['e1', '10.0.3.1/30', ed, 1])
    @d_ = peer('3.3.3.3', 3, ['e0', '10.0.3.2/30', ed, 1], ['e1', '10.0.4.2/30', n2d, 10], ['e2', '10.0.5.2/30', n1d, 10])
    @n2 = peer('4.4.4.4', 4, ['e0', '10.0.1.2/30', sn2, 1], ['e1', '10.0.4.1/30', n2d, 10])
    @n1 = peer('5.5.5.5', 5, ['e0', '10.0.2.2/30', sn1, 10], ['e1', '10.0.5.1/30', n1d, 10])
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def peer(rid, i, *links)
    r = Core::Instance.new(router_id: rid, loop: @loop)
    links.each do |name, addr, hub, cost|
      r.add_interface(name: name, address: addr, transport: Transport::Loopback.new(hub, addr.split('/').first),
                      cost: cost, type: :p2p)
    end
    r.add_interface(name: 'lo', address: "#{rid}/32", passive: true)
    r.opaque = true
    r.segment_routing = { srgb: [16_000 + (1000 * i), 1_000], srlb: [15_000, 1_000], index: i }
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
      r && r.neighbors.count(&:full?) == 3 && r.sr_labels&.nodes&.size == 5 && r.ti_lfa_backups&.routes&.key?('3.3.3.3/32')
    end
    assert ok, @d.views.neighbors.inspect
    @loop.advance(30)
    @sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
  end

  def kernel = @d.fib.backend.table[[A['3.3.3.3'], 32, 20]]&.next_hops&.map { |i, g, l| [i, g, Array(l)] }

  # eth0 loses carrier; E hears it too.
  def fail_eth0
    @hubs['eth0'].drop_if { true }
    @loop.call { @e.interfaces['e0'].neighbors.each_value.first.kill(Core::Bfd::EVENT) }
    @system.carrier('eth0', false)
  end

  def test_the_hold_in_the_views_and_the_kernel
    daemon(BASE + [HOLD])
    t = @d.views.ti_lfa
    assert_equal [2000, nil], t.values_at(:hold_delay_ms, :hold)
    assert_match(/^Microloop avoidance: post-convergence-path, delay 2000 ms \(local link down only\)$/,
                 @sh.execute('show ospf backup coverage'))
    assert_match(/^Microloop avoidance: enabled, post-convergence path, delay 2000 msec, local link down$/,
                 @sh.execute('show ip ospf fast-reroute prefix-summary'))
    b = @d.instance.ti_lfa_backups.routes['3.3.3.3/32']
    repair = [[b.interface, b.gateway, b.labels]]
    assert_equal 'eth1', b.interface, "N2's Adj-SID to D"
    fail_eth0
    assert @loop.run_until(2) { @d.instance.ti_lfa_hold&.holding? }, @d.instance.events.last(5).map(&:message).inspect
    assert_equal ['eth1'], @d.instance.routes[[A['3.3.3.3'], 32]].next_hops.map(&:interface), 'the table: SPF at once'
    assert_equal repair, kernel, 'the kernel: the repair'
    h = @d.views.ti_lfa[:hold]
    assert_equal ['holding', { interface: 'eth0', neighbor: '2.2.2.2', mode: 'link' }], h.values_at(:state, :failure)
    assert_operator h[:routes][0], :>=, 1
    assert_operator h[:remaining_ms], :<=, 2000
    assert_match(/^  Holding \d+ routes, failure eth0 2\.2\.2\.2 \(link\) on the repair, \d\.\d{3} s left$/,
                 @sh.execute('show ospf backup coverage'))
    assert_match(/^  Holding \d+ prefixes on the repair after eth0 2\.2\.2\.2 down, \d+ msec remaining$/,
                 @sh.execute('show ip ospf fast-reroute prefix-summary'))
    timer = @d.views.timers[:timers].find { _1[:name] == 'ti_lfa_hold' }
    assert_equal({ kind: 'ti_lfa' }, timer[:owner])
    ev = @loop.call { @d.instance.events.select { _1.kind == :ti_lfa && _1.data.dig(:repair, :held) } }.last
    assert_match(/holding \d+ routes on their repair for 2000 ms after SPF \(RFC 5286 section 4\.1\)/, ev.message)
    assert_equal [true, 0], ev.data[:repair].values_at(:held, :algorithm)
    assert @loop.run_until(3) { @d.instance.ti_lfa_hold.nil? }
    assert_equal [['eth1', A['10.0.1.2'], [20_003]]], kernel, "the staged primary: D's index in N2's SRGB"
    assert_nil @d.views.ti_lfa[:hold]
  end

  # A commit that changes the delay ends a hold that runs.
  def test_a_commit_ends_the_hold
    daemon(BASE + [HOLD])
    fail_eth0
    assert @loop.run_until(2) { @d.instance.ti_lfa_hold&.holding? }
    assert_empty @d.configure([HOLD.sub('2000', '3000')])
    assert @d.commit[:ok]
    h = @d.views.ti_lfa[:hold]
    assert_equal %w[ended config], h.values_at(:state, :reason)
    assert_match(/^  Hold ended \(config\): \d+ routes, failure eth0 2\.2\.2\.2 \(link\), waiting for SPF$/,
                 @sh.execute('show ospf backup coverage'))
  end
end
