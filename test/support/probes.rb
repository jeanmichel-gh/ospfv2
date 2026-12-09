# frozen_string_literal: true

# Sends a flow of identified UDP probes, one every INTERVAL seconds, and
# writes when each went. Run inside a network namespace by MicroLoopLab
# (docs/design/ti-lfa-hold.md, step 9a):
#
#   ruby probes.rb SRC DST COUNT INTERVAL BASE_PORT OUT
#
# Probe n, from 0, leaves SRC from UDP port BASE_PORT + n to DST port 9,
# with the kernel's TTL (64), so a capture anywhere names it by its source
# port, as the catalog's packets are named. OUT gets a JSON line [n, when]
# per probe, when on the wall clock, in seconds. Sends on a fixed
# schedule: a late probe does not push the ones after it.

require 'socket'
require 'json'

src, dst, count, interval, base, out = ARGV
count = Integer(count)
interval = Float(interval)
base = Integer(base)
start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
File.open(out, 'w') do |f|
  f.sync = true
  count.times do |n|
    wait = start + (n * interval) - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sleep wait if wait.positive?
    s = UDPSocket.new
    s.bind(src, base + n)
    begin
      s.send(format('probe %06d', n), 0, dst, 9)
    rescue SystemCallError => e
      warn "probe #{n}: #{e.message}"
    ensure
      s.close
    end
    f.puts JSON.generate([n, Process.clock_gettime(Process::CLOCK_REALTIME).round(4)])
  end
end
