# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'

# The hold's correlation (docs/design/ti-lfa-hold.md, "When"): two
# databases compared by routing content, per link, and whether what
# changed is one local failure. S 1.1.1.1 loses its point-to-point link
# to E 2.2.2.2: S 10.0.0.1, E 10.0.0.2, on 10.0.0.0/30.
class TestTiLfaCorrelation < Test::Unit::TestCase
  include OSPFv2
  C = Core::TiLfa::Correlation
  A = ->(s) { Core::Addr.to_i(s) }
  MASK = '255.255.255.252'

  def router(advr, seq, *links, flags: 0)
    Core::Lsa.router(advr: A[advr], seq: seq, flags: flags,
                     links: links.map { |type, id, data, metric| { type: type, id: id, data: data, metric: metric } })
  end

  S_E = [1, '2.2.2.2', '10.0.0.1', 1].freeze
  S_E_STUB = [3, '10.0.0.0', MASK, 1].freeze
  S_N = [1, '3.3.3.3', '10.0.1.1', 10].freeze
  E_S = [1, '1.1.1.1', '10.0.0.2', 1].freeze
  E_S_STUB = [3, '10.0.0.0', MASK, 1].freeze
  E_D = [1, '4.4.4.4', '10.0.2.1', 1].freeze

  def snap(*lsas) = { 0 => lsas.to_h { [_1.key, _1] }, as: {} }

  def failure
    Core::TiLfa::Failure.new(A['1.1.1.1'], [{ interface: 'eth0', address: A['10.0.0.1'], network: A['10.0.0.0'],
                                              mask: A[MASK], neighbor: A['2.2.2.2'], gateway: A['10.0.0.2'], dr: nil }],
                             :link)
  end

  def before
    snap(router('1.1.1.1', 1, S_E, S_E_STUB, S_N), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
         router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
  end

  def covered?(now) = C.changes(before, now).all? { failure.covers?(_1) }

  def test_the_failure_at_both_ends
    now = snap(router('1.1.1.1', 2, S_N), router('2.2.2.2', 2, E_D), router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
    assert_equal 4, C.changes(before, now).size
    assert covered?(now)
  end

  # The far end's LSA not arrived yet: still the failure.
  def test_the_far_end_not_yet
    now = snap(router('1.1.1.1', 2, S_N), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
               router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
    assert covered?(now)
  end

  # A refresh is no change: a new sequence number, the same content. And
  # our link to E listed in another order is none either.
  def test_a_refresh_is_no_change
    now = snap(router('1.1.1.1', 2, S_N), router('2.2.2.2', 7, E_S, E_S_STUB, E_D),
               router('3.3.3.3', 9, [1, '1.1.1.1', '10.0.1.2', 10]))
    assert_equal 2, C.changes(before, now).size, 'only our link and its stub'
    assert covered?(now)
    assert_empty C.changes(before, snap(router('1.1.1.1', 3, S_N, S_E_STUB, S_E), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
                                        router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10])))
    sum = ->(seq) { Core::Lsa.build(type: 3, ls_id: A['192.0.2.0'], advr: A['3.3.3.3'], seq: seq, body: [A['255.255.255.0'], 20].pack('NN')) }
    was = { 0 => { sum.(1).key => sum.(1) }, as: {} }
    assert_empty C.changes(was, { 0 => { sum.(5).key => sum.(5) }, as: {} }), 'a summary-LSA refreshed'
  end

  # A router-LSA that removes the failed link and changes another link's
  # metric is two changes: no hold.
  def test_the_failed_link_and_a_metric_in_one_lsa
    now = snap(router('1.1.1.1', 2, [1, '3.3.3.3', '10.0.1.1', 11]), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
               router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
    refute covered?(now)
  end

  # E also loses its link to D: more than the failure.
  def test_the_far_end_loses_more
    now = snap(router('1.1.1.1', 2, S_N), router('2.2.2.2', 2), router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
    refute covered?(now)
  end

  def test_a_bit_change_is_a_change
    now = snap(router('1.1.1.1', 2, S_N, flags: 0x01), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
               router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))
    refute covered?(now)
  end

  # What keeps the fallbacks' proof: links removed at S, and nothing else.
  def test_removal_at_s
    me = A['1.1.1.1']
    subnets = [[A['10.0.1.0'], A[MASK]]]
    at_s = ->(now) { C.changes(before, now).all? { C.removal_at?(_1, me, subnets) } }
    assert at_s.(snap(router('1.1.1.1', 2, S_E, S_E_STUB), router('2.2.2.2', 1, E_S, E_S_STUB, E_D),
                      router('3.3.3.3', 2)))
    refute at_s.(snap(router('1.1.1.1', 1, S_E, S_E_STUB, S_N), router('2.2.2.2', 1, E_S, E_S_STUB, [1, '4.4.4.4', '10.0.2.1', 50]),
                      router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))), 'a metric raised elsewhere'
    refute at_s.(snap(router('1.1.1.1', 1, S_E, S_E_STUB, S_N), router('2.2.2.2', 1, E_S, E_S_STUB),
                      router('3.3.3.3', 1, [1, '1.1.1.1', '10.0.1.2', 10]))), 'a removal elsewhere'
  end
end
