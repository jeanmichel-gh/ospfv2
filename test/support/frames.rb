# frozen_string_literal: true

# Sends or captures Ethernet frames on one interface, through a packet
# socket (AF_PACKET), with Ruby's Socket alone. Run inside a network
# namespace by TiLfaLab (docs/design/ti-lfa.md, step 5c):
#
#   ruby frames.rb send IFACE DST_MAC FRAMES.json
#     FRAMES: [[ether_type, payload hex], ...], each sent from IFACE's
#     own address to DST_MAC, 50 ms apart.
#   ruby frames.rb capture IFACE [READY]
#     Prints each frame IFACE receives, not those it sends, as a JSON
#     line [ether_type, payload hex, when], until SIGTERM; when is the
#     wall clock, in seconds, as the capture read it. Once its socket is
#     bound, writes the file READY, if given: frames from then on are
#     captured.
#
# Root, for the packet socket.

require 'socket'
require 'json'

ETH_P_ALL = 0x0003
PACKET_OUTGOING = 4

mode, iface, *rest = ARGV
ifindex = Integer(File.read("/sys/class/net/#{iface}/ifindex"))

# struct sockaddr_ll: family, protocol (network order), ifindex, hatype,
# pkttype, halen, addr[8].
sll = ->(protocol) { [Socket::AF_PACKET, protocol, ifindex, 0, 0, 0, ''].pack('Sn i SCC a8') }
sock = Socket.new(Socket::AF_PACKET, Socket::SOCK_RAW, [ETH_P_ALL].pack('n').unpack1('S'))
sock.bind(sll.call(ETH_P_ALL))

case mode
when 'send'
  dst = [rest.fetch(0).delete(':')].pack('H*')
  src = [File.read("/sys/class/net/#{iface}/address").strip.delete(':')].pack('H*')
  JSON.parse(File.read(rest.fetch(1))).each do |type, hex|
    sock.send(dst + src + [type].pack('n') + [hex].pack('H*'), 0)
    sleep 0.05
  end
when 'capture'
  $stdout.sync = true
  trap('TERM') { exit }
  File.write(rest[0], "#{Process.pid}\n") if rest[0]
  loop do
    data, addr = sock.recvfrom(65_535)
    next if addr.to_sockaddr.getbyte(10) == PACKET_OUTGOING
    next if data.bytesize < 14

    puts JSON.generate([data.byteslice(12, 2).unpack1('n'), data.byteslice(14..).unpack1('H*'),
                        Process.clock_gettime(Process::CLOCK_REALTIME).round(4)])
  end
else
  abort "usage: #{$PROGRAM_NAME} send IFACE DST_MAC FRAMES.json | capture IFACE [READY]"
end
