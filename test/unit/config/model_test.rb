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
                   link_attributes: {}, flex_algo: {} }, model("#{SPR} srgb start-label 16000").sr, 'the defaults')
    m = model("#{SPR} srgb start-label 17000", "#{SPR} srgb index-range 4000", "#{SPR} srlb start-label 14000",
              "#{SPR} node-segment ipv4-index 3", 'set protocols ospf area 0 interface eth1 no-adjacency-sid',
              'set protocols ospf area 0 interface eth2', "#{SPR} explicit-null")
    assert_equal({ srgb: [17_000, 4_000], srlb: [14_000, 1_000], index: 3, no_adj_sid: ['eth1'], explicit_null: true,
                   link_attributes: {}, flex_algo: {} }, m.sr)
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

  # docs/design/flex-algo.md, "Configuration", in Junos's hierarchy: the
  # definition under routing-options flex-algorithm (as Junos's OSPF
  # flex-algo page puts it), taking part and the Node-SID per algorithm
  # under protocols ospf source-packet-routing flex-algorithm.
  FA = 'set routing-options flex-algorithm'
  SFA = "#{SPR} flex-algorithm".freeze

  def test_flex_algorithm
    m = model(SPR, 'set protocols ospf admin-groups red 1', 'set protocols ospf admin-groups blue 40',
              "#{SPR} node-segment ipv4-index 1",
              "#{FA} 128 definition metric-type delay-metric", "#{FA} 128 definition priority 200",
              "#{FA} 128 definition admin-groups exclude red", "#{FA} 128 definition admin-groups include-any blue",
              "#{FA} 128 definition admin-groups include-all red", "#{FA} 128 definition admin-groups include-all blue",
              "#{FA} 128 definition srlg exclude 10", "#{SFA} 128 node-segment ipv4-index 101",
              "#{FA} 129 definition", "#{SFA} 129",
              "#{SFA} 130 no-participate")
    assert_equal({ 128 => { participate: true, index: 101,
                            definition: { metric_type: 1, priority: 200, exclude_any: [1], include_any: [40],
                                          include_all: [1, 40], exclude_srlg: [10] } },
                   129 => { participate: true, index: nil,
                            definition: { metric_type: 0, priority: 0, exclude_any: [], include_any: [], include_all: [],
                                          exclude_srlg: [] } },
                   130 => { participate: false, index: nil, definition: nil } }, m.sr[:flex_algo])
    assert_equal 2, model(SPR, "#{FA} 128 definition metric-type te-metric", "#{SFA} 128").sr[:flex_algo][128][:definition][:metric_type]
    m = model(SPR, "#{FA} 140 definition priority 5", "#{SFA} 128")
    assert_equal [128], m.sr[:flex_algo].keys, 'a definition OSPF does not take part in is not sent'
    assert_match(/routing-options flex-algorithm 140: protocols ospf source-packet-routing has no flex-algorithm 140, so OSPF does not send it/,
                 m.warnings.join("\n"))
  end

  def test_flex_algorithm_refused
    base = ['set routing-options router-id 1.1.1.1', 'set protocols ospf area 0 interface eth1', SPR]
    assert_match(/routing-options flex-algorithm 128 definition: admin-group green is not defined under protocols ospf admin-groups/,
                 errors(*base, "#{FA} 128 definition admin-groups exclude green", "#{SFA} 128").join("\n"))
    assert_match(/flex-algorithm 128 node-segment ipv4-index 8000 is past the srgb's 8000 labels/,
                 errors(*base, "#{SFA} 128 node-segment ipv4-index 8000").join("\n"))
    assert_match(/ipv4-index 5 is given to algorithms 0 and 128; each needs its own/,
                 errors(*base, "#{SPR} node-segment ipv4-index 5", "#{SFA} 128 node-segment ipv4-index 5").join("\n"))
    assert_match(/ipv4-index 7 is given to algorithms 128 and 129; each needs its own/,
                 errors(*base, "#{SFA} 128 node-segment ipv4-index 7", "#{SFA} 129 node-segment ipv4-index 7").join("\n"))
    t = Tree.new
    assert_match(/not within range \(128..255\)/, t.load("#{SFA} 127").join)
    assert_match(/not within range \(128..255\)/, t.load("#{FA} 256 definition").join)
    assert_match(/not one of: igp-metric, delay-metric, te-metric/, t.load("#{FA} 128 definition metric-type hops").join)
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

  # TI-LFA, docs/design/ti-lfa.md "Configuration": Junos's statements.
  BSO = 'set protocols ospf backup-spf-options'
  PCL = 'set protocols ospf area 0 interface eth1 post-convergence-lfa'

  def test_post_convergence_lfa
    m = model("#{SPR} node-segment ipv4-index 1", "#{BSO} use-post-convergence-lfa",
              "#{BSO} use-source-packet-routing", PCL, 'set protocols ospf area 0 interface eth2')
    assert_equal({ interfaces: { 'eth1' => :link }, maximum_labels: 30, hold: nil }, m.ti_lfa)
    m = model(SPR, "#{BSO} use-post-convergence-lfa", "#{BSO} use-source-packet-routing", "#{BSO} maximum-labels 5", PCL)
    assert_equal 5, m.ti_lfa[:maximum_labels]
    assert_nil model(SPR, "#{BSO} use-post-convergence-lfa").ti_lfa, 'no interface asks for it'
  end

  # Step 3: node-protection under it.
  def test_post_convergence_lfa_node_protection
    m = model("#{SPR} node-segment ipv4-index 1", "#{BSO} use-post-convergence-lfa", "#{BSO} use-source-packet-routing",
              PCL, 'set protocols ospf area 0 interface eth2 post-convergence-lfa node-protection')
    assert_equal({ 'eth1' => :link, 'eth2' => :node }, m.ti_lfa[:interfaces])
    assert_include Tree.parse("#{PCL} node-protection").to_set(hide: false),
                   'set protocols ospf area 0.0.0.0 interface eth1 post-convergence-lfa node-protection'
  end

  # As Junos, a commit without backup-spf-options is refused, by name;
  # and without SR, whose labels the backups are.
  def test_post_convergence_lfa_needs_its_options
    e = errors('set routing-options router-id 1.1.1.1', PCL)
    assert_include e, 'interface eth1: post-convergence-lfa needs backup-spf-options use-post-convergence-lfa'
    assert_include e, 'interface eth1: post-convergence-lfa needs backup-spf-options use-source-packet-routing'
    assert_include e, "interface eth1: post-convergence-lfa needs source-packet-routing: TI-LFA's backups are SR labels"
  end

  def test_maximum_labels_range
    t = Tree.new
    assert_match(/not within range \(2..30\)/, t.load("#{BSO} maximum-labels 31").join)
    assert_match(/not within range \(2..30\)/, t.load("#{BSO} maximum-labels 1").join)
  end

  # Junos's microloop-avoidance post-convergence-path delay, its local
  # case: the hold (docs/design/ti-lfa-hold.md, "Configuration"). In
  # milliseconds, 100 to 60000, off when absent; in seconds in the model.
  MLA = 'set protocols ospf spf-options microloop-avoidance post-convergence-path delay'

  def test_microloop_avoidance_delay
    m = model(SPR, "#{BSO} use-post-convergence-lfa", "#{BSO} use-source-packet-routing", PCL, "#{MLA} 5000")
    assert_equal 5.0, m.ti_lfa[:hold]
    assert_include Tree.parse("#{MLA} 100").to_set(hide: false), "#{MLA} 100"
    t = Tree.new
    assert_match(/not within range \(100..60000\)/, t.load("#{MLA} 99").join)
    assert_match(/not within range \(100..60000\)/, t.load("#{MLA} 60001").join)
    m = model(SPR, "#{MLA} 5000")
    assert_nil m.ti_lfa
    assert_include m.warnings, 'spf-options microloop-avoidance: no interface has post-convergence-lfa, so no repair is held'
  end

  def test_post_convergence_lfa_on_a_passive_interface_is_a_warning
    m = model(SPR, "#{BSO} use-post-convergence-lfa", "#{BSO} use-source-packet-routing",
              'set protocols ospf area 0 interface lo passive', 'set protocols ospf area 0 interface lo post-convergence-lfa')
    assert_equal({}, m.ti_lfa[:interfaces])
    assert_include m.warnings, 'interface lo: passive, so post-convergence-lfa has no neighbor to protect'
  end

  # A backup goes in at the kernel metric plus 100: the metric must leave
  # room for it.
  def test_post_convergence_lfa_needs_room_above_the_kernel_metric
    lines = ['set routing-options router-id 1.1.1.1', SPR, "#{BSO} use-post-convergence-lfa",
             "#{BSO} use-source-packet-routing", PCL]
    e = errors(*lines, 'set routing-options kernel metric 4294967200')
    assert_include e, 'interface eth1: post-convergence-lfa: backups go into the kernel at the metric plus 100, ' \
                      'so routing-options kernel metric must be 4294967195 or less'
    assert Model.new(Tree.parse((lines + ['set routing-options kernel metric 4294967195']).join("\n"))).ti_lfa
    assert Model.new(Tree.parse((lines + ['set routing-options kernel metric 4294967200',
                                          'set routing-options kernel no-install']).join("\n"))).ti_lfa, 'nothing installed'
    require 'ospfv2/fib'
    assert_equal OSPFv2::Fib::Manager::BACKUP_OFFSET, Model::BACKUP_OFFSET
  end
end
