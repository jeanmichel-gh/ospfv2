# frozen_string_literal: true

require 'socket'
require 'io/wait'
require_relative '../fib'

module OSPFv2
  module Fib
    # The Linux kernel routing table over rtnetlink, in plain Ruby.
    #
    #   nl = Fib::Netlink.new(protocol: 89, table: 254)
    #   nl.add(Fib::Route.new(prefix, 24, [['eth1', gateway]], 20))
    #   nl.dump     # our routes: this protocol id, this table
    #   nl.delete(route)
    #
    # Our routes carry their own protocol id (rtm_protocol), 89 by default
    # (OSPF's IP protocol number, unused by other daemons: FRR's ospfd is
    # 188), so we only ever see and touch our own. A new route goes in with
    # NLM_F_EXCL, so it never overwrites someone else's route to the same
    # prefix at the same metric; only a route already ours is replaced.
    # Equal-cost next hops go in as one multipath route. IPv4 only. Needs
    # CAP_NET_ADMIN.
    class Netlink
      AF_NETLINK = 16
      NETLINK_ROUTE = 0

      RTM_NEWROUTE = 24
      RTM_DELROUTE = 25
      RTM_GETROUTE = 26
      NLMSG_ERROR = 2
      NLMSG_DONE = 3

      NLM_F_REQUEST = 0x1
      NLM_F_MULTI = 0x2
      NLM_F_ACK = 0x4
      NLM_F_DUMP_INTR = 0x10
      NLM_F_REPLACE = 0x100
      NLM_F_EXCL = 0x200
      NLM_F_CREATE = 0x400
      NLM_F_DUMP = 0x300

      RTA_DST = 1
      RTA_OIF = 4
      RTA_GATEWAY = 5
      RTA_PRIORITY = 6
      RTA_MULTIPATH = 9
      RTA_TABLE = 15
      # MPLS (linux/rtnetlink.h, lwtunnel.h, mpls_iptunnel.h), as isisd's
      # Forwarding::Netlink has them.
      RTA_VIA = 18
      RTA_NEWDST = 19
      RTA_ENCAP_TYPE = 21
      RTA_ENCAP = 22
      NLA_F_NESTED = 0x8000
      LWTUNNEL_ENCAP_MPLS = 1
      MPLS_IPTUNNEL_DST = 1
      AF_MPLS = 28

      RTN_UNICAST = 1
      RT_SCOPE_UNIVERSE = 0

      RECV = 1 << 16
      LINKS_TTL = 30 # seconds the interface index map is trusted
      # A reply not here this many seconds after its request is not
      # coming: netlink(7), "Netlink is not a reliable protocol".
      TIMEOUT = 1.0
      # A batch goes out in datagrams of at most this many octets, each
      # one's acks read before the next is sent, so they never overrun the
      # receive buffer (docs/design/ti-lfa-hold.md, "A batch").
      DATAGRAM = 60_000
      ADDR = [AF_NETLINK, 0, 0, 0].pack('SSLL').freeze

      attr_reader :protocol, :table

      # protocol: our rtm_protocol id, 1..255 but not one the kernel uses
      # table:    routing table id, 254 is main
      # links:    ->() { { "eth1" => ifindex } }, getifaddrs by default
      # timeout:  seconds to wait for a request's replies
      # datagram: the most octets a batch sends at once
      # socket:   a netlink socket to use, a fake in tests
      def initialize(protocol: 89, table: 254, links: nil, timeout: TIMEOUT, datagram: DATAGRAM, socket: nil)
        raise ArgumentError, "protocol #{protocol} is the kernel's own (5..255 allowed)" unless protocol.between?(5, 255)
        raise ArgumentError, "table #{table} out of range" unless table.between?(1, 0xffff_ffff)
        @protocol = protocol
        @table = table
        @links_source = links || method(:host_links)
        @links_map = nil
        @links_at = nil
        @timeout = timeout
        @datagram = datagram
        @seq = 0
        @lock = Mutex.new
        if socket
          @sock = socket
          return
        end
        @sock = Socket.new(AF_NETLINK, Socket::SOCK_RAW, NETLINK_ROUTE)
        begin
          @sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 1 << 21)
          @sock.bind(ADDR)
        rescue StandardError
          @sock.close
          raise
        end
      end

      # A route new to us. Refused (Fib::Error) if the kernel already has a
      # route to the prefix at this metric, whoever it belongs to.
      def add(route)
        request(RTM_NEWROUTE, NLM_F_CREATE | NLM_F_EXCL, encode(route, hops: true))
      rescue Error => e
        raise unless e.message.start_with?('File exists')
        raise Error, "another route to #{route.dest_s} with metric #{route.metric} is in the kernel"
      end

      # A route that is ours already. If it has gone, it is added again.
      def replace(route)
        request(RTM_NEWROUTE, NLM_F_REPLACE, encode(route, hops: true))
      rescue Error => e
        raise unless e.message.start_with?('No such file or directory')
        add(route)
      end

      def delete(route)
        request(RTM_DELROUTE, 0, encode(route, hops: false))
      rescue Error => e
        raise unless e.message.start_with?('No such process') # ESRCH: gone already
      end

      # ---- label routes (SR-MPLS), as `ip -M route` sends them ----

      def add_label(l)
        request(RTM_NEWROUTE, NLM_F_CREATE | NLM_F_EXCL, encode_label(l, hops: true))
      rescue Error => e
        raise unless e.message.start_with?('File exists')
        raise Error, "label #{l.label} is in the kernel already"
      end

      def replace_label(l)
        request(RTM_NEWROUTE, NLM_F_REPLACE, encode_label(l, hops: true))
      rescue Error => e
        raise unless e.message.start_with?('No such file or directory')
        add_label(l)
      end

      def delete_label(l)
        request(RTM_DELROUTE, 0, encode_label(l, hops: false))
      rescue Error => e
        raise unless e.message.start_with?('No such process', 'No such file or directory')
      end

      # Label route changes as one batch (docs/design/ti-lfa-hold.md, "A
      # batch, and what it leaves uncertain"). +ops+ are [op, Label], op
      # :add, :replace or :delete, each doing what add_label, replace_label
      # or delete_label does. Every message asks for its own ack. They go
      # in datagrams of at most +datagram+ octets, and each datagram's acks
      # are read before the next is sent. A replace of a route that has
      # gone is sent again as an add, in a second batch, as replace_label
      # does.
      #
      # Returns one result per op, in order: nil, or the Fib::Error that op
      # alone would have raised. Raises Fib::Uncertain when some outcome is
      # not known: a send failed (earlier datagrams may have gone in), the
      # receive buffer overflowed (ENOBUFS), or a reply did not come within
      # +timeout+. The caller then reads the label table back.
      def label_batch(ops)
        results = Array.new(ops.size)
        frames = {}
        ops.each_with_index do |(op, l), i|
          frames[i] = label_frame(op, l)
        rescue Error => e
          results[i] = e # no interface: not sent, as the one-by-one path
        end
        again = {}
        transmit(frames).each do |i, err|
          op, l = ops[i]
          next if err.zero?
          if op == :replace && err == -Errno::ENOENT::Errno
            again[i] = label_frame(:add, l)
          elsif op == :delete && [-Errno::ESRCH::Errno, -Errno::ENOENT::Errno].include?(err)
            nil # gone already
          else
            results[i] = label_error(op, l, err)
          end
        end
        transmit(again).each { |i, err| results[i] = label_error(:add, ops[i][1], err) unless err.zero? }
        results
      end

      # Our label routes, as Fib::Labels.
      def dump_labels
        names = links(fresh: true).invert
        msgs = @lock.synchronize do
          seq = send_msg(RTM_GETROUTE, NLM_F_DUMP, rtmsg(0, 0, 0, family: AF_MPLS))
          collect(seq)
        end
        msgs.filter_map { |type, body| decode_label(body, names) if type == RTM_NEWROUTE }
      end

      # Our routes in our table, as Fib::Routes. +protocols+ reads other
      # protocols' routes instead (read only: we change only our own).
      def dump(protocols: [@protocol])
        names = links(fresh: true).invert
        msgs = @lock.synchronize do
          seq = send_msg(RTM_GETROUTE, NLM_F_DUMP, rtmsg(0, 0, 0))
          collect(seq)
        end
        msgs.filter_map { |type, body| decode(body, names, protocols) if type == RTM_NEWROUTE }
      end

      def close
        @sock.close unless @sock.closed?
      end

      private

      # ---- encoding ----

      def rtmsg(dst_len, table, protocol, type: 0, scope: 0, family: Socket::AF_INET)
        [family, dst_len, 0, 0, table < 256 ? table : 252, protocol, scope, type, 0].pack('CCCCCCCCL')
      end

      # One label stack entry (RFC 3032 section 2.1): the label, Exp 0, the
      # bottom-of-stack bit, TTL 0 for the kernel to fill.
      def stack(label) = [(label << 12) | 0x100].pack('N')

      # A swap to several labels, top first: one RTA_NEWDST with the
      # bottom-of-stack bit on its last entry only, as `ip -M route add L
      # as M/N` (a TI-LFA repair, docs/design/ti-lfa-repair-on-detection.md).
      def stacks(labels)
        labels = Array(labels)
        labels.each_with_index.map { |l, i| [(l << 12) | (i == labels.size - 1 ? 0x100 : 0)].pack('N') }.join
      end

      # The push of +label+ on an IP route's next hop, or nothing. A stack,
      # top first, goes in one MPLS_IPTUNNEL_DST, the bottom-of-stack bit
      # on its last entry only (RFC 3032 section 2.1), as iproute2's
      # `encap mpls 18005/17004/16002`.
      def encap(label)
        labels = Array(label)
        return ''.b if labels.empty? || labels == [IMPLICIT_NULL]
        dst = labels.each_with_index.map { |l, i| [(l << 12) | (i == labels.size - 1 ? 0x100 : 0)].pack('N') }.join
        attr(RTA_ENCAP | NLA_F_NESTED, attr(MPLS_IPTUNNEL_DST, dst)) +
          attr(RTA_ENCAP_TYPE, [LWTUNNEL_ENCAP_MPLS].pack('S'))
      end

      def ifindex(name)
        links[name] || links(fresh: true)[name] || raise(Error, "no interface #{name}")
      end

      # An MPLS label route: rtmsg AF_MPLS, 20 bits, the table in the rtmsg
      # and no RTA_TABLE, RTA_DST the label; per next hop RTA_NEWDST (a
      # swap), RTA_VIA (an address) and the interface. iproute2 6.19's
      # layout for `ip -M route add L as M via inet A dev D proto 89`,
      # captured with strace (test/unit/fib/netlink_test.rb). Each
      # attribute is one pack, padding included: a batch encodes thousands
      # (docs/design/ti-lfa-hold.md, "9c, measured").
      def encode_label(l, hops:)
        @label_rtmsg ||= rtmsg(20, 254, @protocol, type: RTN_UNICAST, scope: RT_SCOPE_UNIVERSE, family: AF_MPLS).freeze
        body = @label_rtmsg + [8, RTA_DST, (l.label << 12) | 0x100].pack('SSN')
        return body unless hops
        if l.next_hops.size == 1
          ifname, gw, out = l.next_hops.first
          body << label_hop(gw, out) << [8, RTA_OIF, ifindex(ifname)].pack('SSl')
        else
          nh = l.next_hops.map do |ifname, gw, out|
            sub = label_hop(gw, out)
            [8 + sub.bytesize, 0, 0, ifindex(ifname)].pack('SCCl') + sub
          end.join
          body << attr(RTA_MULTIPATH, nh)
        end
        body
      end

      # One next hop's swap and address: RTA_NEWDST, then RTA_VIA (an
      # AF_INET address, 10 octets padded to 12).
      def label_hop(gw, out)
        hop = case out
              when nil then ''.b
              when Integer then [8, RTA_NEWDST, (out << 12) | 0x100].pack('SSN')
              else attr(RTA_NEWDST, stacks(out))
              end
        gw ? hop << [10, RTA_VIA, Socket::AF_INET, gw, 0].pack('SSSNS') : hop
      end

      def attr(type, data)
        len = 4 + data.bytesize
        [len, type].pack('SS') + data + ("\0" * pad(len))
      end

      def pad(len) = (4 - (len % 4)) % 4

      def encode(route, hops:)
        body = rtmsg(route.prefix_len, @table, @protocol, type: RTN_UNICAST, scope: RT_SCOPE_UNIVERSE)
        body << attr(RTA_TABLE, [@table].pack('L'))
        body << attr(RTA_DST, [route.prefix].pack('N'))
        body << attr(RTA_PRIORITY, [route.metric].pack('L'))
        return body unless hops
        index = lambda do |name|
          links[name] || links(fresh: true)[name] || raise(Error, "no interface #{name}")
        end
        if route.next_hops.size == 1
          ifname, gw, label = route.next_hops.first
          body << encap(label)
          body << attr(RTA_GATEWAY, [gw].pack('N')) if gw
          body << attr(RTA_OIF, [index.call(ifname)].pack('l'))
        else
          nh = route.next_hops.map do |ifname, gw, label|
            sub = encap(label) + (gw ? attr(RTA_GATEWAY, [gw].pack('N')) : ''.b)
            [8 + sub.bytesize, 0, 0, index.call(ifname)].pack('SCCl') + sub
          end.join
          body << attr(RTA_MULTIPATH, nh)
        end
        body
      end

      # ---- talking to the kernel ----

      def request(type, flags, body)
        @lock.synchronize do
          seq = send_msg(type, flags | NLM_F_ACK, body)
          collect(seq)
        end
        nil
      end

      # One message, its header in front: [seq, octets].
      def frame(type, flags, body)
        @seq = (@seq + 1) & 0xffff_ffff
        [@seq, [16 + body.bytesize, type, flags | NLM_F_REQUEST, @seq, 0].pack('LSSLL') + body]
      end

      def send_msg(type, flags, body)
        seq, msg = frame(type, flags, body)
        @sock.send(msg, 0, ADDR)
        seq
      rescue SystemCallError => e
        raise Error, e.message
      end

      # Reads replies to +seq+ until the ack, an error or the end of a
      # dump, for +timeout+ seconds at most. A dump is whole only if its
      # NLMSG_DONE carries no error and no part of it is flagged
      # NLM_F_DUMP_INTR: the table changed while it was read, so some
      # routes may be missing (docs.kernel.org, netlink intro, "Dump
      # consistency"). Neither is a table to trust.
      def collect(seq)
        out = []
        intr = false
        deadline = now + @timeout
        loop do
          each_reply(receive(deadline)) do |type, flags, mseq, body|
            next unless mseq == seq
            intr ||= (flags & NLM_F_DUMP_INTR).nonzero?
            case type
            when NLMSG_ERROR
              err = body.unpack1('l')
              raise Error, errno_message(err) unless err.zero?
              return out
            when NLMSG_DONE
              err = body.bytesize >= 4 ? body.unpack1('l') : 0
              raise Error, errno_message(err) unless err.zero?
              raise Uncertain, 'dump interrupted (NLM_F_DUMP_INTR): the table changed while it was read' if intr
              return out
            else
              out << [type, body]
              return out if (flags & NLM_F_MULTI).zero?
            end
          end
        end
      end

      # One datagram from the kernel, waited for until +deadline+. A reply
      # that does not come, and replies the receive buffer dropped
      # (ENOBUFS, netlink(7)), leave the outcome unknown: Fib::Uncertain.
      # The kernel answers a request while sending it, so a reply is
      # usually there already: read first, wait only when it is not. The
      # deadline is checked before every read, so replies to other
      # requests, arriving without end, cannot keep the wait going.
      def receive(deadline)
        loop do
          left = deadline - now
          raise Uncertain, "no reply from the kernel within #{@timeout} s" if left <= 0
          data = @sock.recv_nonblock(RECV, exception: false)
          return data unless data == :wait_readable
          raise Uncertain, "no reply from the kernel within #{@timeout} s" unless @sock.wait_readable(left)
        end
      rescue Errno::ENOBUFS
        raise Uncertain, 'replies lost: the receive buffer overflowed (ENOBUFS)'
      rescue SystemCallError => e
        raise Error, e.message
      end

      def each_reply(data)
        off = 0
        while off + 16 <= data.bytesize
          len, type, flags, mseq, = data.byteslice(off, 16).unpack('LSSLL')
          break if len < 16
          yield type, flags, mseq, data.byteslice(off + 16, len - 16)
          off += len + pad(len)
        end
      end

      def errno_message(err) = SystemCallError.new(nil, -err).message.sub(/ - .*\z/, '')

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # ---- batches ----

      # A label route message for +op+, as the one-by-one path sends it,
      # an ack asked: [type, flags, body].
      def label_frame(op, l)
        case op
        when :add then [RTM_NEWROUTE, NLM_F_CREATE | NLM_F_EXCL | NLM_F_ACK, encode_label(l, hops: true)]
        when :replace then [RTM_NEWROUTE, NLM_F_REPLACE | NLM_F_ACK, encode_label(l, hops: true)]
        when :delete then [RTM_DELROUTE, NLM_F_ACK, encode_label(l, hops: false)]
        else raise ArgumentError, "unknown label op #{op.inspect}"
        end
      end

      # The error an op alone would have raised for +err+.
      def label_error(op, l, err)
        return Error.new("label #{l.label} is in the kernel already") if op == :add && err == -Errno::EEXIST::Errno
        Error.new(errno_message(err))
      end

      # Sends +frames+ ({index => [type, flags, body]}) in datagrams of at
      # most @datagram octets, reading each one's acks before sending the
      # next. Returns {index => error}, 0 for an ack.
      def transmit(frames)
        out = {}
        return out if frames.empty?
        @lock.synchronize do
          pending = {}
          data = ''.b
          flush = lambda do
            next if pending.empty?
            begin
              @sock.send(data, 0, ADDR)
            rescue SystemCallError => e
              raise Uncertain, "a batch's send failed: #{e.message}"
            end
            deadline = now + @timeout
            until pending.empty?
              reply = receive(deadline)
              off = 0
              # An ack or an error is a header and an errno: read in
              # place, thousands of them.
              while off + 20 <= reply.bytesize
                len, type, _, mseq, _, err = reply.unpack('LSSLLl', offset: off)
                break if len < 16
                out[pending.delete(mseq)] = err if type == NLMSG_ERROR && pending.key?(mseq)
                off += (len + 3) & ~3
              end
            end
            data = ''.b
          end
          frames.each do |i, (type, flags, body)|
            len = 16 + body.bytesize
            flush.call if data.bytesize + len > @datagram
            @seq = (@seq + 1) & 0xffff_ffff
            pending[@seq] = i
            data << [len, type, flags | NLM_F_REQUEST, @seq, 0].pack('LSSLL') << body
          end
          flush.call
        end
        out
      end

      # ---- decoding a route ----

      def decode(body, names, protocols)
        family, dst_len, _, _, table, protocol, _, type, = body.unpack('CCCCCCCCL')
        return nil unless family == Socket::AF_INET && protocols.include?(protocol) && type == RTN_UNICAST
        attrs = attrs(body.byteslice(12..))
        table = attrs[RTA_TABLE].unpack1('L') if attrs[RTA_TABLE]
        return nil unless table == @table
        prefix = attrs[RTA_DST] ? attrs[RTA_DST].unpack1('N') : 0
        metric = attrs[RTA_PRIORITY] ? attrs[RTA_PRIORITY].unpack1('L') : 0
        hops = if attrs[RTA_MULTIPATH]
                 multipath(attrs[RTA_MULTIPATH], names)
               else
                 oif = attrs[RTA_OIF]&.unpack1('l')
                 [[names.fetch(oif, "if#{oif}"), attrs[RTA_GATEWAY]&.unpack1('N'), pushed(attrs)]]
               end
        Route.new(prefix, dst_len, hops, metric)
      end

      # The label an IP next hop pushes (RTA_ENCAP's MPLS_IPTUNNEL_DST), a
      # stack of them top first, or nil.
      def pushed(attrs)
        return nil unless attrs[RTA_ENCAP_TYPE]&.unpack1('S') == LWTUNNEL_ENCAP_MPLS && attrs[RTA_ENCAP]
        dst = attrs(attrs[RTA_ENCAP])[MPLS_IPTUNNEL_DST] or return nil
        labels = dst.unpack('N*').map { _1 >> 12 }
        labels.size > 1 ? labels : labels.first
      end

      def decode_label(body, names)
        family, _, _, _, _, protocol, = body.unpack('CCCCCCCCL')
        return nil unless family == AF_MPLS && protocol == @protocol
        attrs = attrs(body.byteslice(12..))
        label = attrs[RTA_DST]&.unpack1('N') or return nil
        hop = lambda do |a, oif|
          via = a[RTA_VIA]
          gw = via && via.unpack1('S') == Socket::AF_INET ? via.byteslice(2, 4).unpack1('N') : nil
          out = a[RTA_NEWDST]&.unpack('N*')&.map { _1 >> 12 }
          [names.fetch(oif, "if#{oif}"), gw, out && (out.size > 1 ? out : out.first)]
        end
        hops = if attrs[RTA_MULTIPATH]
                 out = []
                 data = attrs[RTA_MULTIPATH]
                 off = 0
                 while off + 8 <= data.bytesize
                   len, _, _, oif = data.byteslice(off, 8).unpack('SCCl')
                   break if len < 8
                   out << hop.(attrs(data.byteslice(off + 8, len - 8)), oif)
                   off += len + pad(len)
                 end
                 out
               else
                 [hop.(attrs, attrs[RTA_OIF]&.unpack1('l'))]
               end
        Label.new(label >> 12, hops)
      end

      def attrs(data)
        out = {}
        off = 0
        while off + 4 <= data.bytesize
          len, type = data.byteslice(off, 4).unpack('SS')
          break if len < 4
          out[type & 0x3fff] = data.byteslice(off + 4, len - 4)
          off += len + pad(len)
        end
        out
      end

      def multipath(data, names)
        hops = []
        off = 0
        while off + 8 <= data.bytesize
          len, _, _, ifindex = data.byteslice(off, 8).unpack('SCCl')
          break if len < 8
          sub = attrs(data.byteslice(off + 8, len - 8))
          hops << [names.fetch(ifindex, "if#{ifindex}"), sub[RTA_GATEWAY]&.unpack1('N'), pushed(sub)]
          off += len + pad(len)
        end
        hops
      end

      # Interface name => index, cached: one getifaddrs per route would be
      # two netlink dumps per route.
      def links(fresh: false)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if fresh || @links_map.nil? || now - @links_at > LINKS_TTL
          @links_map = @links_source.call
          @links_at = now
        end
        @links_map
      end

      # Device names only: an address label such as eth1:vip shares its
      # device's index and is not a device.
      def host_links
        Socket.getifaddrs.each_with_object({}) do |ifa, h|
          next if ifa.name.include?(':')
          h[ifa.name] = ifa.ifindex
        end
      end
    end
  end
end
