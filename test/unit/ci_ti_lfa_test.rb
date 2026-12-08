# frozen_string_literal: true

require 'test/unit'
require 'yaml'

# CI runs the TI-LFA tests on real routers in parts, a runner each
# (.github/workflows/ci.yml, interop-ti-lfa). A file split in two runs
# its tests by --name=PATTERN in one part and --ignore-name=PATTERN in
# another, so every test is in one part, whatever its name. This holds
# the parts to that, and checks interop-frr no longer runs them too.
class TestCiTiLfa < Test::Unit::TestCase
  ROOT = File.expand_path('../..', __dir__)
  FILES = %w[test/integration/frr_ti_lfa_test.rb test/integration/frr_ti_lfa_areas_test.rb
             test/integration/kernel_ti_lfa_test.rb].freeze

  # The docker job's image copies the tree without .github/, and runs
  # the unit tests.
  def jobs
    path = File.join(ROOT, '.github/workflows/ci.yml')
    omit 'no .github/workflows/ci.yml here (an image without it)' unless File.exist?(path)
    YAML.safe_load_file(path, aliases: true).fetch('jobs')
  end

  # Every line of every part: [file, its arguments].
  def runs
    parts = jobs.dig('interop-ti-lfa', 'strategy', 'matrix', 'include') or flunk 'no matrix in interop-ti-lfa'
    parts.flat_map { _1.fetch('run').lines.map(&:split).reject(&:empty?) }.map { [_1.first, _1.drop(1)] }
  end

  def test_every_ti_lfa_file_runs
    assert_equal FILES.sort, runs.map(&:first).uniq.sort
  end

  def test_each_split_file_runs_both_halves
    runs.group_by(&:first).each do |file, lines|
      args = lines.flat_map(&:last)
      next if args.empty? && lines.size == 1

      names = args.filter_map { _1[/\A--name=(.+)\z/, 1] }
      ignored = args.filter_map { _1[/\A--ignore-name=(.+)\z/, 1] }
      assert_equal [lines.size, names.sort], [2, ignored.sort], "#{file}: one --name and one --ignore-name, the same pattern"
    end
  end

  def test_interop_frr_leaves_them_out
    steps = jobs.dig('interop-frr', 'steps').map { _1['run'].to_s }.join("\n")
    FILES.each { |f| assert_not_include steps, f }
  end
end
