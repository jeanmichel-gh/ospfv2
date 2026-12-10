# frozen_string_literal: true

require 'test/unit'
require 'fileutils'
require 'ospfv2/core'
require 'ospfv2/fault'
require_relative '../support/micro_loop_lab'

# MicroLoopLab#fresh_snapshot (test/support/micro_loop_lab.rb): before
# the cut, S has no change since its last SPF run and its SPF scheduler
# is quiet. The lab is not started here: S's state is given, one reading
# per call, and a wait reads it up to five times.
class TestMicroLoopLabSnapshot < Test::Unit::TestCase
  # A lab whose S reads +states+ in turn, the last one for ever after.
  def lab(states)
    l = MicroLoopLab.new('snap', s_hold: 3.0)
    (@dirs ||= []) << l.instance_variable_get(:@dir)
    queue = states.dup
    l.define_singleton_method(:state) { |_| queue.size > 1 ? queue.shift : queue.first }
    l.define_singleton_method(:wait_for) { |_ = 60, &blk| 5.times.any? { blk.call } }
    l
  end

  def teardown = Array(@dirs).each { FileUtils.rm_rf(_1) }

  def quiet = { 'since_spf' => [], 'spf_state' => 'quiet', 'spf' => [{ 'n' => 4 }] }

  test 'returns at once when S is clean and quiet' do
    assert_nothing_raised { lab([quiet]).fresh_snapshot('S') }
  end

  # The review of #133: the last try's wait left S quiet, with nothing
  # changed, and fresh_snapshot raised anyway.
  test 'a last try that ends quiet does not raise' do
    holding = quiet.merge('spf_state' => 'long_wait')
    assert_nothing_raised { lab([holding, holding, quiet]).fresh_snapshot('S', tries: 1) }
  end
end
