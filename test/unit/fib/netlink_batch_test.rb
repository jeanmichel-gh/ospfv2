# frozen_string_literal: true

require 'test/unit'
require 'timeout'
require 'ospfv2/fib/netlink'
require 'support/fake_netlink'

# Fib::Netlink's label batch and its bounded receive
# (docs/design/ti-lfa-hold.md, step 9c), over a fake netlink socket with
# a kernel's label table behind it. test/integration/netlink_test.rb does
# the same in a real kernel.
class TestFibNetlinkBatch < Test::Unit::TestCase
  F = OSPFv2::Fib
  A = ->(s) { OSPFv2::Core::Addr.to_i(s) }
  LINKS = { 'v0' => 3, 'v1' => 5, 'lo' => 1 }.freeze

  def nl(kernel, **opts) = F::Netlink.new(links: -> { LINKS }, socket: kernel, **opts)

  def swap(label, out, via = '10.0.12.2', dev = 'v0') = F::Label.new(label, [[dev, A[via], out]])

  # 1000 changes of every kind against a table of 600 label routes:
  # replaces of routes there and gone, adds new and already there,
  # deletes there and gone, stacks, multipath, pops, a lookup through lo,
  # and an interface that does not exist.
  def table = (16_000...16_600).map { swap(_1, _1 + 1000) }

  def changes
    ops = []
    (16_000...16_300).each { ops << [:replace, swap(_1, [18_000, _1 + 2000], '10.0.13.2', 'v1')] }
    (16_600...16_700).each { ops << [:replace, swap(_1, _1 + 1000)] }          # gone: re-added
    (16_700...16_900).each { ops << [:add, F::Label.new(_1, [['v0', A['10.0.12.2'], _1], ['v1', A['10.0.13.2'], _1 + 1]])] }
    (16_300...16_350).each { ops << [:add, swap(_1, 3)] }                      # there already
    (16_350...16_550).each { ops << [:delete, swap(_1, nil)] }
    (17_000...17_100).each { ops << [:delete, swap(_1, nil)] }                 # gone already
    (16_900...16_948).each { ops << [:add, F::Label.new(_1, [['lo', nil, nil]])] }
    ops << [:add, swap(16_948, nil)]
    ops << [:replace, swap(16_949, 17_949, '10.0.12.2', 'v9')]                 # no interface
    ops
  end

  # What the one-by-one path does with +ops+: a result per op.
  def one_by_one(n, ops)
    ops.map do |op, l|
      n.public_send(:"#{op}_label", l)
      nil
    rescue F::Error => e
      e
    end
  end

  def loaded
    k = FakeNetlink.new
    n = nl(k)
    table.each { n.add_label(_1) }
    k.messages.clear
    [k, n]
  end

  def test_a_batch_does_what_one_by_one_does
    k1, n1 = loaded
    k2, n2 = loaded
    ops = changes
    assert_equal 1000, ops.size
    want = one_by_one(n1, ops)
    got = n2.label_batch(ops)
    assert_equal want.map { _1&.message }, got.map { _1&.message }, 'each op, the same outcome'
    assert_equal want.map { _1&.class }, got.map { _1&.class }
    assert_equal 51, got.count(&:itself), '50 already there, and an unknown interface'
    assert_equal 'label 16300 is in the kernel already', got[600].message
    assert_equal 'no interface v9', got.last.message
    assert_equal k1.messages.sort, k2.messages.sort, 'the same messages, flags and all'
    assert(k2.messages.all? { |_, flags, _| (flags & FakeNetlink::NLM_F_ACK).nonzero? }, 'an ack asked on each')
    assert_equal k1.labels, k2.labels, 'the same table, octet for octet'
    assert_equal n1.dump_labels.map(&:to_s).sort, n2.dump_labels.map(&:to_s).sort
  end

  def test_datagrams_go_one_at_a_time_their_acks_read_first
    k, n = loaded
    k.unread_at_send.clear
    sends = k.sends
    n.label_batch(changes)
    assert_operator k.sends - sends, :>, 1, 'the batch is more than one datagram'
    assert_equal [0], k.unread_at_send.uniq, 'each datagram sent with no reply left unread'
    k2 = FakeNetlink.new
    n2 = nl(k2, datagram: 1000)
    n2.label_batch((16_000...16_100).map { [:add, swap(_1, _1 + 1)] })
    assert_operator k2.sends, :>=, 100 * 44 / 1000, 'no datagram over the limit'
    assert_equal 100, k2.labels.size
  end

  def test_a_refused_label_among_others
    k = FakeNetlink.new
    k.refuse[16_002] = Errno::ENODEV
    got = nl(k).label_batch((16_000...16_005).map { [:replace, swap(_1, _1 + 1)] })
    assert_equal [nil, nil, 'No such device', nil, nil], got.map { _1&.message }
    assert_equal [16_000, 16_001, 16_003, 16_004], k.labels.keys.sort
  end

  # ---- what leaves a batch uncertain ----

  def test_a_missing_ack_makes_the_batch_uncertain
    k = FakeNetlink.new
    k.stall = 3
    n = nl(k, timeout: 0.2)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    e = assert_raise(F::Uncertain) { Timeout.timeout(5) { n.label_batch((16_000...16_005).map { [:add, swap(_1, 1)] }) } }
    took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
    assert_equal 'no reply from the kernel within 0.2 s', e.message
    assert_operator took, :>=, 0.2
    assert_operator took, :<, 2
  end

  def test_enobufs_makes_the_batch_uncertain
    k = FakeNetlink.new
    k.enobufs = true
    e = assert_raise(F::Uncertain) { nl(k).label_batch([[:add, swap(16_000, 1)]]) }
    assert_match(/ENOBUFS/, e.message)
  end

  def test_a_failed_send_after_a_datagram_went
    k = FakeNetlink.new
    k.fail_send = 1
    e = assert_raise(F::Uncertain) { nl(k, datagram: 500).label_batch((16_000...16_050).map { [:add, swap(_1, 1)] }) }
    assert_match(/send failed/, e.message)
    refute_empty k.labels, 'the first datagram went in'
    assert_operator k.labels.size, :<, 50
  end

  # ---- the bound on every receive (the design's "From the review of
  # 2026-12-08": collect waited on recv with no timeout) ----

  def test_a_request_whose_ack_never_comes_times_out
    k = FakeNetlink.new
    k.stall = 0
    n = nl(k, timeout: 0.2)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raise(F::Uncertain) { Timeout.timeout(5) { n.replace_label(swap(16_000, 1)) } }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :>=, 0.2
  end

  def test_a_dump_whose_end_never_comes_times_out
    k = FakeNetlink.new
    n = nl(k, timeout: 0.2)
    n.add_label(swap(16_000, 1))
    k.stall_dump = true
    e = assert_raise(F::Uncertain) { Timeout.timeout(5) { n.dump_labels } }
    assert_equal 'no reply from the kernel within 0.2 s', e.message
    k.stall_dump = false
    assert_equal ['label 16000 swap 1 via 10.0.12.2 dev v0'], n.dump_labels.map(&:to_s)
  end

  def test_a_late_reply_is_not_taken_for_the_next_request
    k = FakeNetlink.new
    k.refuse[16_000] = Errno::ENODEV
    k.stall = 0
    n = nl(k, timeout: 0.1)
    assert_raise(F::Uncertain) { Timeout.timeout(5) { n.replace_label(swap(16_000, 1)) } }
    k.release! # the refusal arrives, late
    assert_nothing_raised { Timeout.timeout(5) { n.add_label(swap(16_001, 1)) } }
    assert_equal [nil], n.label_batch([[:add, swap(16_002, 1)]])
  end

  # ---- the owner's review of #130 ----

  # P1: a dump the kernel says was interrupted, or that ended in an error,
  # is not a table to trust (docs.kernel.org, netlink intro, "Dump
  # consistency").
  def test_an_interrupted_dump_is_refused
    k = FakeNetlink.new
    n = nl(k)
    (16_000...16_003).each { n.add_label(swap(_1, 1)) }
    k.dump_intr = 1
    e = assert_raise(F::Uncertain) { n.dump_labels }
    assert_match(/interrupted/, e.message)
    assert_equal 3, n.dump_labels.size, 'the next, clean dump is taken'
  end

  def test_a_dump_ending_in_an_error_is_refused
    k = FakeNetlink.new
    n = nl(k)
    n.add_label(swap(16_000, 1))
    k.dump_error = Errno::EBUSY
    e = assert_raise(F::Error) { n.dump_labels }
    assert_equal 'Device or resource busy', e.message
  end

  # P2: replies to other requests keep coming; ours never does. The
  # deadline still ends the wait.
  def test_the_deadline_holds_while_other_replies_keep_coming
    k = FakeNetlink.new
    k.stall = 0
    k.noise = true
    n = nl(k, timeout: 0.2)
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raise(F::Uncertain) { Timeout.timeout(3) { n.replace_label(swap(16_000, 1)) } }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, :<, 1
    assert_raise(F::Uncertain) { Timeout.timeout(3) { n.label_batch([[:add, swap(16_001, 1)]]) } }
    k.stall_dump = true
    assert_raise(F::Uncertain) { Timeout.timeout(3) { n.dump_labels } }
  end
end
