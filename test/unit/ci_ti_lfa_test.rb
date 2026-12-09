# frozen_string_literal: true

require 'test/unit'
require 'yaml'
require 'open3'
require 'rbconfig'

# CI runs the TI-LFA tests on real routers in parts, a runner each
# (.github/workflows/ci.yml): interop-ti-lfa on every pull request, and
# interop-ti-lfa-weekly, FRR as the PLR, on the Monday run. Each part
# line is a file and test-unit's --name and --ignore-name filters. This
# reads the real test names from the files and holds each to exactly one
# part, so a new test cannot be left out or run twice; and the weekly job
# to FRR as the PLR alone, off pull requests.
class TestCiTiLfa < Test::Unit::TestCase
  ROOT = File.expand_path('../..', __dir__)
  FILES = %w[test/integration/frr_ti_lfa_test.rb test/integration/frr_ti_lfa_areas_test.rb
             test/integration/kernel_ti_lfa_test.rb test/integration/ti_lfa_flex_algo_test.rb
             test/integration/micro_loop_test.rb].freeze
  JOBS = %w[interop-ti-lfa interop-ti-lfa-weekly].freeze

  # The docker job's image copies the tree without .github/, and runs
  # the unit tests.
  def jobs
    path = File.join(ROOT, '.github/workflows/ci.yml')
    omit 'no .github/workflows/ci.yml here (an image without it)' unless File.exist?(path)
    YAML.safe_load_file(path, aliases: true).fetch('jobs')
  end

  # Every line of a job's parts: [file, its arguments].
  def lines(job)
    parts = jobs.dig(job, 'strategy', 'matrix', 'include') or flunk "no matrix in #{job}"
    parts.flat_map { _1.fetch('run').lines.map(&:split).reject(&:empty?) }.map { [_1.first, _1.drop(1)] }
  end

  # The test methods +file+ defines, read in a process of its own, since
  # loading an integration test here would run it with the unit tests.
  def test_names(file)
    code = "require 'test/unit'; Test::Unit::AutoRunner.need_auto_run = false; require './#{file}'; " \
           'puts ObjectSpace.each_object(Class).select { _1 < Test::Unit::TestCase }' \
           '.flat_map { _1.public_instance_methods(false).grep(/\Atest_/) }'
    out, err, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-Itest', '-e', code, chdir: ROOT)
    assert status.success?, "reading #{file}'s tests: #{err}"
    out.split.sort
  end

  # The names test-unit runs for +args+: its --name filters (any) and
  # --ignore-name filters (none), each a /regexp/ or a name.
  def selected(names, args)
    pattern = ->(a) { a.start_with?('/') ? Regexp.new(a[1..-2]) : /\A#{Regexp.escape(a)}\z/ }
    keep = args.filter_map { _1[/\A--name=(.+)\z/, 1] }.map(&pattern)
    drop = args.filter_map { _1[/\A--ignore-name=(.+)\z/, 1] }.map(&pattern)
    names.select { |n| (keep.empty? || keep.any? { _1.match?(n) }) && drop.none? { _1.match?(n) } }
  end

  def test_every_test_runs_in_exactly_one_part
    all = JOBS.flat_map { |j| lines(j).map { |file, args| [j, file, args] } }
    assert_equal FILES.sort, all.map { _1[1] }.uniq.sort
    FILES.each do |file|
      names = test_names(file)
      assert_not_empty names, file
      runs = all.select { _1[1] == file }.flat_map { |_, _, args| selected(names, args) }
      assert_equal names, runs.sort, "#{file}: each test in one part, once"
    end
  end

  def test_the_weekly_job_is_frr_as_the_plr_alone
    lines('interop-ti-lfa-weekly').each do |file, args|
      selected(test_names(file), args).each { assert_match(/\Atest_frr_ti_lfa_/, _1, file) }
    end
  end

  def test_the_weekly_job_runs_off_pull_requests
    condition = jobs.dig('interop-ti-lfa-weekly', 'if')
    assert_include condition, "github.event_name == 'schedule'"
    assert_not_include condition, 'pull_request'
  end

  def test_interop_frr_leaves_them_out
    steps = jobs.dig('interop-frr', 'steps').map { _1['run'].to_s }.join("\n")
    FILES.each { |f| assert_not_include steps, f }
  end
end
