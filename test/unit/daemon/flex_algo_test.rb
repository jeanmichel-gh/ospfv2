# frozen_string_literal: true

require 'test/unit'
require 'tmpdir'
require 'ospfv2/daemon'
require 'ospfv2/daemon/api'
require 'ospfv2/command_line/shell'

# Flex-algo in ospfd, step 4 of docs/design/flex-algo.md: the statements
# committed, show.flex_algo, the flex_algo event and ospf-cli's two
# forms. On the fake clock over Hub.
#
#   ospfd 1.1.1.1 --eth1 p2p-- 2.2.2.2 (a core instance, FAD 128 at priority 5)
class TestDaemonFlexAlgo < Test::Unit::TestCase
  include OSPFv2

  BASE = ['set routing-options router-id 1.1.1.1',
          'set protocols ospf area 0 interface eth1 interface-type p2p',
          'set protocols ospf area 0 interface lo passive',
          'set protocols ospf admin-groups red 1',
          'set protocols ospf source-packet-routing node-segment ipv4-index 1',
          'set routing-options flex-algorithm 128 definition metric-type delay-metric',
          'set routing-options flex-algorithm 128 definition priority 200',
          'set routing-options flex-algorithm 128 definition admin-groups exclude red',
          'set protocols ospf source-packet-routing flex-algorithm 128 node-segment ipv4-index 101',
          'set protocols ospf source-packet-routing flex-algorithm 129'].freeze
  DEF = { metric_type: 0, priority: 5, exclude_any: [], include_any: [], include_all: [], exclude_srlg: [] }.freeze

  def setup
    @dir = Dir.mktmpdir('ospfd-flex-algo')
    @path = File.join(@dir, 'ospfd.conf')
    @loop = EventLoop.new(clock: Clock::Fake.new, on_error: ->(e) { raise e })
    hub = Transport::Hub.new
    @system = Daemon::FakeSystem.new
    @system.set('eth1', '10.0.12.1/30')
    @system.set('lo', '1.1.1.1/32')
    @hubs = { 'eth1' => hub }
    @b = Core::Instance.new(router_id: '2.2.2.2', loop: @loop)
    @b.add_interface(name: 'e0', address: '10.0.12.2/30', type: :p2p, transport: Transport::Loopback.new(hub, '10.0.12.2'))
    @b.add_interface(name: 'lo', address: '2.2.2.2/32', passive: true)
    @b.opaque = true
    @b.segment_routing = { srgb: [16_000, 8_000], srlb: [15_000, 1_000], index: 2,
                           flex_algo: { 128 => { participate: true, index: 102, definition: DEF } } }
    @b.start
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def daemon(lines)
    File.write(@path, lines.join("\n"))
    @d = Daemon.new(config_path: @path, loop: @loop, system: @system,
                    transport: ->(name, ip) { Transport::Loopback.new(@hubs.fetch(name), ip) }, logger: ->(*) {})
    @d.start
    assert @loop.run_until(120) { @d.instance&.neighbors&.any?(&:full?) && @b.flex_algo(0)[128]&.dig(:winner, :router_id) == '1.1.1.1' }
    @loop.advance(10)
  end

  def rows = @d.views.flex_algo[:algorithms]

  # docs/design/flex-algo.md, "API and CLI": one row per area and
  # configured algorithm, the winner first among the candidates.
  def test_show_flex_algo
    daemon(BASE)
    a, b = rows
    assert_equal({ area: '0.0.0.0', algorithm: 128, configured: true, participating: true, reason: nil,
                   winner: { router_id: '1.1.1.1', self: true, scope: 'area', priority: 200, metric_type: 'delay',
                             calc_type: 0, exclude_any: [1], include_any: [], include_all: [], exclude_srlg: [], flags: [] },
                   candidates: [{ router_id: '1.1.1.1', priority: 200 }, { router_id: '2.2.2.2', priority: 5 }],
                   findings: [],
                   # Step 5: eth1 sends no delay, so the delay metric prunes it
                   # (RFC 9350 section 13, rule 5). Our own SID has NP clear: no
                   # label route.
                   routes: [{ prefix: '1.1.1.1/32', metric: 10, index: 101, label: nil,
                              next_hops: [{ interface: 'lo', address: nil }] }],
                   pruned: [{ router_id: '1.1.1.1', link_type: 'p2p', link_id: '2.2.2.2', link_data: '10.0.12.1',
                              rule: 'no_metric' }] }, a)
    assert_equal [129, false, 'no FAD'], b.values_at(:algorithm, :participating, :reason)
    assert_include Daemon::Api::METHODS.keys, 'show.flex_algo'
    assert_include Daemon::Events::KINDS, 'flex_algo'
    sids = @b.extended_prefixes(0).dig('1.1.1.1', :prefixes, '1.1.1.1/32', :sids).map { [_1[:algorithm], _1[:sid]] }
    assert_equal [[0, 1], [128, 101]], sids
  end

  # no-participate by commit, then taken away: an event each way.
  def test_no_participate_by_commit
    daemon(BASE)
    ev = -> { @loop.call { @d.instance.events.select { _1.kind == :flex_algo && _1.data[:algorithm] == 128 } } }
    before = ev.().size
    assert_empty @d.configure(['set protocols ospf source-packet-routing flex-algorithm 128 no-participate'])
    assert @d.commit[:ok]
    @loop.advance(10)
    assert_equal [false, 'not configured to participate'], rows.first.values_at(:participating, :reason)
    assert_equal({ area: '0.0.0.0', algorithm: 128, participating: false, winner: nil, reason: 'not configured to participate' },
                 ev.().last.data)
    assert @loop.run_until(30) { @b.router_information(0).dig('1.1.1.1', :algorithms) == [0] }
    assert_empty @d.configure(['delete protocols ospf source-packet-routing flex-algorithm 128 no-participate'])
    assert @d.commit[:ok]
    assert @loop.run_until(30) { @b.router_information(0).dig('1.1.1.1', :algorithms) == [0, 128] }
    assert_equal before + 2, ev.().size
  end

  # Step 5: with the IGP metric eth1 is kept, so b's SID for 128 gets a
  # label route, PHP, algorithm 128 in show.labels and show mpls label.
  def test_labels_per_algorithm
    daemon(BASE)
    refute(@d.views.labels.any? { _1[:algorithm] == 128 }, 'eth1 sends no delay: pruned')
    assert_empty @d.configure(['set routing-options flex-algorithm 128 definition metric-type igp-metric'])
    assert @d.commit[:ok]
    assert @loop.run_until(30) { @d.views.labels.any? { _1[:label] == 16_102 } }
    row = @d.views.labels.find { _1[:label] == 16_102 }
    assert_equal [128, '2.2.2.2/32', 'php'], row.values_at(:algorithm, :fec, :op)
    assert_equal 0, @d.views.labels.find { _1[:label] == 16_002 }[:algorithm]
    assert_equal [{ prefix: '2.2.2.2/32', index: 102, label: 16_102 }],
                 rows.first[:routes].select { _1[:prefix] == '2.2.2.2/32' }.map { _1.slice(:prefix, :index, :label) }
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    out = sh.execute('show mpls label')
    assert_match(/^Label +Op +Kind +Algo +FEC/, out)
    assert_match(/^16102 +php +prefix_sid +128 +2\.2\.2\.2\/32 +eth1 /, out)
    fa = sh.execute('show ospf flex-algorithm')
    assert_match(%r{^  Route 2\.2\.2\.2/32 metric 20, index 102, label 16102, via 10\.0\.12\.2 eth1$}, fa)
    assert_match(%r{^  Route 2\.2\.2\.2/32 metric 20, index 102, label 16102, via 10\.0\.12\.2 eth1$},
                 sh.execute('show ip ospf flex-algo'))
  end

  def test_ospf_cli_forms
    daemon(BASE)
    sh = CommandLine::Shell.new(CommandLine::LocalClient.new(Daemon::Api.new(@d, path: '/unused')))
    out = sh.execute('show ospf flex-algorithm')
    assert_match(/^Flex-algorithm 128, area 0\.0\.0\.0: taking part$/, out)
    assert_match(/^  Winner 1\.1\.1\.1 \(self\), area scope, priority 200, metric delay, calculation 0$/, out)
    assert_match(/^  Exclude any 1; include any -; include all -; exclude SRLG -; flags -$/, out)
    assert_match(/^  Candidates 1\.1\.1\.1 \(200\), 2\.2\.2\.2 \(5\)$/, out)
    assert_match(/^Flex-algorithm 129, area 0\.0\.0\.0: not taking part, no FAD$/, out)
    assert_match(/^  Pruned 1\.1\.1\.1 p2p link 2\.2\.2\.2 data 10\.0\.12\.1: no_metric$/, out)
    ios = sh.execute('show ip ospf flex-algo')
    assert_match(/^Area 0\.0\.0\.0$/, ios)
    assert_match(/^ Flex-Algo 128: participating$/, ios)
    assert_match(/^  Winner FAD from 1\.1\.1\.1 \(this router\), priority 200, metric type delay, calculation type 0$/, ios)
    assert_match(/^ Flex-Algo 129: not participating \(no FAD\)$/, ios)
    assert_equal 'No flexible algorithm configured', CommandLine::Format.render(:flex_algo, :junos, { 'algorithms' => [] })
  end
end
