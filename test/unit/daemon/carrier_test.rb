# frozen_string_literal: true

require 'test/unit'
require 'tmpdir'
require 'ospfv2/daemon'
require 'ospfv2/daemon/link_watch'

# A lost carrier takes the interface down at once (docs/design/ti-lfa.md,
# step 2c; RFC 2328 section 9.2, InterfaceDown): the neighbor is killed
# and its routes go, without waiting for BFD or the 40 s dead interval.
# On the fake clock over Hub; FakeSystem#carrier stands for the kernel's
# RTM_NEWLINK.
#
#   ospfd 1.1.1.1 --eth1 10.0.12.0/30-- 2.2.2.2
class TestDaemonCarrier < Test::Unit::TestCase
  include OSPFv2

  CONFIG = ['set routing-options router-id 1.1.1.1',
            'set protocols ospf area 0 interface eth1 interface-type p2p',
            'set protocols ospf area 0 interface lo passive'].freeze

  def setup
    @dir = Dir.mktmpdir('ospfd-carrier')
    @path = File.join(@dir, 'ospfd.conf')
    File.write(@path, CONFIG.join("\n"))
    @loop = EventLoop.new(clock: Clock::Fake.new, on_error: ->(e) { raise e })
    hub = Transport::Hub.new
    @system = Daemon::FakeSystem.new
    @system.set('eth1', '10.0.12.1/30')
    @system.set('lo', '1.1.1.1/32')
    @peer = Core::Instance.new(router_id: '2.2.2.2', loop: @loop)
    @peer.add_interface(name: 'e0', address: '10.0.12.2/30', type: :p2p,
                        transport: Transport::Loopback.new(hub, '10.0.12.2'))
    @peer.add_interface(name: 'lo', address: '2.2.2.2/32', passive: true)
    @peer.start
    @d = Daemon.new(config_path: @path, loop: @loop, system: @system,
                    transport: ->(_, ip) { Transport::Loopback.new(hub, ip) }, logger: ->(*) {})
    @d.start
    assert @loop.run_until(120) { full? && route? }, 'the adjacency comes up'
    # Settled: our router-LSA was not just originated, so MinLSInterval
    # (RFC 2328 section 12.4) does not hold the next one back.
    @loop.advance(30)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def full? = @d.instance.neighbors.any?(&:full?)

  def route? = @d.instance.routes.key?([Core::Addr.to_i('2.2.2.2'), 32])

  def test_the_daemon_watches_links
    assert @system.watching?
  end

  # The kernel says carrier went: the neighbor and its routes are gone
  # within 200 ms (SPF's initial back-off is 50), where the dead
  # interval would take 40 s and the RECHECK poll up to 5.
  def test_carrier_loss_kills_the_neighbor_at_once
    @system.carrier('eth1', false)
    assert @loop.run_until(0.2) { @d.instance.neighbors.empty? && !route? }, @d.views.neighbors.inspect
    refute @d.instance.interfaces.key?('eth1')
    iface = @d.views.interfaces.find { _1[:name] == 'eth1' }
    assert_equal [:pending, 'no carrier'], iface&.values_at(:state, :reason), @d.views.interfaces.inspect
  end

  # Without the kernel's word, the RECHECK poll sees it.
  def test_the_poll_sees_it_too
    @system.set('eth1', '10.0.12.1/30', running: false)
    assert @loop.run_until(Daemon::RECHECK + 1) { @d.instance.neighbors.empty? }
  end

  def test_carrier_back
    @system.carrier('eth1', false)
    assert @loop.run_until(0.2) { @d.instance.neighbors.empty? }
    @system.carrier('eth1', true)
    assert @loop.run_until(120) { full? && route? }
  end

  def test_stop_lets_the_watch_go
    @d.stop
    refute @system.watching?
  end
end

# The netlink messages LinkWatch reacts to.
class TestLinkWatch < Test::Unit::TestCase
  W = OSPFv2::Daemon::LinkWatch

  def msg(type, body = "\0" * 16) = [16 + body.bytesize, type, 0, 0, 0].pack('LSSLL') + body

  def test_a_link_message_is_a_change
    assert W.link_changed?(msg(W::RTM_NEWLINK))
    assert W.link_changed?(msg(W::RTM_DELLINK))
    assert W.link_changed?(msg(20, "\0" * 5) + "\0" * 3 + msg(W::RTM_NEWLINK)), 'after a padded message'
  end

  def test_others_are_not
    refute W.link_changed?(msg(20))
    refute W.link_changed?('')
    refute W.link_changed?([8, 16].pack('LS') + "\0" * 10), 'a length under the header'
  end
end
