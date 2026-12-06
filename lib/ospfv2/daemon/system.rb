# frozen_string_literal: true

require 'socket'

module OSPFv2
  class Daemon
    # The host's interfaces, their IPv4 addresses and MTUs, from
    # getifaddrs and /sys/class/net. Tests swap in a Hash-backed fake.
    class System
      # +up+ is IFF_UP, set by an administrator. +running+ is IFF_RUNNING,
      # which the kernel clears when the link loses carrier: a veth whose
      # far end goes down keeps IFF_UP and loses IFF_RUNNING only.
      Link = Struct.new(:name, :address, :up, :running, :others, :mtu, keyword_init: true)

      SYS_NET = '/sys/class/net'

      # { "eth1" => Link(address: "10.0.12.1/24", up: true, others: [...], mtu: 1500) }
      # +address+ is the first IPv4 address outside 127/8 (127.0.0.1 only
      # when there is nothing else); +others+ holds the rest. +mtu+ is nil
      # where the kernel does not say.
      def links
        found = Hash.new { |h, k| h[k] = { addrs: [], up: false, running: false } }
        Socket.getifaddrs.each do |ifa|
          entry = found[ifa.name]
          entry[:up] ||= (ifa.flags & Socket::IFF_UP) != 0
          entry[:running] ||= (ifa.flags & Socket::IFF_RUNNING) != 0
          next unless ifa.addr&.ipv4? && ifa.netmask
          len = ifa.netmask.ip_address.split('.').sum { |o| o.to_i.to_s(2).count('1') }
          entry[:addrs] << "#{ifa.addr.ip_address}/#{len}"
        end
        found.to_h do |name, e|
          addrs = e[:addrs].partition { |a| !a.start_with?('127.') }.flatten
          [name, Link.new(name: name, address: addrs.first, up: e[:up], running: e[:running], others: addrs.drop(1),
                          mtu: mtu(name))]
        end
      end

      # Calls +on_change+, on a thread of its own, each time the kernel says
      # a link changed (RTM_NEWLINK or RTM_DELLINK, group RTNLGRP_LINK): a
      # lost carrier is known at once, not at the next poll. Returns the
      # LinkWatch, to stop.
      def watch_links(&on_change)
        require_relative 'link_watch'
        LinkWatch.new(&on_change).start
      end

      def mtu(name)
        return nil if name.include?('/')
        Integer(File.read(File.join(SYS_NET, name, 'mtu')).strip)
      rescue SystemCallError, ArgumentError
        nil
      end

      PROC_MPLS = '/proc/sys/net/mpls'

      # Makes the host take label routes for +interfaces+, as isisd's
      # Router::Host#mpls does: MPLS input on each (net.mpls.conf.IF.input),
      # and a check that net.mpls.platform_labels is past +highest+.
      # Returns nil when it can, else why not. The mpls_router module and
      # the size of the label table are the host's to set.
      def mpls(interfaces, highest:, proc_mpls: PROC_MPLS)
        table = File.join(proc_mpls, 'platform_labels')
        return "#{table} is missing: is the mpls_router module loaded?" unless File.exist?(table)
        size = Integer(File.read(table).strip)
        return "net.mpls.platform_labels is #{size}, and labels go up to #{highest}" if size <= highest
        interfaces.each do |name|
          path = File.join(proc_mpls, 'conf', name, 'input')
          File.write(path, "1\n") if File.exist?(path)
        end
        nil
      rescue SystemCallError, ArgumentError => e
        "the MPLS settings cannot be written: #{e.message}"
      end

      PROC_NET = '/proc/sys/net'

      # Makes the host take TI-LFA's backup routes when a link loses
      # carrier, as isisd's Router::Host#ti_lfa: ignore_routes_with_linkdown
      # on all, default and each of +interfaces+, so the kernel passes over
      # a route whose link is down and takes the backup at a worse metric,
      # with no daemon in the way. IPv4 only: ospfd has no IPv6 routes.
      # Returns nil, or why not. Left set when TI-LFA is turned off: with no
      # backup route it changes nothing.
      def ti_lfa(interfaces, proc_net: PROC_NET)
        (%w[all default] + interfaces).each do |name|
          path = File.join(proc_net, 'ipv4', 'conf', name, 'ignore_routes_with_linkdown')
          next unless File.exist?(path)
          File.write(path, "1\n")
        end
        nil
      rescue SystemCallError => e
        "net.ipv4.conf.*.ignore_routes_with_linkdown cannot be written: #{e.message}"
      end

      STATIC_PROTOCOLS = [3, 4].freeze # RTPROT_BOOT (ip route add), RTPROT_STATIC

      # Static routes in the main table, as [prefix, prefix_len] Integers;
      # nil when the kernel cannot be read.
      def static_routes
        require_relative '../fib/netlink'
        nl = Fib::Netlink.new
        begin
          nl.dump(protocols: STATIC_PROTOCOLS).map { |r| [r.prefix, r.prefix_len] }
        ensure
          nl.close
        end
      rescue StandardError
        nil
      end
    end

    # A fixed set of links, for tests and the offline demo.
    class FakeSystem
      attr_accessor :statics

      def initialize(links = {})
        @links = links
        @statics = []
      end

      def static_routes = @statics.dup

      # set('eth1', '10.0.0.1/24'), set('eth1', nil) to remove the address
      def set(name, address, up: true, running: up, mtu: nil)
        @links[name] = System::Link.new(name: name, address: address, up: up, running: running, others: [], mtu: mtu)
      end

      # Carrier lost or back on +name+, and the kernel's word of it, as
      # System#watch_links gives it.
      def carrier(name, running)
        @links[name] = @links.fetch(name).dup.tap { _1.running = running }
        changed
      end

      # Holds the block, called by #changed. No thread.
      def watch_links(&on_change)
        @on_change = on_change
        Watch.new(self)
      end

      def changed = @on_change&.call

      def watching? = !@on_change.nil?

      def unwatch = @on_change = nil

      Watch = Struct.new(:system) do
        def stop = system.unwatch
      end

      def remove(name) = @links.delete(name)

      # What mpls answers: nil (it can), or why not. +mpls_calls+ records
      # what was asked.
      attr_accessor :mpls_answer
      attr_reader :mpls_calls

      def mpls(interfaces, highest:)
        (@mpls_calls ||= []) << [interfaces, highest]
        @mpls_answer
      end

      # What ti_lfa answers: nil (the sysctls are set), or why not.
      attr_accessor :ti_lfa_answer
      attr_reader :ti_lfa_calls

      def ti_lfa(interfaces)
        (@ti_lfa_calls ||= []) << interfaces
        @ti_lfa_answer
      end

      def links = @links.dup
    end
  end
end
