# frozen_string_literal: true

require 'time'
require_relative 'ti_lfa_lab'

# RFC 5286 Figure 5 on real routers, to see a micro-loop packet by packet
# (docs/design/ti-lfa-hold.md, step 9a): the catalog's
# ti_lfa_rfc5286_figure_5 in network namespaces, as TiLfaLab builds it,
# every router installing its routes and label routes in its kernel, and
# a host H behind N2 sending a flow to D.
#
#       H          S-E 1, E-D 1, N2-S 1
#       |          S-N1 10, N1-D 10, N2-D 10
#       N2 --1-- S --1-- E --1-- D
#        \        \_10_ N1 _10_/ |
#         \_________10___________/
#
# Before the failure N2 reaches D through S (3 against 10). S's link to E
# fails: S takes its repair, N2's Adj-SID to D, through N2; S's SPF then
# installs the plain route through N2. If N2 has not run its own SPF yet,
# it still sends D's traffic to S: a loop, until N2 converges.
#
# With SR, the routers put D's traffic in D's Prefix-SID: N2 sends H's
# packets to S with D's label in S's SRGB, and S forwards them by that
# label route, not its IP route. So S's forwarding is read from the
# route the flow takes: the label route when it arrives labelled.
#
# The proof, as the design asks, not only loss:
# - S's kernel takes the repair (out toN2, the repair's labels: N2's
#   Adj-SID to D), then S's SPF's route (out toN2, D's Prefix-SID in N2's
#   SRGB);
# - N2's kernel still sends D through S after S's route changed;
# - a probe, named by its UDP source port, arrives at S from N2, goes back
#   to N2 from S not on the repair, and arrives at S again, its TTL lower
#   (the top label's TTL when labelled, else the IP TTL).
#
# n2_delay holds N2's first SPF after a change (RFC 8405's initial and
# short delays; FRR's "timers throttle spf"), so the loop repeats: the
# controlled run. Without it the run is natural convergence.
#
# Every core router runs with link_watch, as ospfd does, so a link that
# loses carrier goes at once. H is 10.9.0.2, N2's toH 10.9.0.1. Root,
# iproute2 and the MPLS modules; FRR for frr: ['N2'].
class MicroLoopLab < TiLfaLab
  NAME = :ti_lfa_rfc5286_figure_5
  HOST = '10.9.0.2'
  BASE_PORT = 40_000
  # A probe every 10 ms, as the design asks.
  INTERVAL = 0.01
  # RFC 8405's holddown (10 s) and MinLSInterval (5 s, RFC 2328 12.4)
  # both past before the failure: N2's SPF waits its initial delay, and
  # S's new router-LSA goes at once.
  QUIET = 11

  # One capture: what +netns+ receives on +iface+.
  Capture = Struct.new(:netns, :iface)
  # A probe seen in a capture: its number, labels top first, IP TTL, and
  # when, on the wall clock.
  Seen = Struct.new(:seq, :labels, :ttl, :at)

  attr_reader :n2_delay, :s_hold

  # +s_hold+: S holds its repair that long after SPF, in seconds
  # (docs/design/ti-lfa-hold.md, step 9b), or nil for none.
  def initialize(prefix, frr: [], n2_delay: nil, s_hold: nil)
    super(prefix, NAME, frr: frr)
    @n2_delay = n2_delay
    @s_hold = s_hold
  end

  def destination = router_id('D')

  # Runs the flow, +count+ probes from H to D, and takes S's link to E
  # down (E's end, so S loses carrier) +fail_after+ seconds in. Returns
  # the measurement (MicroLoopLab::Run).
  #
  # +before_cut+, if given, is called once the lab is quiet, before S's
  # snapshot is made fresh: a test changes the database there.
  def run(count: 600, fail_after: 1.5, before_cut: nil)
    settled_repair
    hold_frr_n2
    ok = wait_for(30) { kernel_route('S') == :primary && kernel_route('N2') == :through_s }
    raise "the kernels do not forward D through E yet: S #{s_route_line} N2 #{n2_route_line}\n#{report}" unless ok

    sleep QUIET
    before_cut&.call(self)
    fresh_snapshot('S') if @s_hold
    ok = wait_for(30) { kernel_route('S') == :primary && kernel_route('N2') == :through_s }
    raise "the kernels do not forward D through E after S's SPF run: S #{s_route_line} N2 #{n2_route_line}" unless ok
    repair = Array(state('S').dig('ti_lfa', "#{destination}/32", 'labels'))
    raise "S has no repair to D: #{state('S')['ti_lfa'].inspect}" if repair.empty?

    probes = File.join(@dir, 'probes.jsonl')
    samples = { 'S' => [], 'S_mpls' => [], 'N2' => [] }
    failed_at = nil
    seen = capture_all(s_from_n2: Capture.new(ns('S'), 'toN2'), n2_from_s: Capture.new(ns('N2'), 'toS'),
                       d_from_e: Capture.new(ns('D'), 'toE'), d_from_n1: Capture.new(ns('D'), 'toN1'),
                       d_from_n2: Capture.new(ns('D'), 'toN2')) do
      stop = false
      pollers = samples.keys.map do |r|
        Thread.new do
          samples[r] << [now, route_line(r)] until stop
        end
      end
      pid = Process.spawn('ip', 'netns', 'exec', sender_ns, RbConfig.ruby, "#{ROOT}/test/support/probes.rb", HOST,
                          destination, count.to_s, INTERVAL.to_s, BASE_PORT.to_s, probes,
                          %i[out err] => [File.join(@dir, 'probes.log'), 'a'])
      sleep fail_after
      failed_at = now
      far_end_down('S', 'E')
      Process.wait(pid)
      sleep 0.5
      stop = true
      pollers.each(&:join)
    end
    sleep 1.5 # the state files, once a second, past S's SPF run
    sent = File.readlines(probes).to_h { JSON.parse(_1) }
    Run.new(failed_at: failed_at, sent: sent, seen: seen, samples: samples, n2_delay: @n2_delay, repair: repair,
            s_spf: spf_runs('S'), n2_spf: frr?('N2') ? nil : spf_runs('N2'), s_hold: state('S')['hold'])
  end

  # What S's hold would count against the failure now: the changes since
  # its last SPF run read the database.
  def since_spf(name) = Array(state(name)['since_spf'])

  # How many SPF runs +name+ has made.
  def spf_count(name) = state(name)['spf'].to_a.last&.fetch('n', nil)

  # The algorithm-0 Prefix-SID indexes +name+ holds for +prefix+ from
  # +advr+'s extended prefix LSAs.
  def prefix_sids(name, advr, prefix)
    sids = state(name).dig('extended_prefixes', router_id(advr), 'prefixes', prefix, 'sids').to_a
    sids.select { _1['algorithm'].to_i.zero? }.map { _1['sid'] }
  end

  # S's hold compares the database at the failure with the one its last
  # SPF run read (docs/design/ti-lfa-hold.md, "When"), and starts only if
  # every change is the failure. An opaque LSA runs no SPF, so one that
  # came after S's last run stays in that comparison and stops the hold
  # (other_changes): twice in CI with FRR as N2 (2026-12-09, run
  # 48419625159). When something has changed, S runs SPF once before the
  # cut, so the failure is the only change.
  #
  # Then S waits out RFC 8405's holddown (10 s), so the failure's SPF run
  # takes the initial delay, as without this run, and not the long one.
  # A change during that wait asks for one more run.
  def fresh_snapshot(name, tries: 3)
    clean = lambda do
      s = state(name)
      Array(s['since_spf']).empty? && s['spf_state'] == 'quiet'
    end
    tries.times do
      return if clean.call

      unless since_spf(name).empty?
        runs = spf_count(name)
        Process.kill('USR1', state(name).fetch('pid'))
        ran = wait_for(30) { spf_count(name) != runs && !state(name)['spf_pending'] }
        raise "#{name} did not run SPF when asked: #{state(name)['spf'].inspect}" unless ran
      end
      wait_for(30) { state(name)['spf_state'] == 'quiet' } or raise "#{name}'s SPF did not return to quiet"
    end
    # The last wait may have left it clean.
    return if clean.call

    raise "#{name}'s database kept changing without SPF: #{since_spf(name).inspect}"
  end

  # The wall clock, in seconds.
  def now = Process.clock_gettime(Process::CLOCK_REALTIME)

  # The route +name+'s kernel picks for H's traffic to D, as it forwards
  # it: S's for what comes in from N2, N2's for what comes in from H.
  # S_mpls is S's label route for D's Prefix-SID in S's SRGB, the label
  # N2 puts on it.
  def route_line(name)
    cmd = case name
          when 'S_mpls' then ['ip', '-n', ns('S'), '-f', 'mpls', 'route', 'get', (srgb('S') + number('D')).to_s]
          else ['ip', '-n', ns(name), 'route', 'get', destination, 'from', HOST, 'iif', name == 'S' ? 'toN2' : 'toH']
          end
    IO.popen(cmd, err: File::NULL, &:read).lines.first.to_s.strip
  end

  def s_route_line = route_line('S')
  def n2_route_line = route_line('N2')

  def kernel_route(name) = Run.classify(name, route_line(name), [])

  # S's (or N2's) SPF runs from its state file: [when, delay].
  def spf_runs(name)
    Array(state(name)['spf']).map { [Time.iso8601(_1['time']).to_f, _1['delay']] }
  end

  # The measurement of one run, every time in ms from the failure.
  class Run
    attr_reader :failed_at, :sent, :seen, :samples, :n2_delay

    def initialize(failed_at:, sent:, seen:, samples:, n2_delay:, repair:, s_spf:, n2_spf:, s_hold: nil)
      @failed_at = failed_at
      @s_hold = s_hold
      @repair = repair
      @sent = sent
      @seen = seen
      @samples = samples
      @n2_delay = n2_delay
      @s_spf = s_spf
      @n2_spf = n2_spf
    end

    # The labels a route line pushes, top first: "encap mpls A/B" for an
    # IP route, "as to A/B" for a label route.
    def self.labels(line) = line[%r{(?:encap mpls|as to)\s+([\d/]+)}, 1].to_s.split('/').map(&:to_i)

    # What a kernel's route to D is: S's (and S_mpls's) :primary (out toE),
    # :repair (out toN2 with the repair's labels), :converged (out toN2,
    # other labels or none); N2's :through_s or :direct (out toD); else
    # :other.
    def self.classify(name, line, repair)
      if name.start_with?('S')
        return :repair if line.include?('dev toN2') && !repair.empty? && labels(line).first(repair.size) == repair
        return :converged if line.include?('dev toN2')
        return :primary if line.include?('dev toE')
      else
        return :through_s if line.include?('dev toS')
        return :direct if line.include?('dev toD')
      end
      :other
    end

    def ms(t) = t && ((t - @failed_at) * 1000).round

    def classify(name, line) = self.class.classify(name, line, @repair)

    # Which of S's routes the flow takes: its label route when most
    # probes arrive at S labelled, else its IP route.
    def s_key
      at_s = @seen[:s_from_n2]
      labelled = at_s.count { !_1.labels.empty? }
      labelled * 2 > at_s.size ? 'S_mpls' : 'S'
    end

    # Each change of +name+'s kernel route: [ms, kind, the line].
    def changes(name)
      last = nil
      @samples.fetch(name).filter_map do |t, line|
        kind = classify(name, line)
        next if kind == last

        last = kind
        [ms(t), kind, line]
      end
    end

    # When +name+'s kernel route first was +kind+ after the failure, ms.
    def first(name, kind)
      t, = @samples.fetch(name).find { |at, line| at >= @failed_at && classify(name, line) == kind }
      ms(t)
    end

    def repair_ms = first(s_key, :repair)
    def s_spf_ms = first(s_key, :converged)
    def n2_converged_ms = first('N2', :direct)

    # S's SPF runs after the failure, by its state: [ms, delay].
    def s_spf_runs = @s_spf.select { _1.first >= @failed_at }.map { [ms(_1.first), _1.last] }
    def n2_spf_runs = @n2_spf&.select { _1.first >= @failed_at }&.map { [ms(_1.first), _1.last] }

    # Whether N2's kernel still sent D through S at its last sample before
    # S's route changed to its SPF's, and at its first sample after.
    def n2_through_s_after_s_spf?
      return false unless s_spf_ms

      t = @failed_at + (s_spf_ms / 1000.0)
      after = @samples['N2'].find { _1.first >= t } or return false
      classify('N2', after.last) == :through_s
    end

    # The probes that looped: arrived at S from N2, went back to N2 from
    # S not on the repair (its labels not the repair's), and arrived at S
    # again with a lower TTL.
    # { seq => { s: [ttls at S], n2: [ttls at N2, not on the repair] } }.
    def looped
      at_s = @seen[:s_from_n2].group_by(&:seq)
      back = @seen[:n2_from_s].reject { _1.labels.first(@repair.size) == @repair }.group_by(&:seq)
      at_s.filter_map do |seq, list|
        ttls = list.map(&:ttl)
        plain = back[seq] or next
        next unless ttls.size >= 2 && ttls.uniq.size >= 2 && plain.any? { |p| p.ttl < ttls.max && p.ttl > ttls.min }

        [seq, { s: ttls, n2: plain.map(&:ttl) }]
      end.to_h
    end

    # The probes D received, by the link they came on.
    def at_d
      { e: @seen[:d_from_e], n1: @seen[:d_from_n1], n2: @seen[:d_from_n2] }.transform_values { |l| l.map(&:seq).uniq }
    end

    def reached = at_d.values.flatten.uniq
    def lost = @sent.keys - reached
    def lost_before_failure = lost.select { @sent[_1] < @failed_at }

    # Runs of consecutive numbers, "a-b" or "a".
    def self.ranges(nums)
      nums.sort.slice_when { |a, b| b != a + 1 }.map { _1.size == 1 ? _1.first.to_s : "#{_1.first}-#{_1.last}" }
    end

    # When the first and last looping probe were sent, ms.
    def loop_window
      seqs = looped.keys
      return nil if seqs.empty?

      [ms(@sent[seqs.min]), ms(@sent[seqs.max])]
    end

    # The proof of a loop, as the design asks: the repair taken, then S's
    # SPF route, N2 still through S then, and a probe that looped.
    def loop_proven?
      !repair_ms.nil? && !s_spf_ms.nil? && repair_ms < s_spf_ms && n2_through_s_after_s_spf? && !looped.empty?
    end

    # S's hold after SPF, when it has one configured: the last SPF run's
    # decision ("started", or why not), and when the hold started and
    # ended (ms from the failure), with how many routes and why it ended.
    def hold
      return nil unless @s_hold

      ev = Array(@s_hold['events']).map { _1.merge('ms' => ms(Time.iso8601(_1['time']).to_f)) }.select { _1['ms'] >= 0 }
      start = ev.find { _1['held'] }
      done = ev.find { _1['ended'] }
      { decision: @s_hold['decision'], started_ms: start&.[]('ms'), routes: start&.[]('routes'),
        ended_ms: done&.[]('ms'), reason: done&.[]('reason') }
    end

    def summary
      l = looped
      seq, example = l.min_by { |s, _| s }
      {
        n2_delay: @n2_delay, sent: @sent.size, reached_d: reached.size, lost: lost.size,
        lost_ranges: self.class.ranges(lost), lost_before_failure: lost_before_failure.size,
        repair_ms: repair_ms, s_spf_ms: s_spf_ms, n2_converged_ms: n2_converged_ms,
        s_spf_runs: s_spf_runs, n2_spf_runs: n2_spf_runs,
        n2_through_s_after_s_spf: n2_through_s_after_s_spf?,
        looped: l.size, loop_window_ms: loop_window,
        example: seq && { probe: seq, sent_ms: ms(@sent[seq]), ttls_at_s: example[:s].first(4),
                          ttls_at_n2: example[:n2].first(4), crossings: example[:s].size + example[:n2].size },
        at_d: at_d.transform_values(&:size),
        s_route: s_key, repair: @repair, s_changes: changes(s_key).map { _1.first(2) },
        n2_changes: changes('N2').map { _1.first(2) },
        polls: @samples.transform_values(&:size),
        hold: hold,
        loop_proven: loop_proven?
      }
    end
  end

  private

  # H behind N2, and every router's kernel ready to forward: IPv4 and
  # MPLS forwarding, the label table past every SRGB, routes through a
  # link that lost carrier passed over (Daemon::System#mpls and #ti_lfa),
  # and no reverse path filter, since nobody routes back to H.
  def prepare
    sh "ip netns add #{sender_ns}"
    sh "ip link add toH netns #{ns('N2')} type veth peer name toN2 netns #{sender_ns}"
    sh "ip -n #{ns('N2')} addr add 10.9.0.1/24 dev toH"
    sh "ip -n #{sender_ns} addr add #{HOST}/24 dev toN2"
    sh "ip -n #{ns('N2')} link set toH up"
    sh "ip -n #{sender_ns} link set lo up"
    sh "ip -n #{sender_ns} link set toN2 up"
    sh "ip -n #{sender_ns} route add default via 10.9.0.1"
    @systems.each do |s|
      n = ns(s)
      sh "ip netns exec #{n} sysctl -qw net.mpls.platform_labels=#{srgb(@systems.last) + SRGB_SIZE}"
      sh "ip netns exec #{n} sysctl -qw net.ipv4.ip_forward=1"
      ifaces = interfaces(s).map(&:name) + (s == 'N2' ? ['toH'] : [])
      ifaces.each do |i|
        sh "ip netns exec #{n} sysctl -qw net.mpls.conf.#{i}.input=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{i}.ignore_routes_with_linkdown=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{i}.rp_filter=0"
      end
      %w[all default].each do |c|
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{c}.ignore_routes_with_linkdown=1"
        sh "ip netns exec #{n} sysctl -qw net.ipv4.conf.#{c}.rp_filter=0"
      end
    end
  end

  # Every core router installs its routes and label routes, and hears
  # carrier as ospfd does; N2 holds its SPF for the controlled run.
  def core_options(name)
    out = { fib: true, link_watch: true }
    out[:spf] = { initial: @n2_delay, short: @n2_delay } if name == 'N2' && @n2_delay
    out[:ti_lfa] = { interfaces: ti_lfa_interfaces, hold: @s_hold } if name == 'S' && @s_hold
    out
  end

  # FRR's N2 holds its SPF with "timers throttle spf DELAY INITIAL-HOLD
  # MAX-HOLD", in ms, set once the area is up: FRR 10.5.1's ospfd, given
  # it in its startup configuration here, took signal 11 in
  # ospf_lsa_install during its first database exchange, four runs of
  # four (2026-12-09).
  def hold_frr_n2
    return unless @n2_delay && @frr.include?('N2')

    ms = (@n2_delay * 1000).round
    vtysh('N2', 'configure', 'router ospf', "timers throttle spf #{ms} #{ms} #{[ms, 5000].max}")
  end

  # Runs every capture at once around the block, each started and bound
  # before it runs (frames.rb), stopped a second after. Returns, per
  # capture, the probes it saw (Seen).
  def capture_all(captures)
    running = captures.to_h do |key, c|
      file = File.join(@dir, "capture-#{key}.jsonl")
      ready = File.join(@dir, "capture-#{key}.ready")
      FileUtils.rm_f(ready)
      pid = Process.spawn('ip', 'netns', 'exec', c.netns, RbConfig.ruby, "#{ROOT}/test/support/frames.rb", 'capture',
                          c.iface, ready, %i[out err] => file)
      [key, [pid, file, ready]]
    end
    started = wait_for(CAPTURE_START) { running.values.all? { |_, _, ready| File.exist?(ready) } }
    raise CaptureNotStarted, "captures did not start in #{CAPTURE_START} s" unless started

    yield
    sleep 1
    running.transform_values do |pid, file, _|
      Process.kill('TERM', pid)
      Process.wait(pid)
      File.readlines(file).filter_map { read_probe(_1) }
    end
  ensure
    running&.each_value do |pid, _, _|
      Process.kill('TERM', pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
  end

  # A captured frame as a probe (Seen), or nil: anything not UDP from a
  # probe's port. Its TTL is the top label's when labelled, else the IP
  # header's: a router swapping a label leaves the IP TTL as it is.
  def read_probe(line)
    type, hex, at = JSON.parse(line)
    payload = [hex].pack('H*')
    labels = []
    ttl = nil
    if type == 0x8847
      loop do
        word = payload.byteslice(4 * labels.size, 4)&.unpack1('N') or return nil
        ttl ||= word & 0xff
        labels << (word >> 12)
        break if word.anybits?(0x100)
      end
      payload = payload.byteslice((4 * labels.size)..)
    elsif type != 0x0800
      return nil
    end
    return nil unless payload.getbyte(9) == 17

    port = payload.byteslice((payload.getbyte(0) & 0xf) * 4, 2).unpack1('n')
    return nil unless port >= BASE_PORT && port < BASE_PORT + 10_000

    Seen.new(port - BASE_PORT, labels, ttl || payload.getbyte(8), at)
  rescue JSON::ParserError, NoMethodError
    nil
  end
end
