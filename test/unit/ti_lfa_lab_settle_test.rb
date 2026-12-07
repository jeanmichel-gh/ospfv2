# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require_relative '../support/ti_lfa_lab'

# TiLfaLab's settle check (test/support/ti_lfa_lab.rb): the repair is read
# only once the PLR holds every router's router-LSA with all its links,
# and has no SPF run due. In CI, ti_lfa_too_deep's was read from before
# the area was whole (#106). The lab is not started
# here: each system's state is the area as Fault.ti_lfa_area floods it.
class TestTiLfaLabSettle < Test::Unit::TestCase
  include OSPFv2

  # A lab for +name+ whose systems are all Full, whose PLR has every
  # route, and whose PLR holds +lsas+.
  def lab(name, lsas)
    l = TiLfaLab.new('settle', name)
    (@dirs ||= []) << l.instance_variable_get(:@dir)
    whole = Fault.ti_lfa_systems(name).to_h do |s|
      [s, { 'neighbors' => Array.new(l.full_wanted(s)) { { 'state' => 'full' } } }]
    end
    l.define_singleton_method(:state) do |s|
      routes = Fault.ti_lfa_systems(name).to_h { ["#{router_id(_1)}/32", {}] }
      whole[s].merge('routes' => routes, 'lsas' => { '0.0.0.0' => lsas.map { _1.bytes.unpack1('H*') } })
    end
    l
  end

  def teardown = Array(@dirs).each { FileUtils.rm_rf(_1) }

  def area(name) = Fault.ti_lfa_area(name)

  # +lsas+ with +advr+'s router-LSA missing its link to router +to+.
  def without_link(lsas, advr, to)
    lsas.map do |l|
      next l unless l.type == 1 && Core::Addr.to_s(l.advr) == advr

      links = l.router_links.reject { _1.type == 1 && Core::Addr.to_s(_1.id) == to }
      Core::Lsa.router(advr: advr, seq: 2, links: links.map do |k|
        { type: k.type, id: Core::Addr.to_s(k.id), data: Core::Addr.to_s(k.data), metric: k.metric }
      end)
    end
  end

  def test_the_whole_area_is_settled
    %i[ti_lfa_too_deep ti_lfa_lan_link ti_lfa_parallel_links].each do |name|
      assert_equal({}, lab(name, area(name)[:lsas]).unsettled, name)
    end
  end

  def test_a_router_lsa_short_of_a_link
    a = area(:ti_lfa_too_deep)
    a28, f = a[:ids].values_at('A28', 'F').map { Core::Addr.to_s(_1.last) }
    l = lab(:ti_lfa_too_deep, without_link(a[:lsas], a28, f))
    assert_equal({ 'short router-LSAs' => { 'A28' => '2 of 3' } }, l.unsettled)
  end

  def test_an_spf_run_due_at_the_plr
    l = lab(:ti_lfa_pq_node, area(:ti_lfa_pq_node)[:lsas])
    whole = l.method(:state)
    l.define_singleton_method(:state) { |s| whole.call(s).merge('spf_pending' => s == 'S') }
    assert_equal({ 'SPF pending at the PLR' => true }, l.unsettled)
  end

  def test_a_router_lsa_not_held
    a = area(:ti_lfa_pq_node)
    lsas = a[:lsas].reject { _1.type == 1 && _1.advr == a[:ids]['B'].last }
    assert_equal({ 'short router-LSAs' => { 'B' => '0 of 2' } }, lab(:ti_lfa_pq_node, lsas).unsettled)
  end
end
