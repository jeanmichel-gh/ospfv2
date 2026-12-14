# frozen_string_literal: true

require 'test/unit'
require 'ospfv2'
require 'ospfv2/lsa/traffic_engineering'
require 'ospfv2/lsa/tlv/tlv_factory'

# The simulator's codec: a length or count it works out must fit its
# field, or encode raises. It never wraps through pack.
class TestSimComputedLength < Test::Unit::TestCase
  include OSPFv2

  def assert_past(field, &block)
    e = assert_raise(ArgumentError, field, &block)
    assert_match(/#{Regexp.escape(field)} would be \d+, past its field's \d+/, e.message)
  end

  def hello(n)
    h = Hello.new(router_id: 1, netmask: '255.0.0.0')
    n.times { |i| h.neighbors = i + 1 }
    h
  end

  # 24 octets of header, 20 of hello, 4 a neighbor.
  def test_packet_length
    assert_past('packet length') { hello(16_373).encode }
    assert_equal 65_532, hello(16_372).encode.unpack1('@2n')
    requests = Array.new(5460) { |i| [1, i, 1] }
    assert_past('packet length') { LinkStateRequest.new(router_id: 1, area_id: 0, requests: requests).encode }
  end

  def stubs(n)
    Array.new(n) { |i| RouterLink::StubNetwork.new(link_id: i, link_data: '255.255.255.255', metric: 1) }
  end

  # 20 octets of header, 4 of flags and # links, 12 a link.
  def test_lsa_length_and_number_of_links
    r = Router.new(advertising_router: '1.1.1.1')
    stubs(5460).each { r << _1 }
    assert_past('LSA length') { r.encode }
    r = Router.new(advertising_router: '1.1.1.1')
    stubs(5459).each { r << _1 }
    assert_equal 65_532, r.encode.unpack1('@18n')
    big = Router.new(advertising_router: '1.1.1.1')
    stubs(0x10000).each { big << _1 }
    assert_past('# links') { big.encode }
    n = Network.new(network_mask: '255.0.0.0', advertising_router: 1, attached_routers: Array.new(17_000) { _1 + 1 })
    assert_past('LSA length') { n.encode }
  end

  # The # TOS octet counts a link's MT metrics.
  def test_number_of_tos_metrics
    link = ->(n) { RouterLink.new(link_id: 1, link_data: 1, router_link_type: :point_to_point, metric: 1,
                                  mt_metrics: Array.new(n) { |i| { id: i % 128, metric: 1 } }) }
    assert_past('# TOS') { link.(256).encode }
    assert_equal 255, link.(255).encode.getbyte(9)
  end

  def test_te_link_tlv_length
    t = Link_Tlv.new
    8192.times { t << LinkId_Tlv.new(link_id: '1.2.3.4') }
    assert_past('TLV length') { t.encode }
    t = Link_Tlv.new
    8191.times { t << LinkId_Tlv.new(link_id: '1.2.3.4') }
    assert_equal 65_528, t.encode.unpack1('@2n')
  end
end
