require "test/unit"

require 'ospfv2/lsa/tlv/link'
require 'ospfv2/lsa/tlv/tlv_factory'
require 'ospfv2/lsa/traffic_engineering'

class TestLsaTlvLink < Test::Unit::TestCase
  include OSPFv2
  def test_new

     link_tlv = Link_Tlv.new
     assert_equal('00020000', link_tlv.to_shex)

     link_tlv << LinkType_Tlv.new
     assert_equal('000200080001000101000000', link_tlv.to_shex)

     link_tlv << LinkId_Tlv.new(:link_id=>'1.2.3.4')
     assert_equal('0002001000010001010000000002000401020304', link_tlv.to_shex)

     link_tlv << LocalInterfaceIpAddress_Tlv.new(:ip_address=>"1.1.1.1")
     assert_equal('00020018000100010100000000020004010203040003000401010101', link_tlv.to_shex)

     link_tlv << RemoteInterfaceIpAddress_Tlv.new(:ip_address=>"2.2.2.2")
     assert_equal('000200200001000101000000000200040102030400030004010101010004000402020202', link_tlv.to_shex)

     link_tlv << TrafficEngineeringMetric_Tlv.new(:te_metric=>255)
     s  = '0002002800010001010000000002000401020304'
     s +='0003000401010101000400040202020200050004000000ff'
     assert_equal(s, link_tlv.to_shex)

     link_tlv << MaximumBandwidth_Tlv.new(:max_bw=>100_000_000)
     s  = '0002003000010001010000000002000401020304'
     s += '0003000401010101000400040202020200050004000000ff'
     s += '000600044b3ebc20'
     assert_equal(s, link_tlv.to_shex)
     
     link_tlv << MaximumReservableBandwidth_Tlv.new(:max_resv_bw=>100_000_000)
    s  = '000200380001000101000000'
    s += '0002000401020304'
    s += '0003000401010101'
    s += '0004000402020202'
    s += '00050004000000ff'
    s += '000600044b3ebc20'
    s += '000700044b3ebc20'
assert_equal(s, link_tlv.to_shex)
     link_tlv << UnreservedBandwidth_Tlv.new(:unreserved_bw=>[100_000_000]*8)
     s = '0002 005c 
         0001 0001 01 000000 
         0002 0004 01020304   
         0003 0004 01010101 
         0004 0004 02020202 
         0005 0004 000000ff 
         000600044b3ebc20
         000700044b3ebc20
         0008 0020 4b3ebc20 4b3ebc20 4b3ebc20 4b3ebc20 4b3ebc20 4b3ebc20 4b3ebc20 4b3ebc20' 
     assert_equal(s.split.join, link_tlv.to_shex)
     
     puts link_tlv
  end
  def test_tlv_type_6
    link_type = SubTlv.factory(['0006 0004 4b3e bc20'.split.join].pack('H*'))
    assert_equal(MaximumBandwidth_Tlv,link_type.class) 
    assert_equal(100000000.0,link_type.max_bw) 
    assert_equal({:tlv_type=>6, :max_bw=>100000000},link_type.to_hash) 
    assert_equal('000600044b3ebc20', SubTlv.factory({:tlv_type=>6, :max_bw=>100_000_000.0}).to_shex) 
    assert_equal(MaximumBandwidth_Tlv,link_type.class) 
    assert_equal(100000000.0,link_type.max_bw)  
  end  
  def test_tlv_type_7
    link_type = SubTlv.factory(['0007 0004 4b3e bc20'.split.join].pack('H*'))
    assert_equal(MaximumReservableBandwidth_Tlv,link_type.class) 
    assert_equal('Maximum reservable bandwidth : 100000000',link_type.to_s) 
    assert_equal({:tlv_type=>7, :max_resv_bw=>100000000},link_type.to_hash) 
    assert_equal('000700044b3ebc20', SubTlv.factory({:tlv_type=>7, :max_resv_bw=>100000000}).to_shex) 


    assert_equal(100000000.0, link_type.max_resv_bw)
  end
  
  def test_tlv_type_8
    link_type =  SubTlv.factory(['0008 0020 4b3e bc20 4b3e bc20 4b3e bc20 4b3e bc20 4b3e bc20 4b3e bc20 4b3e bc20 4b3e bc20 '.split.join].pack('H*'))
    assert_equal(100000000.0, link_type.unreserved_bw[0]) 
    link_type = SubTlv.factory(['0008 0020 4b94 50c0
		 4b94 50c0 4b94 50c0 4b94 50c0 4b94 50c0
		 4b94 50c0 4b94 50c0 4b94 50c0 '.split.join].pack('H*'))
     assert_equal(8,link_type.tlv_type) 
     assert_equal(UnreservedBandwidth_Tlv,link_type.class) 
    assert_equal(155520000.0, link_type.unreserved_bw[0])
    assert_equal("Unreserved bandwidth : 155520000, 155520000, 155520000, 155520000, 155520000, 155520000, 155520000, 155520000", link_type.to_s) 
  end
  
  # Ported from the 2014 tests that sat after __END__.

  def link_tlv
    Link_Tlv.new <<
      LinkType_Tlv.new(:link_type=>1) <<
      LinkId_Tlv.new(:link_id=>'12.1.1.1') <<
      LocalInterfaceIpAddress_Tlv.new(:ip_address=>'192.168.208.86') <<
      RemoteInterfaceIpAddress_Tlv.new(:ip_address=>'192.168.208.87') <<
      TrafficEngineeringMetric_Tlv.new(:te_metric=>1) <<
      MaximumBandwidth_Tlv.new(:max_bw=>155_520_000) <<
      MaximumReservableBandwidth_Tlv.new(:max_resv_bw=>155_520_000) <<
      UnreservedBandwidth_Tlv.new(:unreserved_bw=>[155_520_000]*8)
  end
  private :link_tlv

  def test_decode_from_bytes
    tlv = Link_Tlv.new(link_tlv.encode)
    assert_equal(8, tlv.tlvs.size)
    assert_equal(1, tlv[LinkType_Tlv].to_hash[:link_type])
    assert_equal(link_tlv.to_shex, tlv.to_shex)
  end

  def test_has_find_replace_remove
    tlv = link_tlv
    assert_equal(8, tlv.has?.size)
    assert_equal(LinkType_Tlv, tlv.has?[0])
    assert_equal(true, tlv.has?(LinkType_Tlv))
    assert_equal(false, tlv.has?(Color_Tlv))
    assert_equal(LinkType_Tlv, tlv[LinkType_Tlv].class)
    assert_equal(LinkType_Tlv, tlv.find(LinkType_Tlv).class)
    assert_equal('192.168.208.87', tlv[RemoteInterfaceIpAddress_Tlv].to_hash[:ip_address])

    tlv.replace(RemoteInterfaceIpAddress_Tlv.new(:ip_address=>'1.1.1.1'))
    assert_equal('1.1.1.1', tlv[RemoteInterfaceIpAddress_Tlv].to_hash[:ip_address])
    assert_equal(8, tlv.tlvs.size)

    tlv.remove(RemoteInterfaceIpAddress_Tlv)
    assert_nil(tlv[RemoteInterfaceIpAddress_Tlv])
    assert_equal(7, tlv.tlvs.size)
  end

  def test_tlv_type_9
    stlv = SubTlv.factory(['0009 0004 0000 0001'.split.join].pack('H*'))
    assert_equal(Color_Tlv, stlv.class)
    assert_equal({:tlv_type=>9, :color=>1}, stlv.to_hash)
  end

  # A TE LSA captured by tcpdump: one link TLV with sub-TLVs 1 to 9.
  def test_te_lsa_captured
    shex = %{
                        0008 220a 0100 0005
    0aff f52e 8000 001e d240 007c 0002 0064
    0001 0001 0100 0000 0002 0004 0c01 0101
    0003 0004 c0a8 d058 0004 0004 c0a8 d059
    0005 0004 0000 0001 0006 0004 4b94 50c0
    0007 0004 4b94 50c0 0008 0020 4b94 50c0
    4b94 50c0 4b94 50c0 4b94 50c0 4b94 50c0
    4b94 50c0 4b94 50c0 4b94 50c0 0009 0004
    0000 0000
    }.split.join

    lsa = TrafficEngineering.new([shex].pack('H*'))
    assert_equal(shex, lsa.to_shex)
    tlvs = lsa.to_hash[:top_lvl_tlv][:tlvs]
    assert_equal((1..9).to_a, tlvs.map { |h| h[:tlv_type] })
    assert_equal('12.1.1.1', tlvs[1][:link_id])
    assert_equal('192.168.208.89', tlvs[3][:ip_address])

    link = Link_Tlv.new <<
      LinkType_Tlv.new(:link_type=>1) <<
      LinkId_Tlv.new(:link_id=>'12.1.1.1') <<
      LocalInterfaceIpAddress_Tlv.new(:ip_address=>'192.168.208.88') <<
      RemoteInterfaceIpAddress_Tlv.new(:ip_address=>'192.168.208.89') <<
      TrafficEngineeringMetric_Tlv.new(:te_metric=>1) <<
      MaximumBandwidth_Tlv.new(:max_bw=>155_520_000) <<
      MaximumReservableBandwidth_Tlv.new(:max_resv_bw=>155_520_000) <<
      UnreservedBandwidth_Tlv.new(:unreserved_bw=>[155_520_000]*8) <<
      Color_Tlv.new(:color=>0)
    built = TrafficEngineering.new(:advertising_router=>'10.255.245.46', :ls_age=>8,
                                   :options=>0x22, :sequence_number=>0x8000001e,
                                   :opaque_id=>5, :top_lvl_tlv=>link)
    assert_equal(shex, built.to_shex)
  end

end


