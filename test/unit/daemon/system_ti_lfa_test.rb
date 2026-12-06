# frozen_string_literal: true

require 'test/unit'
require 'tmpdir'
require 'fileutils'
require 'ospfv2/daemon/system'

# System#ti_lfa against a /proc/sys/net of its own: ignore_routes_with_linkdown
# on all, default and each TI-LFA interface (docs/design/ti-lfa.md, "The
# data plane").
class TestSystemTiLfa < Test::Unit::TestCase
  def setup
    @dir = Dir.mktmpdir('proc-net')
    %w[all default eth1 eth2].each do |name|
      FileUtils.mkdir_p(File.join(@dir, 'ipv4', 'conf', name))
      File.write(path(name), "0\n")
    end
    @sys = OSPFv2::Daemon::System.new
  end

  def teardown = FileUtils.remove_entry(@dir)

  def path(name) = File.join(@dir, 'ipv4', 'conf', name, 'ignore_routes_with_linkdown')

  def test_all_default_and_the_interfaces
    assert_nil @sys.ti_lfa(%w[eth1 eth9], proc_net: @dir)
    assert_equal ["1\n", "1\n", "1\n", "0\n"], %w[all default eth1 eth2].map { File.read(path(_1)) }
  end

  def test_a_host_that_refuses
    File.chmod(0o444, path('all'))
    omit('root writes a read-only file') if File.writable?(path('all'))
    assert_match(/ignore_routes_with_linkdown cannot be written: Permission denied/, @sys.ti_lfa(%w[eth1], proc_net: @dir))
  end
end
