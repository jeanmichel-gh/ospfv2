# frozen_string_literal: true

require 'time'
require_relative 'graph'
require_relative '../extended'

module OSPFv2
  module Core
    class TiLfa
      # Holding a repair after SPF, so a neighbor that converges later than
      # us does not send the traffic back (docs/design/ti-lfa-hold.md, Part
      # A; RFC 5286 section 4.1, RFC 8333).
      #
      # Correlation compares two databases by routing content and tells
      # whether what changed is one local failure. Hold is one hold: the
      # routes it keeps on their repair, until when, and what ends it.
      module Correlation
        # A router-LSA's bits that SPF reads: B, E, V and Nt (RFC 2328
        # A.4.2; RFC 3101 section 3.1 and Appendix B, Nt left of W).
        BITS = 0x01 | 0x02 | 0x04 | 0x10

        # One change by routing content. +kind+: :link_removed and
        # :link_added (a router-LSA's link, +item+ [type, id, data,
        # metric]), :bits, :attached_removed and :attached_added (a
        # network-LSA's router, +item+ its ID), :mask, :lsa_removed,
        # :lsa_added and :lsa_changed (+item+ the LSA, the one removed for
        # :lsa_removed). +key+: the LSA's key, +area+ its area (nil for AS
        # scope), +advr+ its originator.
        Change = Struct.new(:kind, :area, :key, :advr, :item)

        # The live LSAs of each area and of the AS, by key: what an SPF run
        # reads. The LSAs themselves, by reference: they are immutable.
        def self.snapshot(instance)
          out = instance.areas.to_h { |id, a| [id, a.lsdb.live.to_h { [_1.key, _1] }] }
          out[:as] = instance.as_lsdb.live.to_h { [_1.key, _1] }
          out
        end

        # Every change from +before+ to +now+, two snapshots.
        def self.changes(before, now)
          (before.keys | now.keys).flat_map do |scope|
            b = before[scope] || {}
            n = now[scope] || {}
            area = scope == :as ? nil : scope
            (b.keys | n.keys).flat_map { |key| between(area, key, b[key], n[key]) }
          end
        end

        # The changes from one LSA instance to another, by routing content:
        # nil for absent. A refresh, a new sequence number or checksum, or
        # an age, is none ("When": routing content, not instances).
        def self.between(area, key, old, new)
          old = nil if old&.max_age?
          new = nil if new&.max_age?
          return [] if old.nil? && new.nil?

          lsa = new || old
          make = ->(kind, item = nil) { Change.new(kind, area, key, lsa.advr, item) }
          return [make.(:lsa_added, new)] if old.nil?
          return [make.(:lsa_removed, old)] if new.nil?

          case lsa.type
          when 1 then router_changes(old, new, make)
          when 2 then network_changes(old, new, make)
          else old.options == new.options && old.body == new.body ? [] : [make.(:lsa_changed, new)]
          end
        end

        def self.router_changes(old, new, make)
          of, ol = old.router_body
          nf, nl = new.router_body
          a = ol.map { [_1.type, _1.id, _1.data, _1.metric] }
          b = nl.map { [_1.type, _1.id, _1.data, _1.metric] }
          out = (of & BITS) == (nf & BITS) ? [] : [make.(:bits)]
          out + minus(a, b).map { make.(:link_removed, _1) } + minus(b, a).map { make.(:link_added, _1) }
        rescue Lsa::Error
          [make.(:lsa_changed, new)]
        end

        def self.network_changes(old, new, make)
          om, oa = old.network_body
          nm, na = new.network_body
          out = om == nm ? [] : [make.(:mask)]
          out + (oa - na).map { make.(:attached_removed, _1) } + (na - oa).map { make.(:attached_added, _1) }
        rescue Lsa::Error
          [make.(:lsa_changed, new)]
        end

        # +a+ less +b+, as multisets: parallel links are listed once each.
        def self.minus(a, b)
          left = b.tally
          a.reject { |x| left[x].to_i.positive? && (left[x] -= 1) }
        end

        # The link an extended link LSA describes, [type, id, data], or nil.
        def self.extended_link(lsa)
          return nil unless lsa.type == 10 && (lsa.ls_id >> 24) == ExtendedLink::OPAQUE_TYPE

          t = ExtendedLink::Body.new(lsa.body).links.first
          t && [t.link_type, t.link_id, t.link_data]
        rescue StandardError
          nil
        end

        # Whether +change+ removes a link at +me+ and nothing else
        # ("How the hold ends": the fallbacks' proof holds while every
        # change does). Our own links; a neighbor's link to us; us on a
        # network; the extended link LSAs of those links; a stub on one of
        # +subnets+, the subnets of our interfaces, [network, mask].
        def self.removal_at?(change, me, subnets)
          case change.kind
          when :link_removed
            type, id, data, = change.item
            change.advr == me || (type == 1 && id == me) ||
              (type == 3 && subnets.any? { |net, mask| id == net && data == mask })
          when :attached_removed then change.item == me
          when :lsa_removed
            type, id, = extended_link(change.item)
            type && (change.advr == me || (type == 1 && id == me))
          else false
          end
        end
      end

      # One local failure, as "When" defines it: one or more adjacencies,
      # all on one interface, or under node protection all to one neighbor.
      # Each adjacency: { interface:, address: (ours), network:, mask:,
      # neighbor: (its router ID), gateway: (its address), dr: (the DR's
      # address on a broadcast network, or nil) }.
      Failure = Struct.new(:me, :adjacencies, :mode) do
        def neighbors = adjacencies.map { _1[:neighbor] }.uniq

        def node? = mode == :node

        # Whether +change+ is part of this failure, and nothing more:
        # "The single failure", per link within each LSA.
        def covers?(change)
          case change.kind
          when :link_removed then link_removed?(change.advr, change.item)
          when :attached_removed
            change.key[0] == 2 && dr?(change.key[1]) && (change.item == me || neighbors.include?(change.item))
          when :lsa_removed then lsa_removed?(change)
          else false
          end
        end

        private

        def dr?(address) = adjacencies.any? { _1[:dr] && _1[:dr] == address }

        # Ours: the failed link (to the neighbor, its stub, or the
        # network). The neighbor's: its link to us, its stub on the
        # failed subnet, or the network.
        def link_removed?(advr, link)
          type, id, data, = link
          if advr == me
            adjacencies.any? do |a|
              (type == 1 && id == a[:neighbor] && (node? || data == a[:address])) ||
                (type == 3 && id == a[:network] && data == a[:mask]) ||
                (type == 2 && a[:dr] && data == a[:address])
            end
          elsif neighbors.include?(advr)
            adjacencies.any? do |a|
              next false unless a[:neighbor] == advr

              (type == 1 && id == me && (node? || data == a[:gateway])) ||
                (type == 3 && id == a[:network] && data == a[:mask]) ||
                (type == 2 && a[:dr] && id == a[:dr])
            end
          else
            false
          end
        end

        # The network-LSA of a failed network, the extended link LSAs of
        # the removed links, and under node protection the neighbor's
        # router-LSA.
        def lsa_removed?(change)
          lsa = change.item
          return false unless change.advr == me || neighbors.include?(change.advr)

          case lsa.type
          when 1 then node? && neighbors.include?(lsa.advr)
          when 2 then dr?(lsa.ls_id)
          else
            type, id, data = Correlation.extended_link(lsa) || (return false)
            other = change.advr == me ? neighbors : [me]
            (type == 1 && other.include?(id)) || (type == 2 && dr?(id)) ||
              (type == 3 && adjacencies.any? { id == _1[:network] && data == _1[:mask] })
          end
        end
      end

      # A hold: the routes kept on their repair after the SPF run that
      # started it, until +until+ (the loop clock; +until_wall+ the wall
      # clock), and what may replace a
      # repair that fails ("How the hold ends").
      #
      # +routes+: "p/len" => the Backup taken; +flex+: [N, "p/len"] =>
      # the Backup. +fallbacks+: the same keys => the next hops that are
      # safe fallbacks, each Spf::NextHop: the ones the route had before
      # the failure and still has, and the staged primary's that passed
      # the loop-free check. +snapshot+: the database that SPF run read.
      # +proof+: true while every change since that run removes links at
      # us, which keeps the fallbacks' proof. +state+: :holding, or :ended
      # once something other than the delay ended it, until the next SPF
      # run; +reason+ why.
      class Hold
        attr_reader :delay, :until, :until_wall, :failure, :routes, :flex, :fallbacks, :snapshot, :state, :reason
        attr_accessor :timer, :proof

        # +delay+ in seconds; +now+ the loop clock's, +started+ the wall
        # clock's.
        def initialize(delay:, now:, started:, failure:, routes:, flex:, fallbacks:, snapshot:)
          @delay = delay
          @until = now + delay
          @until_wall = started + delay
          @failure = failure
          @routes = routes
          @flex = flex
          @fallbacks = fallbacks
          @snapshot = snapshot
          @state = :holding
          @reason = nil
          @proof = true
          @timer = nil
        end

        def holding? = @state == :holding

        def end!(reason)
          @state = :ended
          @reason = reason
          @timer&.cancel
        end

        # Held routes per algorithm, { 0 => n, N => m }.
        def counts = self.class.counts(@routes, @flex)

        def self.counts(routes, flex)
          out = {}
          out[0] = routes.size unless routes.empty?
          flex.each_key { |n, _| out[n] = out.fetch(n, 0) + 1 }
          out
        end

        # Lets go of the held routes whose Backup the block does not keep,
        # and returns their counts per algorithm. The delay ran out: those
        # go to their staged primaries, the kept ones wait for SPF.
        def release(&keep)
          routes = @routes.reject { |_, b| keep.call(b) }
          flex = @flex.reject { |_, b| keep.call(b) }
          @routes = @routes.slice(*(@routes.keys - routes.keys))
          @flex = @flex.slice(*(@flex.keys - flex.keys))
          self.class.counts(routes, flex)
        end

        # Whether the repair +b+ of a held route goes out +ifname+ to
        # +gateway+.
        def repair_through?(ifname, gateway)
          (@routes.values + @flex.values).any? { _1.interface == ifname && _1.gateway == gateway }
        end
      end

      # Whether each of +hops+' first hops was loop-free for +dest+ before
      # the failure: RFC 5286 Inequality 1 (section 1, used in 3.1),
      # Distance_opt(N, D) < Distance_opt(N, S) + Distance_opt(S, D), on
      # +graph+, the previous SPF's database. +hops+ as [Spf::NextHop,
      # router ID of N]; +dest+ a graph node. Returns those that pass.
      def self.loop_free(graph, me, dest, hops)
        from_s = graph.tree(me)
        s_d = from_s.dist[dest] or return []

        hops.select do |_, n|
          node = [:router, n]
          t = graph.tree(node)
          n_d = t.dist[dest]
          n_s = t.dist[me]
          n_d && n_s && n_d < n_s + s_d
        end
      end
    end
  end
end
