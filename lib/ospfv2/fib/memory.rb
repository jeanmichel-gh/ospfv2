# frozen_string_literal: true

module OSPFv2
  module Fib
    # A kernel table in a Hash, for tests and for running without touching
    # the host. Records every call. +fail+ makes chosen routes fail;
    # +foreign+ holds routes of other protocols, which add refuses to
    # overwrite as the kernel does:
    #
    #   m = Fib::Memory.new
    #   m.fail[[prefix, len]] = 'Network is unreachable'
    #   m.foreign << [prefix, len, metric]
    #
    # Label routes take batches, as Fib::Netlink's (label_batch), each op
    # recorded as its own call. Faults for them:
    #
    #   m.fail_labels[16004] = 'No such device'  # that label route refused
    #   m.uncertain = 1   # the next batch applies its first half, then
    #                     # raises Fib::Uncertain
    #   m.unreadable = 1  # the next dump_labels raises Fib::Uncertain
    class Memory
      attr_reader :table, :calls, :fail, :foreign, :labels, :fail_labels, :batches, :dumps
      attr_accessor :uncertain, :unreadable

      def initialize
        @table = {}
        @labels = {}
        @calls = []
        @fail = {}
        @foreign = []
        @fail_labels = {}
        @batches = [] # each batch's size
        @dumps = 0    # dump_labels calls
        @uncertain = 0
        @unreadable = 0
      end

      def add(route)
        @calls << [:add, route.to_s]
        check(route)
        if @table.key?(route.kernel_key) || @foreign.include?(route.kernel_key)
          raise Error, "another route to #{route.dest_s} with metric #{route.metric} is in the kernel"
        end
        @table[route.kernel_key] = route
      end

      def replace(route)
        @calls << [:replace, route.to_s]
        check(route)
        raise Error, "another route to #{route.dest_s} with metric #{route.metric} is in the kernel" if @foreign.include?(route.kernel_key) && !@table.key?(route.kernel_key)
        @table[route.kernel_key] = route
      end

      def delete(route)
        @calls << [:delete, route.to_s]
        check(route)
        @table.delete(route.kernel_key)
      end

      def dump = @table.values

      def add_label(l)
        @calls << [:add_label, l.to_s]
        raise Error, "label #{l.label} is in the kernel" if @labels.key?(l.label)
        raise Error, @fail_labels[l.label] if @fail_labels.key?(l.label)
        @labels[l.label] = l
      end

      def replace_label(l)
        @calls << [:replace_label, l.to_s]
        raise Error, @fail_labels[l.label] if @fail_labels.key?(l.label)
        @labels[l.label] = l
      end

      def delete_label(l)
        @calls << [:delete_label, l.to_s]
        @labels.delete(l.label)
      end

      def dump_labels
        @dumps += 1
        if @unreadable.positive?
          @unreadable -= 1
          raise Uncertain, 'no reply from the kernel within 1.0 s'
        end
        @labels.values
      end

      def label_batch(ops)
        @batches << ops.size
        stop = @uncertain.positive? ? ops.size / 2 : ops.size
        results = ops.first(stop).map do |op, l|
          public_send(:"#{op}_label", l)
          nil
        rescue Error => e
          e
        end
        return results if stop == ops.size
        @uncertain -= 1
        raise Uncertain, 'no reply from the kernel within 1.0 s'
      end

      def close; end

      private

      def check(route)
        why = @fail[route.key] or return
        raise Error, why
      end
    end
  end
end
