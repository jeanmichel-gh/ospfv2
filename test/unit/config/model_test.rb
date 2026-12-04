# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/config/model'
require 'ospfv2/core/auth'

class TestConfigModel < Test::Unit::TestCase
  include OSPFv2::Config

  def model(*lines)
    Model.new(Tree.parse((['set routing-options router-id 1.1.1.1'] + lines).join("\n")))
  end

  def errors(*lines)
    Model.new(Tree.parse(lines.join("\n")))
    flunk 'expected errors'
  rescue Error => e
    e.message.lines.map(&:chomp)
  end

  def test_interface_options
    m = model('set protocols ospf area 0 interface eth1 interface-type p2p',
              'set protocols ospf area 0 interface eth1 metric 20',
              'set protocols ospf area 0 interface eth1 priority 0',
              'set protocols ospf area 0 interface eth1 hello-interval 5',
              'set protocols ospf area 0 interface eth1 dead-interval 20',
              'set protocols ospf area 0 interface eth1 retransmit-interval 3',
              'set protocols ospf area 0 interface eth1 transit-delay 2',
              'set protocols ospf area 0 interface eth1 mtu 9000',
              'set protocols ospf area 0 interface eth1 mtu-ignore',
              'set protocols ospf area 1 interface lo passive')
    assert_equal '1.1.1.1', m.router_id
    assert_equal({ area: '0.0.0.0', type: :p2p, cost: 20, priority: 0, hello_interval: 5, dead_interval: 20,
                   rxmt_interval: 3, transmit_delay: 2, mtu: 9000, mtu_ignore: true }, m.interfaces['eth1'])
    assert_equal({ area: '0.0.0.1', type: :broadcast, passive: true }, m.interfaces['lo'])
  end

  def test_opaque
    assert_equal false, model.opaque
    assert_equal true, model('set protocols ospf opaque').opaque
  end

  SPR = 'set protocols ospf source-packet-routing'

  def test_source_packet_routing
    assert_nil model.sr
    assert_equal({ srgb: [16_000, 8_000], srlb: [15_000, 1_000], index: nil, no_adj_sid: [], explicit_null: false,
                   link_attributes: {} }, model("#{SPR} srgb start-label 16000").sr, 'the defaults')
    m = model("#{SPR} srgb start-label 17000", "#{SPR} srgb index-range 4000", "#{SPR} srlb start-label 14000",
              "#{SPR} node-segment ipv4-index 3", 'set protocols ospf area 0 interface eth1 no-adjacency-sid',
              'set protocols ospf area 0 interface eth2', "#{SPR} explicit-null")
    assert_equal({ srgb: [17_000, 4_000], srlb: [14_000, 1_000], index: 3, no_adj_sid: ['eth1'], explicit_null: true,
                   link_attributes: {} }, m.sr)
  end

  # docs/design/flex-algo.md, "Configuration": the interface's link
  # attributes, colors by bit from admin-groups.
  def test_link_attributes
    i = 'set protocols ospf area 0 interface eth1'
    m = model(SPR, 'set protocols ospf admin-groups red 1', 'set protocols ospf admin-groups blue 40',
              "#{i} admin-group blue", "#{i} admin-group red", "#{i} delay-metric 5000", "#{i} te-metric 100",
              "#{i} srlg 10", "#{i} srlg 5", 'set protocols ospf area 0 interface eth2 te-metric 3')
    assert_equal({ 'eth1' => { affinity: [1, 40], delay: 5000, te_metric: 100, srlg: [5, 10] }, 'eth2' => { te_metric: 3 } },
                 m.sr[:link_attributes])
    m = model(SPR, "#{i} passive", "#{i} te-metric 7")
    assert_equal({}, m.sr[:link_attributes])
    assert_match(/interface eth1: passive, so te-metric describe no link/, m.warnings.join("\n"))
  end

  def test_link_attributes_refused
    base = ['set routing-options router-id 1.1.1.1', 'set protocols ospf area 0 interface eth1']
    i = 'set protocols ospf area 0 interface eth1'
    assert_match(/interface eth1: admin-group green is not defined under protocols ospf admin-groups/,
                 errors(*base, SPR, "#{i} admin-group green").join("\n"))
    assert_match(/interface eth1: admin-group, delay-metric, te-metric and srlg .* need source-packet-routing/,
                 errors(*base, "#{i} te-metric 5").join("\n"))
    assert_equal({}, model(*base, 'set protocols ospf admin-groups red 1').interfaces['eth1'].slice(:affinity),
                 'names alone need no SR')
  end

  def test_source_packet_routing_refused
    base = ['set routing-options router-id 1.1.1.1', 'set protocols ospf area 0 interface eth1']
    assert_match(/srgb 15500-23499 and the srlb 15000-15999 overlap/,
                 errors(*base, "#{SPR} srgb start-label 15500").join("\n"))
    assert_match(/node-segment ipv4-index 8000 is past the srgb's 8000 labels/,
                 errors(*base, "#{SPR} node-segment ipv4-index 8000").join("\n"))
    assert_match(/srgb: 1048000 \+ 8000 labels passes the last label, 1048575/,
                 errors(*base, "#{SPR} srgb start-label 1048000").join("\n"))
  end

  def test_authentication_specs_build
    m = model('set protocols ospf area 0 interface a authentication simple-password pw',
              'set protocols ospf area 0 interface b authentication md5 1 key k1',
              'set protocols ospf area 0 interface b authentication hmac-sha-256 2 key k2',
              'set protocols ospf area 0 interface b authentication send-key 1')
    assert_equal({ type: :simple, password: 'pw' }, m.interfaces['a'][:auth])
    b = m.interfaces['b'][:auth]
    assert_equal({ type: :crypto, send_key: 1,
                   keys: [{ id: 1, algorithm: :md5, secret: 'k1' }, { id: 2, algorithm: :hmac_sha256, secret: 'k2' }] }, b)
    auth = OSPFv2::Core::Auth.build(b)
    assert_equal 1, auth.send_key.id
  end

  def test_errors_are_collected
    errs = errors('set protocols ospf area 0 interface eth1',
                  'set protocols ospf area 1 interface eth1',
                  'set protocols ospf area 0 interface eth2 hello-interval 10',
                  'set protocols ospf area 0 interface eth2 dead-interval 10',
                  'set protocols ospf area 0 interface eth3 authentication simple-password pw',
                  'set protocols ospf area 0 interface eth3 authentication md5 1 key k',
                  'set protocols ospf area 0 interface eth4 authentication md5 1 key k',
                  'set protocols ospf area 0 interface eth4 authentication hmac-sha-1 1 key k',
                  'set protocols ospf area 0 interface eth5 authentication md5 1 key k',
                  'set protocols ospf area 0 interface eth5 authentication send-key 9')
    assert_equal 6, errs.size, errs.join("\n")
    assert_match(/router-id is required/, errs[0])
    assert_match(/eth1 is in area 0.0.0.0 and area 0.0.0.1/, errs.join)
    assert_match(/dead-interval 10 must be above hello-interval 10/, errs.join)
    assert_match(/eth3: use either simple-password or keys/, errs.join)
    assert_match(/eth4: key id 1 used by two algorithms/, errs.join)
    assert_match(/eth5: send-key 9 is not a configured key/, errs.join)
  end

  def test_dead_interval_is_checked_against_the_default_hello
    errs = errors('set routing-options router-id 1.1.1.1', 'set protocols ospf area 0 interface eth1 dead-interval 5')
    assert_equal ['interface eth1: dead-interval 5 must be above hello-interval 10'], errs
    require 'ospfv2/core'
    assert_equal OSPFv2::Core::Interface::DEFAULTS[:hello_interval], Model::DEFAULT_HELLO
  end

  def test_disabled_interfaces_and_warnings
    m = model('set protocols ospf area 0 interface eth1 disable')
    assert_empty m.interfaces
    assert_equal ['interface eth1 is disabled', 'no OSPF interfaces configured'], m.warnings
    assert_equal ['no OSPF interfaces configured'], model.warnings
  end

  def test_stub_areas
    m = model('set protocols ospf area 1 interface eth1', 'set protocols ospf area 1 stub',
              'set protocols ospf area 2 interface eth2', 'set protocols ospf area 2 stub default-metric 5',
              'set protocols ospf area 2 stub no-summaries')
    assert_equal({ '0.0.0.1' => { stub: { default_metric: nil, no_summaries: false } },
                   '0.0.0.2' => { stub: { default_metric: 5, no_summaries: true } } }, m.areas)
    assert_match(/backbone and cannot be a stub/, errors('set routing-options router-id 1.1.1.1',
                                                         'set protocols ospf area 0 stub').join)
  end

  def test_nssa_areas
    m = model('set protocols ospf area 1 interface eth1', 'set protocols ospf area 1 nssa',
              'set protocols ospf area 2 interface eth2',
              'set protocols ospf area 2 nssa default-lsa default-metric 5 metric-type 1',
              'set protocols ospf area 2 nssa no-summaries')
    assert_equal({ '0.0.0.1' => { nssa: { default_lsa: nil, no_summaries: false } },
                   '0.0.0.2' => { nssa: { default_lsa: { metric: 5, type: 1 }, no_summaries: true } } }, m.areas)
    assert_match(/cannot be an NSSA/, errors('set routing-options router-id 1.1.1.1',
                                                                              'set protocols ospf area 0 nssa').join)
    assert_match(/both stub and nssa/, errors('set routing-options router-id 1.1.1.1', 'set protocols ospf area 1 stub',
                                              'set protocols ospf area 1 nssa').join)
  end

  # Junos: [edit protocols ospf area area-id interface interface-name]
  # bfd-liveness-detection { minimum-interval ms; multiplier n; }
  def test_bfd_liveness_detection
    m = model('set protocols ospf area 0 interface eth1 bfd-liveness-detection minimum-interval 300',
              'set protocols ospf area 0 interface eth1 bfd-liveness-detection multiplier 4',
              'set protocols ospf area 0 interface eth2 bfd-liveness-detection',
              'set protocols ospf area 0 interface eth3')
    assert_equal({ minimum_interval: 300, multiplier: 4 }, m.interfaces['eth1'][:bfd])
    assert_equal({}, m.interfaces['eth2'][:bfd], 'alone: bfdd4r\'s timers')
    refute m.interfaces['eth3'].key?(:bfd)
  end

  def test_bfd_liveness_detection_ranges
    t = Tree.new
    assert_match(/not within range \(1..255000\)/,
                 t.load('set protocols ospf area 0 interface eth1 bfd-liveness-detection minimum-interval 0').join)
    assert_match(/not within range \(1..255\)/,
                 t.load('set protocols ospf area 0 interface eth1 bfd-liveness-detection multiplier 256').join)
  end

  def test_bfd_on_a_passive_interface_is_a_warning
    m = model('set protocols ospf area 0 interface lo passive',
              'set protocols ospf area 0 interface lo bfd-liveness-detection')
    refute m.interfaces['lo'].key?(:bfd)
    assert_include m.warnings, 'interface lo: passive, so bfd-liveness-detection has no neighbor to run on'
  end
end
