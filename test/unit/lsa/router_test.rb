require "test/unit"

require 'ospfv2/lsa/router'
require 'ospfv2/lsa/lsa_factory'

class TestLsaRouter < Test::Unit::TestCase
  include OSPFv2
  def setup
    @rlsa = Router.new()
    @rlsa << @rlink1  = RouterLink.new_point_to_point(:link_id=>'1.1.1.1', :link_data=>'255.255.255.255', :metric=>11)
    @rlsa << @rlink2  = RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>12)
    @rlsa << @rlink22 = RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>122)
    @rlsa << @rlink3  = RouterLink.new_point_to_point(:link_id=>'1.1.1.3', :link_data=>'255.255.255.255', :metric=>13)
    @rlsa << @rlink4  = RouterLink.new_transit_network(:link_id=>'1.1.1.4', :link_data=>'255.255.255.255', :metric=>14)
    @rlsa << @rlink5  = RouterLink.new_point_to_point(:link_id=>'1.1.1.5', :link_data=>'255.255.255.255', :metric=>15)
  end
  
  def test_init_RouterLink
    _link1 = {:router_link_type=>1, :metric=>1, :link_data=>"255.255.255.240", :link_id=>"192.168.8.0"}
    _link2 = {:router_link_type=>2, :metric=>1, :link_data=>"255.255.255.240", :link_id=>"192.168.8.0"}
    _link3 = {:router_link_type=>3, :metric=>1, :link_data=>"255.255.255.240", :link_id=>"192.168.8.0"}
    _link =  {:router_link_type=>3, :metric=>1, :link_data=>"255.255.255.240", :link_id=>"192.168.8.0"}

    assert_equal("RouterLink:\n    LinkId: 192.168.8.0\n    LinkData: 255.255.255.240\n    RouterLinkType: stub_network\n    Metric: 1", RouterLink.new(_link3).to_s)
    assert_equal("c0a80800fffffff003000001", RouterLink.new(_link3).to_shex)
    assert_equal(:stub_network, RouterLink.new(_link3).to_hash[:router_link_type])
    assert_equal(1, RouterLink.new(_link3).to_hash[:metric])
    assert_equal("255.255.255.240", RouterLink.new(_link3).to_hash[:link_data])
    assert_equal("192.168.8.0", RouterLink.new(_link3).to_hash[:link_id])
    link = RouterLink.new(_link3)
    assert_equal(link.encode, RouterLink.new(link.encode).encode)
    assert_equal(:transit_network, RouterLink.new(_link2).to_hash[:router_link_type])
    assert_equal(:point_to_point, RouterLink.new(_link1).to_hash[:router_link_type])
  end
  
  def tests
    assert Router.new
    assert_equal '000000010000000000000000800000019dc7001800000000', Router.new.to_shex
    
    rlsa = Router.new :advertising_router => '1.1.1.1', :link_id => '2.2.2.2'
    
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.1', :link_data=>'255.255.255.255', :metric=>11)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>12)
    
    r = Router.new_ntop(rlsa.encode)
    assert_equal rlsa.to_shex, r.to_shex
    assert_equal OSPFv2::Router, r.class
    assert_equal '1.1.1.1', rlsa.to_hash[:advertising_router]
 end
  
  def test_nwveb
    r = Router.new :link_id=> '1.0.0.0', :link_data=> '255.255.255.0'
    rl = RouterLink::StubNetwork.new(:link_data=>'2.2.2.2')
    r << RouterLink::StubNetwork.new(:link_data=>'2.2.2.2')
    r << RouterLink::PointToPoint.new(:link_data=>'2.2.2.2', :link_id=>'1.1.1.1', :metric=>255)
    assert_equal 0, r.nwveb
    
    r.set_abr
    assert   r.abr?
    assert ! r.asbr?
    assert ! r.vl?
    assert ! r.wild?
    assert ! r.nssa?
    assert_equal 1, r.nwveb
    # puts r
    
    r.set_asbr
    assert   r.abr?
    assert   r.asbr?
    assert ! r.vl?
    assert ! r.wild?
    assert ! r.nssa?
    assert_equal 3, r.nwveb
    # puts r
    
    r.set_vl
    r.unset_abr
    assert ! r.abr?
    assert   r.asbr?
    assert   r.vl?
    assert ! r.wild?
    assert ! r.nssa?
    assert_equal 6, r.nwveb
    # puts r
    
    r.set_wild
    r.unset_asbr
    assert ! r.abr?
    assert ! r.asbr?
    assert   r.vl?
    assert   r.wild?
    assert ! r.nssa?
    assert_equal 12, r.nwveb
    
    r.set_nssa
    r.unset_vl
    assert ! r.abr?
    assert ! r.asbr?
    assert ! r.vl?
    assert   r.wild?
    assert   r.nssa?
    assert_equal 24, r.nwveb
    
    r.unset_wild
    r.unset_nssa
    assert_equal 0, r.nwveb
    
  end


  def _test_hash
   
    
    
    
  end


  def test_args_to_key
    assert_equal [1,'1.1.1.3'], @rlsa.args_to_key(:point_to_point, '1.1.1.3')
    assert_equal [1,'1.1.1.3'], @rlsa.args_to_key(1,'1.1.1.3')    
    assert_equal [1,'1.1.1.3'], @rlsa.args_to_key(@rlsa.links[3])
  end
  
  def test_index
    assert_equal 'Metric: 13', @rlsa[1,'1.1.1.3'].metric.to_s
  end
  
  def test_has?
    assert   @rlsa.has_link?(:point_to_point,'1.1.1.3')
    assert ! @rlsa.has_link?(:point_to_point,'1.1.1.4')
    assert   @rlsa.has_link?(2,'1.1.1.4')
    assert ! @rlsa.has_link?(:stub_network,'9.9.9.9')
  end
  
  def test_delete_link
     rlsa = Router.new()
     rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.1', :link_data=>'255.255.255.255', :metric=>11)
     rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>12)
     rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>122)
     rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.3', :link_data=>'255.255.255.255', :metric=>13)
     rlsa << RouterLink.new_transit_network(:link_id=>'1.1.1.4', :link_data=>'255.255.255.255', :metric=>14)
     rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.5', :link_data=>'255.255.255.255', :metric=>15)
     rlsa << RouterLink.new_stub_network(:link_id=>'192.168.0.0', :link_data=>'255.255.255.0', :metric=>15)
     assert_equal 7, rlsa.links.size
     assert rlsa.has_link?(:transit_network,'1.1.1.4')
     assert rlsa.has_link?(2,'1.1.1.4')
     rlsa.delete(2,'1.1.1.4')
     assert ! rlsa.has_link?(2,'1.1.1.4')
     assert_equal 6, rlsa.links.size
     rlsa.delete(:point_to_point,'1.1.1.1')
     assert ! rlsa.has_link?(1,'1.1.1.1')
     assert_equal 5, rlsa.links.size
  end

  def test_lookup
    rlsa = Router.new()
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.1', :link_data=>'255.255.255.255', :metric=>11)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>12)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>122)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.3', :link_data=>'255.255.255.255', :metric=>13)
    rlsa << RouterLink.new_transit_network(:link_id=>'1.1.1.4', :link_data=>'255.255.255.255', :metric=>14)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.5', :link_data=>'255.255.255.255', :metric=>15)
    rlsa << RouterLink.new_stub_network(:link_id=>'192.168.0.0', :link_data=>'255.255.255.0', :metric=>15)
    
    # puts rlsa
    # puts rlsa.to_s_junos
    
    assert rlsa.lookup(1,'1.1.1.1')
    assert rlsa.lookup(:point_to_point,'1.1.1.1')
    assert_equal RouterLink::PointToPoint, rlsa.lookup(1,'1.1.1.1').class
    assert rlsa.lookup(1,'1.1.1.1')
    assert rlsa[:point_to_point,'1.1.1.1']
    assert rlsa[1,'1.1.1.1']
    assert ! rlsa.lookup(2,'1.1.1.1')
    
    assert rlsa.lookup(3,'192.168.0.0')
    assert rlsa.lookup(:stub_network,'192.168.0.0')
    assert rlsa[:stub_network,'192.168.0.0']
    assert rlsa[3,'192.168.0.0']
    assert ! rlsa[1,'192.168.0.0']
    
  end

  def test_delete_by_lookup
    rlsa = Router.new()
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.1', :link_data=>'255.255.255.255', :metric=>11)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>12)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.2', :link_data=>'255.255.255.255', :metric=>122)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.3', :link_data=>'255.255.255.255', :metric=>13)
    rlsa << RouterLink.new_transit_network(:link_id=>'1.1.1.4', :link_data=>'255.255.255.255', :metric=>14)
    rlsa << RouterLink.new_point_to_point(:link_id=>'1.1.1.5', :link_data=>'255.255.255.255', :metric=>15)
    rlsa << RouterLink.new_stub_network(:link_id=>'192.168.0.0', :link_data=>'255.255.255.0', :metric=>15)
    
    assert_equal 7, rlsa.links.size
    assert rlsa.lookup(1,'1.1.1.1')
    rlsa.delete(rlsa.lookup(:point_to_point,'1.1.1.1'))
    assert_equal 6, rlsa.links.size
    rlsa.delete(rlsa.lookup(:point_to_point,'1.1.1.2'))
    assert_equal 4, rlsa.links.size
    rlsa.delete(rlsa.lookup(:point_to_point,'1.1.1.3'))
    rlsa.delete(rlsa.lookup(:point_to_point,'1.1.1.5'))
    assert_equal 2, rlsa.links.size
    
  end
  
  # Ported from the 2014 tests that sat after __END__: Router LSAs
  # captured from a router, decoded and encoded back.

  def test_decode_captured
    shex = %{
    00 01 22 01 0a ff 08 06 0a ff 08 06 80 00 01 6b
    e3 f5 00 60 00 00 00 06 c0 a8 08 00 ff ff ff f0
    03 00 00 01 01 01 01 01 0a fe f1 f1 01 00 00 01
    0a fe f1 00 ff ff ff 00 03 00 00 01 c0 a8 fe f1
    ff ff ff ff 03 00 00 00 0a ff 08 06 ff ff ff ff
    03 00 00 00 c0 a8 08 3c ff ff ff fc 03 00 00 01
    }.split.join
    lsa = Router.new_ntop([shex].pack('H*'))
    assert_equal(shex, lsa.to_shex)
    assert_equal(6, lsa.links.size)
    h = lsa.to_hash
    assert_equal('10.255.8.6', h[:ls_id])
    assert_equal('10.255.8.6', h[:advertising_router])
    assert_equal(0x22, h[:options])
    assert_equal(0x8000016b, h[:sequence_number])
    assert_equal(RouterLink::StubNetwork, lsa.lookup(3, '10.254.241.0').class)
  end

  def test_decode_captured_mt
    shex = %{
    00 01 22 01 0a ff 08 02 0a ff 08 02 80 00 00 03
    99 c4 00 40 00 00 00 02 02 02 02 02 0a fe e9 e9
    01 02 00 01 21 00 00 14 22 00 00 ff 0a fe e9 00
    ff ff ff 00 03 02 00 01 21 00 00 14 22 00 00 ff
    }.split.join
    lsa = Router.new_ntop([shex].pack('H*'))
    assert_equal(shex, lsa.to_shex)
    assert_equal(2, lsa.links.size)
    h = lsa.to_hash
    assert_equal('10.255.8.2', h[:ls_id])
    assert_equal(0x80000003, h[:sequence_number])
    assert_equal([{:id=>33, :metric=>20}, {:id=>34, :metric=>255}], h[:links][0][:mt_metrics])
    assert_equal([{:id=>33, :metric=>20}, {:id=>34, :metric=>255}], h[:links][1][:mt_metrics])
  end

end

