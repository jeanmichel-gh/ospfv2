# frozen_string_literal: true

require 'test/unit'
require 'json'
require 'open3'
require 'rbconfig'

# A TI-LFA backup route in the Linux kernel (docs/design/ti-lfa.md, step
# 2b), through ospfd's Fib::Netlink and System#ti_lfa, in network
# namespaces: the route to 192.0.2.2/32 at metric 20 on the link to b, its
# backup at 120 on the link to c pushing two labels. b's end of the link
# goes down, so a's link loses carrier, and the kernel must take the backup
# by itself, with no daemon running. isis's test/interop/kernel_backup_test.rb
# is the model.
#
#   sudo -E env "PATH=$PATH" bundle exec ruby -Ilib -Itest test/integration/kernel_backup_test.rb
#
# Root, iproute2 and the mpls_iptunnel module; omitted without them.
class TestKernelBackup < Test::Unit::TestCase
  ROOT = File.expand_path('../..', __dir__)

  def setup
    why = missing
    omit(why) if why
    @ns = { a: "okb#{Process.pid % 10_000}a", b: "okb#{Process.pid % 10_000}b", c: "okb#{Process.pid % 10_000}c" }
    @ns.each_value { |n| sh("ip netns add #{n}") }
    sh("ip link add pri netns #{@ns[:a]} type veth peer name pri netns #{@ns[:b]}")
    sh("ip link add bak netns #{@ns[:a]} type veth peer name bak netns #{@ns[:c]}")
    { a: [%w[pri 10.1.0.1], %w[bak 10.2.0.1]], b: [%w[pri 10.1.0.2]], c: [%w[bak 10.2.0.2]] }.each do |k, ifs|
      sh("ip -n #{@ns[k]} link set lo up")
      ifs.each do |name, addr|
        sh("ip -n #{@ns[k]} addr add #{addr}/24 dev #{name}")
        sh("ip -n #{@ns[k]} link set #{name} up")
      end
    end
  end

  def teardown
    @ns&.each_value { |n| system("ip netns del #{n} 2>/dev/null") }
  end

  def missing
    return 'needs root for network namespaces' unless Process.uid.zero?
    return 'needs iproute2' unless system('which ip > /dev/null')
    return 'needs the mpls_iptunnel module, to push labels' unless File.read('/proc/modules').include?('mpls_iptunnel')
    nil
  rescue Errno::ENOENT
    'needs /proc/modules'
  end

  def sh(cmd)
    out, err, st = Open3.capture3(cmd)
    raise "#{cmd}: #{err}" unless st.success?
    out
  end

  def in_a(*argv)
    out, err, st = Open3.capture3('ip', 'netns', 'exec', @ns[:a], RbConfig.ruby, "-I#{ROOT}/lib", *argv)
    assert st.success?, err
    out
  end

  def probe(ops) = in_a("#{ROOT}/test/support/netlink_probe.rb", JSON.generate(ops)).lines.map { JSON.parse(_1) }

  def sysctl(name) = sh("ip netns exec #{@ns[:a]} sysctl -n net.ipv4.conf.#{name}.ignore_routes_with_linkdown").strip

  def via = sh("ip -n #{@ns[:a]} route get 192.0.2.2").lines.first

  # The kernel marks a route on a link that lost carrier after its link
  # watch runs, within tens of milliseconds (isis's docs/ti-lfa.md). Wait
  # up to a second.
  def until_via(pattern)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    line = via
    until line.match?(pattern) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
      line = via
    end
    line
  end

  def test_the_kernel_takes_the_backup_on_carrier_loss
    out = in_a('-e', 'require "ospfv2/daemon/system"; print OSPFv2::Daemon::System.new.ti_lfa(%w[pri bak]).inspect')
    assert_equal 'nil', out
    assert_equal %w[1 1 1 1], %w[all default pri bak].map { sysctl(_1) }

    r = probe([['add', '192.0.2.2/32', [['pri', '10.1.0.2', 18_002]], 20],
               ['add', '192.0.2.2/32', [['bak', '10.2.0.2', [20_004, 22_002]]], 120],
               ['dump']])
    assert_equal [{ 'ok' => true }, { 'ok' => true }], r.first(2)
    assert_equal ['192.0.2.2/32 via 10.1.0.2 pri push 18002 metric 20',
                  '192.0.2.2/32 via 10.2.0.2 bak push 20004/22002 metric 120'], r[2]['routes'], 'read back as sent'
    assert_match(/encap mpls\s+18002 via 10.1.0.2 dev pri/, via)

    sh("ip -n #{@ns[:b]} link set pri down")
    took = %r{encap mpls\s+20004/22002 via 10.2.0.2 dev bak}
    assert_match(took, until_via(took), 'the kernel took the backup')

    sh("ip -n #{@ns[:b]} link set pri up")
    assert_match(/dev pri/, until_via(/dev pri/), 'and the route again when carrier is back')
  end

  # Step 2c: what ospfd learns of it. System#links reads IFF_RUNNING, which
  # a veth loses when its far end goes down while IFF_UP stays; and
  # LinkWatch hears the kernel's RTM_NEWLINK at once.
  WATCH = <<~'RUBY'
    require 'ospfv2/daemon/system'
    sys = OSPFv2::Daemon::System.new
    q = Queue.new
    w = sys.watch_links { q << true }
    l = sys.links['pri']
    puts "before #{l.up} #{l.running}"
    $stdout.flush
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Timeout.timeout(2) { q.pop }
    ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round
    l = sys.links['pri']
    puts "after #{l.up} #{l.running} #{ms}"
    w.stop
  RUBY

  def test_ospfd_sees_carrier_loss_at_once
    Open3.popen3('ip', 'netns', 'exec', @ns[:a], RbConfig.ruby, "-I#{ROOT}/lib", '-rtimeout', '-e', WATCH) do |_i, o, e, t|
      first = o.gets&.strip
      assert_equal 'before true true', first, -> { e.read }
      sh("ip -n #{@ns[:b]} link set pri down")
      line = o.gets&.strip
      assert t.value.success?, -> { e.read }
      up, running, ms = line.split.drop(1)
      assert_equal %w[true false], [up, running], 'IFF_UP stays, IFF_RUNNING goes'
      assert_operator ms.to_i, :<, 1000, 'the watch heard it'
    end
  end
end
