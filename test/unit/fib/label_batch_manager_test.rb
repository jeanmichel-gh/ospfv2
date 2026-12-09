# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fib'
require 'ospfv2/fib/netlink'
require 'support/fake_netlink'

# The FIB manager's label routes in batches, and its recovery from a batch
# whose outcome is not known (docs/design/ti-lfa-hold.md, step 9c, "A
# batch, and what it leaves uncertain"), over the in-memory kernel on a
# fake clock.
class TestFibLabelBatchManager < Test::Unit::TestCase
  include OSPFv2

  A = ->(s) { Core::Addr.to_i(s) }
  Entry = Core::SrLabels::Entry

  # Just enough of a router: no IP routes, a label table.
  FakeRouter = Struct.new(:routes, :sr_labels, :hooks) do
    def on_route_change(&block) = hooks << block
    def off_route_change(block) = hooks.delete(block)
  end
  Table = Struct.new(:entries)

  def setup
    @loop = EventLoop.new(clock: Clock::Fake.new)
    @kernel = Fib::Memory.new
    @log = []
    @table = Table.new({})
    @fib = Fib::Manager.new(loop: @loop, backend: @kernel, logger: ->(l, m) { @log << [l, m] }, reconcile: 3600)
  end

  def want(labels, out: 1000)
    @out = out
    @table.entries = labels.to_h do |l|
      [l, Entry.new(label: l, op: :swap, kind: :prefix_sid, fec: "10.255.0.#{l % 250}/32",
                    next_hops: [{ interface: 'eth0', address: '10.0.12.2', out_label: l + out }])]
    end
  end

  def attach = @fib.attach(FakeRouter.new({}, @table, []))
  def kernel = @kernel.labels.values.map(&:to_s).sort
  def wanted = @table.entries.values.map { |e| Fib::Label.new(e.label, [['eth0', A['10.0.12.2'], e.label + @out]]).to_s }.sort
  def installed = @fib.label_status.select { _1.state == :installed }.map(&:key)

  def test_the_changes_go_as_one_batch_and_the_deletes_as_another
    want(16_000...16_100)
    attach
    assert_equal [100], @kernel.batches
    assert_equal wanted, kernel
    want(16_050...16_120, out: 2000)
    @fib.sync
    assert_equal [100, 70, 50], @kernel.batches, 'changes, then deletes'
    assert_equal (16_050...16_120).to_a, installed
    assert_equal 70, kernel.size
  end

  def test_a_refused_label_among_others_is_retried_alone
    want(16_000...16_010)
    @kernel.fail_labels[16_004] = 'No such device'
    attach
    failed = @fib.label_status.select { _1.state == :failed }
    assert_equal [[16_004, 'No such device']], failed.map { [_1.key, _1.error] }
    assert_equal 9, installed.size, 'the others installed on their own acks'
    @kernel.fail_labels.clear
    @loop.run_until(10) { installed.size == 10 }
    assert_equal [10, 1], @kernel.batches, 'the retry sends that one alone'
    assert_equal wanted, kernel
  end

  def test_an_uncertain_batch_is_read_back_and_synced
    want(16_000...16_100)
    @kernel.uncertain = 1
    attach
    dumps = @kernel.dumps
    assert_equal 1, dumps - 1, 'read back once after the uncertain batch' # and once at attach
    assert_equal [100, 50], @kernel.batches, 'the half the kernel did not take sent again'
    assert_equal wanted, kernel
    assert_equal (16_000...16_100).to_a, installed
    refute @fib.labels_uncertain?
    assert(@log.any? { |l, m| l == :warn && m.include?('100 label route changes is uncertain') })
  end

  def test_an_uncertain_delete_batch_is_read_back
    want(16_000...16_010)
    attach
    want(16_000...16_004)
    @kernel.uncertain = 1
    @fib.sync
    assert_equal [10, 6, 3], @kernel.batches, 'deletes, uncertain; read back; the rest deleted'
    assert_equal wanted, kernel
    refute @fib.labels_uncertain?
  end

  # The read-back does not finish either: every wanted label route is
  # replaced, none deleted, until a read-back finishes on the retry timer.
  def test_a_read_back_that_does_not_finish
    want(16_000...16_010)
    attach
    want(16_005...16_020, out: 2000) # 16000 to 16004 no longer wanted
    @kernel.uncertain = 1
    @kernel.unreadable = 1
    @kernel.calls.clear
    @fib.sync
    assert @fib.labels_uncertain?
    replaced = @kernel.calls.select { _1[0] == :replace_label }.map { _1[1] }
    assert_equal wanted, replaced.uniq.sort, 'every wanted label route sent again as a replace'
    assert_equal wanted, kernel.reject { _1 =~ /label 1600[0-4] / }
    assert_equal 5, kernel.count { _1 =~ /label 1600[0-4] / }, 'nothing deleted while uncertain'
    assert(@kernel.calls.none? { _1[0] == :delete_label })
    assert(@log.any? { |l, m| l == :warn && m.include?('deleting none until a read-back finishes') })
    assert @fib.timers[:fib_retry].active?, 'the read-back is tried again'
    @loop.run_until(10) { !@fib.labels_uncertain? }
    refute @fib.labels_uncertain?
    assert_equal wanted, kernel, 'once read back, the label routes not wanted are deleted'
    assert_equal (16_005...16_020).to_a, installed
    assert(@log.any? { |l, m| l == :info && m.include?('label table read back') })
  end

  def test_a_reconcile_ends_the_uncertainty
    want(16_000...16_004)
    attach
    @kernel.uncertain = 1
    @kernel.unreadable = 1
    want(16_000...16_008)
    @fib.sync
    assert @fib.labels_uncertain?
    @fib.reconcile
    refute @fib.labels_uncertain?
    assert_equal wanted, kernel
  end

  def test_one_by_one_when_the_backend_takes_no_batch
    backend = Fib::Memory.new
    backend.singleton_class.send(:undef_method, :label_batch)
    @fib = Fib::Manager.new(loop: @loop, backend: backend, reconcile: 3600)
    @kernel = backend
    want(16_000...16_005)
    attach
    assert_equal wanted, kernel
    assert_equal [:add_label] * 5, backend.calls.map(&:first)
  end

  # The owner's review of #130, P1: after a delete batch whose send
  # failed, the read-back is an interrupted dump that leaves out a label route the
  # kernel still holds. It must not end the uncertainty, or that label
  # route drops out of the manager's inventory and is never deleted.
  # Over Fib::Netlink and a fake socket, so the dump's flags are real.
  def test_an_interrupted_read_back_keeps_deletes_suppressed
    fake = FakeNetlink.new
    nl = Fib::Netlink.new(links: -> { { 'eth0' => 2 } }, socket: fake, timeout: 0.05)
    @fib = Fib::Manager.new(loop: @loop, backend: nl, logger: ->(l, m) { @log << [l, m] }, reconcile: 3600)
    want(16_000...16_010)
    attach
    assert_equal 10, fake.labels.size
    want(16_005...16_010)  # 16000 to 16004 no longer wanted
    fake.fail_send = fake.sends # the delete batch's send fails: uncertain
    fake.dump_intr = 1          # the read-back leaves out 16000 and says so
    @fib.sync
    assert @fib.labels_uncertain?, 'an interrupted dump is no read-back'
    assert_equal (16_000...16_010).to_a, fake.labels.keys.sort, 'nothing deleted while uncertain'
    fake.fail_send = nil
    @loop.run_until(10) { !@fib.labels_uncertain? }
    refute @fib.labels_uncertain?
    assert_equal (16_005...16_010).to_a, fake.labels.keys.sort, 'once read back cleanly, every unwanted one deleted'
  end
end
