# frozen_string_literal: true

require 'io/wait'

# A netlink socket with a kernel's MPLS label table behind it, for
# Fib::Netlink's unit tests (docs/design/ti-lfa-hold.md, step 9c). It
# answers as the kernel does: an ack per message that asks for one, an
# error for any that fails, and a dump as NLM_F_MULTI parts then
# NLMSG_DONE. A label route is kept as the body it was sent with.
#
# Each reply is a datagram of its own, and readiness is a real pipe, so
# a receive with nothing queued blocks as a socket's does.
#
# Faults:
#   refuse[16004] = Errno::ENODEV  that label route is refused
#   stall = 3       answer three more messages, then hold every reply
#   stall_dump      a dump's parts come, its NLMSG_DONE does not
#   enobufs         the next receive raises ENOBUFS
#   fail_send = 1   the second send (counting from 0) fails
#   dump_intr = 1   the next dump leaves out its first label route and
#                   flags its NLMSG_DONE NLM_F_DUMP_INTR, as the kernel
#                   does when the table changed under it
#   dump_error = Errno::EBUSY  the next dump's NLMSG_DONE carries an error
#   noise           replies to no request of ours keep arriving
class FakeNetlink
  RTM_NEWROUTE = 24
  RTM_DELROUTE = 25
  RTM_GETROUTE = 26
  NLMSG_ERROR = 2
  NLMSG_DONE = 3
  NLM_F_MULTI = 0x2
  NLM_F_ACK = 0x4
  NLM_F_DUMP_INTR = 0x10
  NLM_F_REPLACE = 0x100
  NLM_F_EXCL = 0x200
  NLM_F_CREATE = 0x400

  attr_reader :labels, :messages, :sends, :unread_at_send, :refuse, :held
  attr_accessor :stall, :stall_dump, :enobufs, :fail_send, :dump_intr, :dump_error, :noise

  def initialize
    @labels = {}       # label => body
    @messages = []     # [type, flags, body] per message received
    @sends = 0
    @unread_at_send = [] # replies not yet read when each datagram came
    @refuse = {}
    @queue = []
    @held = []
    @r, @w = IO.pipe
    @closed = false
    @dump_intr = 0
  end

  def send(data, _flags, _addr)
    raise Errno::ENOMEM if @fail_send == @sends
    @sends += 1
    @unread_at_send << @queue.size
    off = 0
    while off + 16 <= data.bytesize
      len, type, flags, seq, = data.byteslice(off, 16).unpack('LSSLL')
      body = data.byteslice(off + 16, len - 16)
      @messages << [type, flags & ~0x1, body]
      handle(type, flags, seq, body, data.byteslice(off, 16))
      off += (len + 3) & ~3
    end
    data.bytesize
  end

  def wait_readable(timeout)
    return self if @noise
    @r.wait_readable(timeout) ? self : nil
  end

  def recv(_n)
    if @enobufs
      @enobufs = false
      raise Errno::ENOBUFS
    end
    @r.read(1)
    @queue.shift
  end

  def recv_nonblock(n, exception: true)
    return recv(n) if @enobufs || !@queue.empty?
    return [36, NLMSG_ERROR, 0, 0xdead_beef, 0].pack('LSSLL') + [0].pack('l') + ("\0" * 16) if @noise
    raise IO::EAGAINWaitReadable, 'no reply queued' if exception
    :wait_readable
  end

  # The replies held back by +stall+ arrive now, late.
  def release!
    @held.each { reply(_1) }
    @held.clear
    @stall = nil
  end

  def setsockopt(*); end
  def bind(*); end
  def close = (@closed = true)
  def closed? = @closed

  private

  def handle(type, flags, seq, body, header)
    case type
    when RTM_GETROUTE
      parts = @labels.values
      done = NLM_F_MULTI
      if @dump_intr.positive?
        @dump_intr -= 1
        parts = parts.drop(1)
        done |= NLM_F_DUMP_INTR
      end
      err = @dump_error ? -@dump_error::Errno : 0
      @dump_error = nil
      parts.each { |b| queue([16 + b.bytesize, RTM_NEWROUTE, NLM_F_MULTI, seq, 0].pack('LSSLL') + b) }
      queue([20, NLMSG_DONE, done, seq, 0].pack('LSSLL') + [err].pack('l')) unless @stall_dump
    when RTM_NEWROUTE, RTM_DELROUTE
      err = apply(type, flags, body)
      return if err.zero? && (flags & NLM_F_ACK).zero?
      queue([36, NLMSG_ERROR, 0, seq, 0].pack('LSSLL') + [err].pack('l') + header)
    end
  end

  def apply(type, flags, body)
    label = attrs(body.byteslice(12..))[1].unpack1('N') >> 12
    if type == RTM_DELROUTE
      return -Errno::ENOENT::Errno unless @labels.delete(label)
      return 0
    end
    return -@refuse[label]::Errno if @refuse.key?(label)
    return -Errno::EEXIST::Errno if (flags & NLM_F_EXCL).nonzero? && @labels.key?(label)
    return -Errno::ENOENT::Errno if (flags & NLM_F_CREATE).zero? && !@labels.key?(label)
    @labels[label] = body
    0
  end

  def queue(datagram)
    if @stall
      return @held << datagram if @stall <= 0
      @stall -= 1 if datagram.byteslice(4, 2).unpack1('S') == NLMSG_ERROR
    end
    reply(datagram)
  end

  def reply(datagram)
    @queue << datagram
    @w.write('x')
  end

  def attrs(data)
    out = {}
    off = 0
    while off + 4 <= data.bytesize
      len, type = data.byteslice(off, 4).unpack('SS')
      break if len < 4
      out[type & 0x3fff] = data.byteslice(off + 4, len - 4)
      off += (len + 3) & ~3
    end
    out
  end
end
