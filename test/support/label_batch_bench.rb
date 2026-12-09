# frozen_string_literal: true

# Times ospfd's label route swap through Fib::Netlink (docs/design/
# ti-lfa-hold.md, "9c, measured"): N label routes on eth1 replaced by
# routes on eth2, one by one (replace_label) or as one batch
# (label_batch). Run as root inside a namespace with eth1, eth2 and
# net.mpls.platform_labels set, as test/integration/netlink_test.rb makes:
#
#   ip netns exec NS ruby -Ilib test/support/label_batch_bench.rb one 1000 3
#
# MODE is one or batch. Prints one line per run, in ms, of the swap alone.
# A library without label_batch (master before 9c) can time "one" too.

require 'ospfv2/fib/netlink'

mode, n, runs = ARGV.fetch(0), Integer(ARGV.fetch(1)), Integer(ARGV.fetch(2, '3'))
nl = OSPFv2::Fib::Netlink.new
a = ->(s) { OSPFv2::Core::Addr.to_i(s) }
on = ->(dev, gw, base) { (0...n).map { |i| OSPFv2::Fib::Label.new(16_000 + i, [[dev, a[gw], base + i]]) } }
runs.times do |r|
  from, to = r.even? ? [on.('eth1', '10.9.0.2', 20_000), on.('eth2', '10.9.1.2', 30_000)] : [on.('eth2', '10.9.1.2', 30_000), on.('eth1', '10.9.0.2', 20_000)]
  from.each { nl.replace_label(_1) } if r.zero?
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  if mode == 'batch'
    errs = nl.label_batch(to.map { [:replace, _1] }).compact
    raise errs.first unless errs.empty?
  else
    to.each { nl.replace_label(_1) }
  end
  ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) * 1000
  got = nl.dump_labels
  raise "#{got.size} label routes, not #{n}" unless got.size == n && got.sort_by(&:label) == to
  puts format('%s %d run %d: %.1f ms', mode, n, r + 1, ms)
end
nl.dump_labels.each { nl.delete_label(_1) }
