# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/fault'
require_relative '../support/ti_lfa_lab'

# The catalog's packets at the PLR (OSPFv2::Fault::TI_LFA_PACKETS;
# docs/design/ti-lfa.md, step 5c): each built as H sends it, and read back
# as A and H capture it (TiLfaLab.read_frame).
class TestFaultTiLfaPackets < Test::Unit::TestCase
  F = OSPFv2::Fault
  LABELS = { destination: 17_003, adj: 10_101, unknown: 99_999 }.freeze

  def build(name) = F.ti_lfa_packet(name, src: '10.9.0.2', dst: '10.255.0.3', labels: LABELS)

  def test_six_packets_each_on_its_own_port
    assert_equal %i[packet_ip packet_prefix_sid packet_ip_ttl_1 packet_mpls_ttl_1 packet_unknown_label packet_adj_sid],
                 F.ti_lfa_packet_names
    ports = F.ti_lfa_packets.map { _1[:port] }
    assert_equal (40_000..40_005).to_a, ports
    F.ti_lfa_packets.each { assert_equal _1[:name], F.ti_lfa_packet_named_by(_1[:port]) }
    assert_nil F.ti_lfa_packet_named_by(9)
    assert_raise(ArgumentError) { F.ti_lfa_packet_entry(:nope) }
  end

  # RFC 791: the header's checksum sums to 0xffff with itself.
  def test_an_ip_packet
    type, octets = build(:packet_ip)
    assert_equal 0x0800, type
    header = octets.byteslice(0, 20)
    assert_equal [0x45, 64, 17], header.unpack('C x7 C C')
    sum = header.unpack('n*').sum
    sum = (sum & 0xffff) + (sum >> 16) while sum > 0xffff
    assert_equal 0xffff, sum
    assert_equal ['10.9.0.2', '10.255.0.3'], [12, 16].map { IPAddr.new_ntoh(header.byteslice(_1, 4)).to_s }
    assert_equal [40_000, 9, 8 + 'packet_ip'.bytesize], octets.byteslice(20, 6).unpack('n3')
    assert_equal 'packet_ip', octets.byteslice(28..)
  end

  # RFC 3032 2.1: label, traffic class, S, TTL; the TTL of 1 on the top
  # label only.
  def test_a_labelled_packet
    type, octets = build(:packet_mpls_ttl_1)
    assert_equal 0x8847, type
    assert_equal [(17_003 << 12) | 0x100 | 1].pack('N'), octets.byteslice(0, 4)
    assert_equal 64, octets.getbyte(4 + 8), 'the IP TTL under the label'
    assert_equal 1, build(:packet_ip_ttl_1)[1].getbyte(8)
    assert_raise(KeyError) { F.ti_lfa_packet(:packet_adj_sid, src: '10.9.0.2', dst: '10.255.0.3') }
  end

  def test_read_back_as_captured
    F.ti_lfa_packet_names.each do |name|
      got = TiLfaLab.read_frame(*build(name))
      want = { packet_ip: [], packet_ip_ttl_1: [], packet_prefix_sid: [17_003], packet_mpls_ttl_1: [17_003],
               packet_unknown_label: [99_999], packet_adj_sid: [10_101] }.fetch(name)
      assert_equal [name, want], [got[:packet], got[:labels]]
    end
    # Two labels pushed over the IP packet, as a repair forwards it.
    _, ip = build(:packet_ip)
    two = F.mpls_entry(20_005, bottom: false, ttl: 63) + F.mpls_entry(19_003, bottom: true, ttl: 63) + ip
    assert_equal({ packet: :packet_ip, labels: [20_005, 19_003], ttl: 64 }, TiLfaLab.read_frame(0x8847, two))
    assert_nil TiLfaLab.read_frame(0x0806, 'arp')
  end

  # An ICMP error names the packet it quotes by its UDP source port.
  def test_an_icmp_error_names_what_it_quotes
    _, ip = build(:packet_ip_ttl_1)
    icmp = [11, 0, 0, 0].pack('CCnN') + ip.byteslice(0, 28)
    reply = F.ipv4_udp(src: '10.9.0.1', dst: '10.9.0.2', ttl: 64, port: 1, payload: '').byteslice(0, 20)
    reply.setbyte(9, 1)
    assert_equal({ icmp: [11, 0], quotes: :packet_ip_ttl_1 }, TiLfaLab.read_frame(0x0800, reply + icmp))
  end
end
