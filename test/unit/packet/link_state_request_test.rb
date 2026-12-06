require "test/unit"

require "ospfv2"
require 'ospfv2/packet/link_state_request'

class TestPacketLinkStateRequest < Test::Unit::TestCase
  include OSPFv2
  def test_new_from_bits
    assert LinkStateRequest.new
    s = '0203003cc0a801c800000000273700000000000000000000000000010202020202020202000000010303030303030303000000010000000100000001'
    assert_equal s, LinkStateRequest.new([s].pack('H*')).to_shex
    # puts LinkStateRequest.new([s].pack('H*')).to_s
  end
  def test_to_lsu
    ls_db = OSPFv2::LSDB::LinkStateDatabase.new(:area_id=> 0)
    ls_db.add_loopback :router_id=> '2.2.2.2', :address=> '192.168.1.1', :metric=>10
    ls_db.add_loopback :router_id=> '3.3.3.3', :address=> '192.168.1.2', :metric=>20
    ls_db.add_adjacency(1, 2, '192.168.0.1/24', 2)
    s = '0203003cc0a801c800000000273700000000000000000000000000010202020202020202000000010303030303030303000000010000000100000001'
    lsr = LinkStateRequest.new([s].pack('H*'))
    assert_equal 3, lsr.requests.size
    assert_equal Array, lsr.to_lsu(ls_db).class
    lsr.to_lsu(ls_db)
    assert_equal 1, lsr.to_lsu(ls_db).size
    assert_equal 3, lsr.to_lsu(ls_db, :area_id=> '1.2.3.4')[0].lsas.size

  end
  
  def test_new_from_key
    reqlist=[[1,2,3],[4,5,6]]
    lr = LinkStateRequest.new :area_id => 1, :router_id=> 2, :requests=> reqlist
    assert_equal 2, lr.requests.size
  end

  # Ported from the 2014 tests that sat after __END__.

  def test_encode
    lsr = LinkStateRequest.new :area_id=>'0.0.0.0', :router_id=>'10.255.8.1',
                               :requests=>[[1, 0xfffefdfb, 0xff0101ff]]
    assert_equal('020300240aff080100000000ebdb0000000000000000000000000001fffefdfbff0101ff', lsr.to_shex)
  end

  def test_append
    lsr = LinkStateRequest.new :area_id=>'0.0.0.0', :router_id=>'10.255.8.1'
    lsr << [1, 0xfffefdfb, 0xff0101ff]
    lsr << [2, 0xfffefdfc, 0xff0102ff]
    assert_equal([[1, 0xfffefdfb, 0xff0101ff], [2, 0xfffefdfc, 0xff0102ff]], lsr.requests)
    assert_equal(lsr.to_shex, LinkStateRequest.new(lsr.encode).to_shex)
  end

  # Captured from a router: 21 requests.
  def test_decode_captured
    s = %{
    02 03 01 14 0a ff f5 2c 00 00 00 00
    50 1d 00 00 00 00 00 00 00 00 00 00 00 00 00 04
    00 02 00 01 00 02 00 01 00 00 00 05 41 00 03 00
    00 01 00 01 00 00 00 05 41 00 01 00 00 01 00 01
    00 00 00 03 21 00 04 00 00 02 00 02 00 00 00 05
    51 00 04 00 00 02 00 01 00 00 00 05 41 00 04 00
    00 01 00 01 00 00 00 01 00 01 00 02 00 01 00 02
    00 00 00 05 51 00 05 00 00 02 00 01 00 00 00 03
    21 00 01 00 00 02 00 02 00 00 00 03 21 00 05 00
    00 02 00 02 00 00 00 03 21 00 02 00 00 02 00 02
    00 00 00 01 00 02 00 02 00 02 00 02 00 00 00 03
    21 00 03 00 00 02 00 02 00 00 00 04 00 01 00 01
    00 01 00 01 00 00 00 01 00 02 00 01 00 02 00 01
    00 00 00 05 51 00 03 00 00 02 00 01 00 00 00 05
    51 00 02 00 00 02 00 01 00 00 00 05 51 00 01 00
    00 02 00 01 00 00 00 05 41 00 02 00 00 01 00 01
    00 00 00 05 41 00 05 00 00 01 00 01 00 00 00 01
    00 01 00 01 00 01 00 01
    }.split.join
    lsr = LinkStateRequest.new([s].pack('H*'))
    assert_equal(s, lsr.to_shex)
    assert_equal(21, lsr.requests.size)
    assert_equal([4, 0x00020001, 0x00020001], lsr.requests[0])
  end
  
  
end


