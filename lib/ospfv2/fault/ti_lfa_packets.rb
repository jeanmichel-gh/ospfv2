# frozen_string_literal: true

require 'ipaddr'

module OSPFv2
  module Fault
    # The packets at the PLR (docs/design/ti-lfa.md, "The fault catalog";
    # step 5c), isis's ISIS::Fault::PACKETS: each sent to a real PLR whose
    # daemon is stopped before its link to the failure loses carrier, so
    # what follows is the kernel's alone.
    #
    # Each entry: [name, description, rfc, send, expect]. send is { send:,
    # ttl: }: :ip, an IPv4 UDP packet to the destination; or [:labels,
    # role, ...], a label stack top first over that packet, each role
    # :destination (the destination's Prefix-SID in the PLR's SRGB), :adj
    # (the PLR's Adj-SID to the failed neighbor) or :unknown (a label the
    # PLR holds no route for). ttl is the TTL of the IP header for :ip, of
    # the top label otherwise. expect is :repair, the repair then the
    # destination's label in Q's SRGB (RFC 9855 6.1 and 7.1); or :record,
    # an edge the RFC leaves open, where what happens is recorded. Each
    # packet's UDP source port is TI_LFA_PACKET_PORT plus its place in the
    # list, so an ICMP error that quotes only the headers still names it.
    TI_LFA_PACKET_PORT = 40_000

    TI_LFA_PACKETS = [
      [:packet_ip, 'an IPv4 packet to the destination', 'RFC 9855 5', { send: :ip, ttl: 64 }, :repair],
      [:packet_prefix_sid, "the destination's Prefix-SID, as the PLR's SRGB gives it, over IPv4", 'RFC 9855 6.1, 7.1',
       { send: %i[labels destination], ttl: 64 }, :repair],
      [:packet_ip_ttl_1, 'an IPv4 packet to the destination with a TTL of 1', 'RFC 9855 5',
       { send: :ip, ttl: 1 }, :record],
      [:packet_mpls_ttl_1, "the destination's Prefix-SID with a TTL of 1", 'RFC 9855 6.1',
       { send: %i[labels destination], ttl: 1 }, :record],
      [:packet_unknown_label, 'a label the PLR holds no route for', 'RFC 9855 6',
       { send: %i[labels unknown], ttl: 64 }, :record],
      [:packet_adj_sid, "the PLR's Adj-SID to the failed neighbor, over IPv4; Adj-SIDs have no backup",
       'RFC 9855 6.2', { send: %i[labels adj], ttl: 64 }, :record]
    ].freeze

    module_function

    def ti_lfa_packet_names = TI_LFA_PACKETS.map(&:first)

    def ti_lfa_packets
      TI_LFA_PACKETS.each_with_index.map do |(name, description, rfc, send, expect), i|
        { name: name, description: description, rfc: rfc, send: send[:send], ttl: send[:ttl], expect: expect,
          port: TI_LFA_PACKET_PORT + i }
      end
    end

    def ti_lfa_packet_entry(name)
      ti_lfa_packets.find { _1[:name] == name.to_sym } or
        raise ArgumentError, "unknown packet #{name.inspect}; the packets are #{ti_lfa_packet_names.join(', ')}"
    end

    # The entry +name+ as a frame's payload: [ether_type, octets], from
    # +src+ to +dst+, its labels' values by role in +labels+.
    def ti_lfa_packet(name, src:, dst:, labels: {})
      e = ti_lfa_packet_entry(name)
      kind, *roles = Array(e[:send])
      ip = ipv4_udp(src: src, dst: dst, ttl: kind == :ip ? e[:ttl] : 64, port: e[:port], payload: name.to_s)
      return [0x0800, ip] if kind == :ip

      stack = roles.each_with_index.map do |role, i|
        mpls_entry(labels.fetch(role), bottom: i == roles.size - 1, ttl: i.zero? ? e[:ttl] : 64)
      end
      [0x8847, stack.join + ip]
    end

    # The packet a UDP source port names, in a frame or in what an ICMP
    # error quotes of it, or nil.
    def ti_lfa_packet_named_by(port) = ti_lfa_packets.find { _1[:port] == port }&.fetch(:name)

    # One label stack entry (RFC 3032 2.1): label, traffic class 0, the
    # bottom of stack bit, TTL.
    def mpls_entry(label, bottom:, ttl:) = [(label << 12) | ((bottom ? 1 : 0) << 8) | ttl].pack('N')

    # An IPv4 header with no options and its checksum (RFC 791), and a UDP
    # datagram to port 9, discard, with no checksum (RFC 768).
    def ipv4_udp(src:, dst:, ttl:, port:, payload:)
      udp = [port, 9, 8 + payload.bytesize, 0].pack('n4') + payload.b
      header = [0x45, 0, 20 + udp.bytesize, 0, 0, ttl, 17, 0, IPAddr.new(src).hton, IPAddr.new(dst).hton]
               .pack('CCnnnCCna4a4')
      sum = header.unpack('n*').sum
      sum = (sum & 0xffff) + (sum >> 16) while sum > 0xffff
      header[10, 2] = [~sum & 0xffff].pack('n')
      header + udp
    end
  end
end
