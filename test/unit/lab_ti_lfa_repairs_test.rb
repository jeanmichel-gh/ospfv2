# frozen_string_literal: true

require 'test/unit'
require 'json'
require 'tmpdir'
require 'rbconfig'

# test/lab/ti_lfa_repairs.rb, which reads the ospf-tilfa lab's backups as
# the routers forward them (docs/design/ti-lfa.md, step 6). The tables are
# the shape ti_lfa_test.sh gathers, with labels as the lab gave them on
# 2026-12-07.
class TestLabTiLfaRepairs < Test::Unit::TestCase
  SCRIPT = File.expand_path('../lab/ti_lfa_repairs.rb', __dir__)

  ADJ = { '10.255.0.7' => { '15701' => '10.255.0.6', '15703' => '10.255.0.1' },
          '10.255.0.6' => { '15600' => '10.255.0.7', '15601' => '10.255.0.5' },
          '10.255.0.5' => { '15500' => '10.255.0.4' } }.freeze

  def route(prefix, backup = nil, **more)
    { prefix: prefix, next_hops: [{ interface: 'eth1', gateway: '10.0.126.2' }], backup: backup }.compact.merge(more)
  end

  def read(*routes)
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'tables.json')
      File.write(path, JSON.generate(routes: { routes: routes }, adj: ADJ))
      IO.popen([RbConfig.ruby, SCRIPT, path], &:read).lines(chomp: true)
    end
  end

  def test_adj_sids_then_a_node_sid_in_q_s_srgb
    b = { address: '10.0.17.2', labels: [15_701, 15_601, 15_500, 24_003], case: 'p_and_q_apart', protects: 'node' }
    assert_equal ['10.255.0.3 via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4'],
                 read(route('10.255.0.3/32', b))
  end

  def test_a_node_sid_moves_the_packet_to_that_node
    b = { address: '10.0.67.2', labels: [16_005], case: 'neighbor', protects: 'link' }
    assert_equal ['10.255.0.5 via f1 link neighbor: node r5@f1'], read(route('10.255.0.5/32', b))
    b = { address: '10.0.17.2', labels: [15_701, 26_002], case: 'p_and_q_adjacent', protects: 'link', fallback: true }
    assert_equal ['10.255.0.2 via f1 link fallback p_and_q_adjacent: adj f1-r6, node r2@r6'],
                 read(route('10.255.0.2/32', b))
  end

  # f1's Adj-SID with B set, 15700, is in no table the gate gathers: read
  # as unknown, so a repair that took it fails the gate.
  def test_a_label_nobody_has
    b = { address: '10.0.17.2', labels: [15_700, 15_601], case: 'p_and_q_apart', protects: 'node' }
    assert_equal ['10.255.0.5 via f1 node p_and_q_apart: unknown 15700@f1, unknown 15601@f1'],
                 read(route('10.255.0.5/32', b))
  end

  def test_no_backup_and_what_is_left_out
    assert_equal ['10.255.0.4 unprotected no_path', '10.255.0.6 none'],
                 read(route('10.255.0.4/32', unprotected: 'no_path'), route('10.255.0.6/32'),
                      route('10.0.23.0/30'), { prefix: '10.255.0.1/32', next_hops: [{ interface: 'lo' }] })
  end
end
