# frozen_string_literal: true

require 'test/unit'
require 'json'
require 'open3'

# Fib::Netlink against a real kernel table, in a throwaway network
# namespace. Needs root and iproute2:
#
#   sudo ruby -Ilib -Itest test/integration/netlink_test.rb
class TestFibNetlink < Test::Unit::TestCase
  ROOT = File.expand_path('../..', __dir__)

  def setup
    omit('needs root for network namespaces') unless Process.uid.zero?
    omit('needs iproute2') unless system('which ip > /dev/null')
    @ns = "nl#{Process.pid % 10_000}"
    sh "ip netns add #{@ns}"
    sh "ip -n #{@ns} link set lo up"
    { 'eth1' => '10.9.0.1/24', 'eth2' => '10.9.1.1/24' }.each do |dev, addr|
      sh "ip -n #{@ns} link add #{dev} type veth peer name #{dev}x"
      sh "ip -n #{@ns} addr add #{addr} dev #{dev}"
      sh "ip -n #{@ns} link set #{dev}x up"
      sh "ip -n #{@ns} link set #{dev} up"
    end
  end

  def teardown
    system("ip netns del #{@ns} 2>/dev/null") if @ns
  end

  def sh(cmd) = system(cmd) || raise("failed: #{cmd}")

  def probe(ops, **opts)
    out, err, st = Open3.capture3({ 'NETLINK_OPTS' => JSON.generate(opts) }, 'ip', 'netns', 'exec', @ns,
                                  RbConfig.ruby, "-I#{ROOT}/lib", "#{ROOT}/test/support/netlink_probe.rb",
                                  JSON.generate(ops))
    assert st.success?, err
    out.lines.map { |l| JSON.parse(l) }
  end

  # What iproute2 sees, one line per route.
  def kernel(proto = 89)
    `ip -n #{@ns} route show proto #{proto} table all`.lines.map(&:strip).reject(&:empty?)
  end

  # ---- SR-MPLS (docs/design/sr-ospf.md, step 4, PR 6): label routes
  # and pushes in a real kernel, read back by iproute2 and by dump.

  def mpls!
    omit('needs the mpls_router module') unless File.exist?('/proc/sys/net/mpls/platform_labels')
    sh "ip netns exec #{@ns} sysctl -qw net.mpls.platform_labels=100000"
  end

  def test_label_routes_and_a_push
    mpls!
    r = probe([['add_label', 16_004, [['eth1', '10.9.0.2', 17_004]]],
               ['add_label', 16_002, [['eth1', '10.9.0.2', nil]]],
               ['add_label', 16_001, [['lo', nil, nil]]],
               ['add_label', 16_005, [['eth1', '10.9.0.2', 17_005], ['eth2', '10.9.1.2', 18_005]]],
               ['replace', '10.255.0.4/32', [['eth1', '10.9.0.2', 17_004]], 20],
               ['dump_labels'], ['dump']])
    assert_equal [{ 'ok' => true }] * 5, r.first(5)
    assert_equal ['label 16001 pop dev lo', 'label 16002 pop via 10.9.0.2 dev eth1',
                  'label 16004 swap 17004 via 10.9.0.2 dev eth1',
                  'label 16005 swap 17005 via 10.9.0.2 dev eth1, swap 18005 via 10.9.1.2 dev eth2'], r[5]['labels']
    assert_equal ['10.255.0.4/32 via 10.9.0.2 eth1 push 17004 metric 20'], r[6]['routes']
    shown = `ip -n #{@ns} -M route show proto 89`
    assert_match(/16004 as to 17004 via inet 10.9.0.2 dev eth1/, shown)
    assert_match(/encap mpls\s+17004 via 10.9.0.2 dev eth1/, `ip -n #{@ns} route show proto 89`)
    r = probe([['delete_label', 16_004, []], ['delete_label', 16_004, []], ['dump_labels']])
    assert_equal [{ 'ok' => true }, { 'ok' => true }], r.first(2), 'gone already is fine'
    refute(r[2]['labels'].any? { _1.start_with?('label 16004') })
  end

  # Step 9c (docs/design/ti-lfa-hold.md): a batch leaves the kernel as
  # the same changes one by one do. Against 600 label routes: replaces of
  # routes there and gone, adds new and there already, deletes there and
  # gone, stacks, multipath, pops, a lookup through lo, a label the kernel
  # refuses (above platform_labels) and an interface that does not exist.
  def batch_ops
    h1 = ->(l, out) { [['eth1', '10.9.0.2', out]] }
    ops = []
    (16_000...16_300).each { ops << ['replace', _1, [['eth2', '10.9.1.2', [18_000, _1 + 2000]]]] }
    (16_600...16_700).each { ops << ['replace', _1, h1.(_1, _1 + 1000)] }
    (16_700...16_900).each { ops << ['add', _1, [['eth1', '10.9.0.2', _1], ['eth2', '10.9.1.2', _1 + 1]]] }
    (16_300...16_350).each { ops << ['add', _1, h1.(_1, 3)] }
    (16_350...16_550).each { ops << ['delete', _1, []] }
    (17_000...17_100).each { ops << ['delete', _1, []] }
    (16_900...16_947).each { ops << ['add', _1, [['lo', nil, nil]]] }
    ops << ['add', 16_947, h1.(16_947, nil)]
    ops << ['replace', 200_000, h1.(0, 17_000)]
    ops << ['replace', 16_949, [['nosuch', '10.9.0.2', 17_949]]]
    ops
  end

  def label_table = `ip -n #{@ns} -M route show proto 89`.lines.map(&:strip).sort

  def test_a_label_batch_does_what_one_by_one_does
    mpls!
    load = (16_000...16_600).map { ['add_label', _1, [['eth1', '10.9.0.2', _1 + 1000]]] }
    flush = (15_000...18_000).map { ['delete_label', _1, []] }
    ops = batch_ops
    assert_equal 1000, ops.size
    probe(load)
    one = probe(ops.map { |o, l, h| ["#{o}_label", l, h] }).map { _1['error'] }
    kernel_one = label_table
    probe(flush)
    assert_empty label_table
    probe(load)
    batch = probe([['label_batch', ops]]).first['results']
    assert_equal one, batch, 'each op, the same outcome'
    assert_equal 'Invalid argument', batch[-2]
    assert_equal 'no interface nosuch', batch[-1]
    assert_equal 52, batch.compact.size
    assert_equal kernel_one, label_table, 'the same label table'
    assert_equal 600 - 200 + 100 + 200 + 48, probe([['dump_labels']]).first['labels'].size
  end

  def test_replace_dump_and_delete
    r = probe([['replace', '10.1.0.0/16', [%w[eth1 10.9.0.2]], 20],
               ['replace', '0.0.0.0/0', [%w[eth2 10.9.1.2]], 20],
               ['dump']])
    assert_equal [{ 'ok' => true }, { 'ok' => true }], r[0, 2]
    assert_equal ['0.0.0.0/0 via 10.9.1.2 eth2 metric 20', '10.1.0.0/16 via 10.9.0.2 eth1 metric 20'], r[2]['routes']
    assert_include kernel, '10.1.0.0/16 via 10.9.0.2 dev eth1 metric 20'
    assert_include kernel, 'default via 10.9.1.2 dev eth2 metric 20'

    r = probe([['replace', '10.1.0.0/16', [%w[eth2 10.9.1.3]], 20], ['dump']])
    assert_equal ['0.0.0.0/0 via 10.9.1.2 eth2 metric 20', '10.1.0.0/16 via 10.9.1.3 eth2 metric 20'], r[1]['routes'],
                 'replace changes the route in place'

    r = probe([['delete', '10.1.0.0/16', [], 20], ['delete', '10.1.0.0/16', [], 20], ['dump']])
    assert_equal [{ 'ok' => true }, { 'ok' => true }], r[0, 2], 'deleting a route that is gone is fine'
    assert_equal ['0.0.0.0/0 via 10.9.1.2 eth2 metric 20'], r[2]['routes']
  end

  def test_multipath
    r = probe([['replace', '10.2.0.0/16', [%w[eth1 10.9.0.2], %w[eth2 10.9.1.2]], 20], ['dump']])
    assert_equal({ 'ok' => true }, r[0])
    assert_equal ['10.2.0.0/16 via 10.9.0.2 eth1, via 10.9.1.2 eth2 metric 20'], r[1]['routes']
    route = `ip -n #{@ns} route show 10.2.0.0/16`
    assert_match(/nexthop via 10\.9\.0\.2 dev eth1 weight 1/, route)
    assert_match(/nexthop via 10\.9\.1\.2 dev eth2 weight 1/, route)
  end

  def test_only_our_routes_are_seen_or_touched
    sh "ip -n #{@ns} route add 10.3.0.0/16 via 10.9.0.2 proto 188 metric 20"   # FRR's ospfd
    sh "ip -n #{@ns} route add 10.4.0.0/16 via 10.9.0.2 metric 20"             # static
    r = probe([['dump'], ['delete', '10.3.0.0/16', [], 20], ['delete', '10.4.0.0/16', [], 20]])
    assert_equal [], r[0]['routes']
    assert_equal 1, kernel(188).size, 'a route of another protocol is not deleted'
    assert_match(/10\.4\.0\.0/, `ip -n #{@ns} route show 10.4.0.0/16`)
  end

  def test_two_metrics_are_two_routes
    probe([['replace', '10.5.0.0/16', [%w[eth1 10.9.0.2]], 20], ['replace', '10.5.0.0/16', [%w[eth1 10.9.0.2]], 100]])
    assert_equal 2, kernel.count { |l| l.start_with?('10.5.0.0/16') }
    r = probe([['delete', '10.5.0.0/16', [], 20], ['dump']])
    assert_equal ['10.5.0.0/16 via 10.9.0.2 eth1 metric 100'], r[1]['routes']
  end

  def test_other_table_and_protocol
    r = probe([['replace', '10.6.0.0/16', [%w[eth1 10.9.0.2]], 20], ['dump']], protocol: 200, table: 1000)
    assert_equal ['10.6.0.0/16 via 10.9.0.2 eth1 metric 20'], r[1]['routes']
    assert_match(/10\.6\.0\.0\/16 via 10\.9\.0\.2 dev eth1 metric 20/, `ip -n #{@ns} route show table 1000 proto 200`)
    assert_empty probe([['dump']])[0]['routes'], 'table 254, protocol 89 sees none of it'
  end

  def test_kernel_errors_come_back_as_messages
    r = probe([['replace', '10.7.0.0/16', [%w[eth1 192.0.2.1]], 20],
               ['replace', '10.7.0.0/16', [%w[nosuch 10.9.0.2]], 20]])
    assert_match(/unreachable|invalid/i, r[0]['error'])
    assert_equal 'no interface nosuch', r[1]['error']
  end

  # ---- review fixes ----

  def test_a_new_route_never_overwrites_another_protocols_route
    sh "ip -n #{@ns} route add 10.4.0.0/16 via 10.9.0.2 proto static metric 20"
    r = probe([['add', '10.4.0.0/16', [%w[eth2 10.9.1.2]], 20], ['add', '10.4.0.0/16', [%w[eth2 10.9.1.2]], 30]])
    assert_equal 'another route to 10.4.0.0/16 with metric 20 is in the kernel', r[0]['error']
    assert_equal({ 'ok' => true }, r[1], 'another metric is another route')
    assert_match(/10\.4\.0\.0\/16 via 10\.9\.0\.2 dev eth1 proto static metric 20/, `ip -n #{@ns} route show 10.4.0.0/16`)
  end

  def test_replace_re_adds_a_route_of_ours_that_went_away
    probe([['add', '10.8.0.0/16', [%w[eth1 10.9.0.2]], 20]])
    sh "ip -n #{@ns} route del 10.8.0.0/16 proto 89 metric 20"
    r = probe([['replace', '10.8.0.0/16', [%w[eth1 10.9.0.3]], 20], ['dump']])
    assert_equal({ 'ok' => true }, r[0])
    assert_equal ['10.8.0.0/16 via 10.9.0.3 eth1 metric 20'], r[1]['routes']
  end

  def test_an_address_label_does_not_rename_the_device
    sh "ip -n #{@ns} addr add 10.9.0.100/32 dev eth1 label eth1:vip"
    r = probe([['add', '10.10.0.0/16', [%w[eth1 10.9.0.2]], 20], ['dump']])
    assert_equal ['10.10.0.0/16 via 10.9.0.2 eth1 metric 20'], r[1]['routes']
  end
end
