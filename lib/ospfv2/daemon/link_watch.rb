# frozen_string_literal: true

require 'socket'

module OSPFv2
  class Daemon
    # The kernel's word that a link changed, from a netlink socket in the
    # RTNLGRP_LINK group, read on a thread of its own. Each read that holds
    # an RTM_NEWLINK or RTM_DELLINK calls the block once; what changed is
    # read again from System#links, so the message is not decoded.
    #
    #   watch = LinkWatch.new { loop.post { daemon.recheck } }.start
    #   watch.stop
    #
    # A lost carrier then takes its interface down at once (RFC 2328
    # section 9.2, InterfaceDown), not at the next 5 s poll, and not after
    # the dead interval (docs/design/ti-lfa.md, step 2c).
    class LinkWatch
      AF_NETLINK = 16
      NETLINK_ROUTE = 0
      RTMGRP_LINK = 1 # 1 << (RTNLGRP_LINK - 1), RTNLGRP_LINK = 1
      RTM_NEWLINK = 16
      RTM_DELLINK = 17
      RECV = 65_536
      WAIT = 0.25 # seconds between looks at the stop flag

      def initialize(&on_change)
        @on_change = on_change
        @stop = false
        @thread = nil
      end

      def start
        @sock = Socket.new(AF_NETLINK, Socket::SOCK_RAW, NETLINK_ROUTE)
        @sock.bind([AF_NETLINK, 0, 0, RTMGRP_LINK].pack('SSLL'))
        @thread = Thread.new do
          Thread.current.name = 'ospfd-links'
          Thread.current.report_on_exception = true
          run
        end
        self
      end

      def running? = @thread&.alive? || false

      def stop
        @stop = true
        @thread&.join(2)
        @thread = nil
        @sock&.close
        @sock = nil
        self
      end

      # Whether +data+, one read from the socket, says a link changed.
      def self.link_changed?(data)
        off = 0
        while off + 16 <= data.bytesize
          len, type = data.byteslice(off, 6).unpack('LS')
          return false if len < 16
          return true if [RTM_NEWLINK, RTM_DELLINK].include?(type)
          off += (len + 3) & ~3
        end
        false
      end

      private

      def run
        until @stop
          next unless @sock.wait_readable(WAIT)

          begin
            data = @sock.recv(RECV)
          rescue Errno::ENOBUFS
            # The kernel dropped messages: what changed is unknown, so look.
            @on_change.call
            next
          end
          @on_change.call if self.class.link_changed?(data)
        end
      rescue IOError, SystemCallError
        nil # closed by stop
      end
    end
  end
end
