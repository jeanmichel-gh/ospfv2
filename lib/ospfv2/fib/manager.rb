# frozen_string_literal: true

module OSPFv2
  module Fib
    # Keeps the kernel's OSPF routes in line with the router's table.
    # Runs on the event loop.
    #
    #   fib = Fib::Manager.new(loop: loop, backend: Fib::Netlink.new)
    #   fib.attach(instance)    # installs and follows instance.routes
    #   fib.detach              # withdraws everything
    #
    # What goes in: every route whose next hops all name a gateway. A
    # network we sit on is the kernel's connected route already, so a route
    # with a direct hop stays out.
    #
    # Order: adds and changes first (each a replace, so traffic never sees
    # a hole), deletes last.
    #
    # Startup: routes of ours already in the kernel (a restart) are kept
    # until the router has converged (+settled+ says the host side is
    # ready too), or +hold+ seconds at most, then the ones OSPF no longer
    # wants go. A database exchange still running at that point extends
    # the hold, up to twice +hold+. A route the kernel refuses is retried
    # every +retry+ seconds. Every +reconcile+ seconds the kernel is read
    # back and any drift repaired, with a log line per repair.
    #
    # SR-MPLS (docs/design/sr-ospf.md, step 4): with the router's label
    # table (Instance#sr_labels), each IP next hop pushes its out-label,
    # and each in-label is a label route, kept in line the same way: added
    # and changed first, deleted last, held through the start, repaired
    # on reconcile. +labels+ false (the host takes no label routes) leaves
    # both out: IP routes only.
    #
    # TI-LFA (docs/design/ti-lfa.md, "The data plane"): with +backups_on+,
    # each route's backup (Instance#ti_lfa_backups) is a second route to
    # the prefix at the metric plus BACKUP_OFFSET, one next hop pushing
    # its labels. With ignore_routes_with_linkdown set, a link that loses
    # carrier makes the kernel pass over the route through it and take the
    # backup, with no daemon. A backup that pushes labels needs +labels_on+.
    # Off by default: the daemon turns it on once the host's sysctls are set.
    #
    # Label routes in batches (docs/design/ti-lfa-hold.md, step 9c): with a
    # backend that has label_batch, the label changes of one sync go as one
    # batch, and the deletes as another, each label installed or failed on
    # its own reply. A batch whose outcome is not all known (Fib::Uncertain)
    # makes the manager read the label table back and sync against it. If
    # that read-back does not finish either, every wanted label route is
    # sent again as a replace, no label route is deleted, and the read-back
    # is tried again every +retry+ seconds until one finishes.
    class Manager
      DEFAULTS = { metric: 20, hold: 60, retry: 5, reconcile: 60 }.freeze
      EXCHANGING = %i[exstart exchange loading].freeze
      BACKUP_OFFSET = 100 # isisd's: a backup this far past its route's metric

      # One row of #status. +backup+: at the backup metric.
      Entry = Struct.new(:key, :want, :have, :state, :error, :backup, keyword_init: true)

      attr_reader :backend, :metric, :failed, :repairs, :last_reconcile

      # Its timers by name, for show timers.
      def timers = { fib_hold: @hold_timer, fib_hold_check: @hold_check, fib_retry: @retry_timer, fib_reconcile: @reconcile_timer }.compact

      # settled: ->() { true when nothing configured is still waiting to start }
      def initialize(loop:, backend:, logger: nil, settled: -> { true }, **opts)
        o = DEFAULTS.merge(opts)
        @settled = settled
        @loop = loop
        @backend = backend
        @logger = logger
        @metric = o[:metric]
        @hold_for = o[:hold]
        @retry_every = o[:retry]
        @reconcile_every = o[:reconcile]
        @installed = {}   # kernel_key => Route, what we believe the kernel holds
        @labels_on = true
        @backups_on = false
        @installed_labels = {} # label => Label, what we believe the kernel holds
        @want_labels = {}
        @failed = {}      # kernel_key => message, routes the kernel refused
        @want = {}
        @instance = nil
        @holding = false
        @labels_uncertain = false # a batch's outcome unknown, no read-back since
        @repairs = 0
        @last_reconcile = nil
      end

      # Starts following +instance+. Reads what the kernel holds first.
      def attach(instance)
        detach if @instance
        @instance = instance
        @detached = false
        @installed = read_kernel || {}
        @installed_labels = read_labels || {}
        unless @installed.empty? && @installed_labels.empty?
          @holding = true
          @hold_until = @loop.now + 2 * @hold_for
          log(:info, "kernel holds #{@installed.size} OSPF routes and #{@installed_labels.size} label routes from before; " \
                     'keeping them until converged')
          @hold_timer = @loop.after(@hold_for, :fib_hold) { hold_time_up }
          @hold_check = @loop.every(1, :fib_hold_check) { end_hold('converged') if converged? }
        end
        @listener = ->(_diff) { sync }
        instance.on_route_change(&@listener)
        @retry_timer = @loop.timer(@retry_every, :fib_retry) { sync }
        @reconcile_timer = @loop.every(@reconcile_every, :fib_reconcile) { reconcile }
        sync
        self
      end

      # Withdraws every route we installed and stops following the router.
      def detach(withdraw: true)
        [@hold_timer, @hold_check, @retry_timer, @reconcile_timer].each { |t| t&.cancel }
        @instance&.off_route_change(@listener)
        @instance = nil
        @detached = true
        @holding = false
        @want = {}
        @want_labels = {}
        if withdraw
          sync(force: true)
          unless @installed.empty?
            log(:warn, "FIB: #{@installed.size} routes could not be withdrawn and stay in the kernel")
          end
        end
        self
      end

      # New metric: routes are re-added at it and the old ones removed.
      def metric=(value)
        return if value == @metric
        @metric = value
        sync
      end

      def holding? = @holding

      # Whether a label batch's outcome is still unknown: no read-back of
      # the label table has finished since.
      def labels_uncertain? = @labels_uncertain

      # Whether label routes and pushes go in: false when the host cannot
      # take them (Daemon: net.mpls.platform_labels, the mpls_router module).
      attr_reader :labels_on

      def labels_on=(on)
        return if on == @labels_on
        @labels_on = on
        sync
      end

      # Whether TI-LFA's backups go in (Daemon: System#ti_lfa set the sysctls).
      attr_reader :backups_on

      def backups_on=(on)
        return if on == @backups_on
        @backups_on = on
        sync
      end

      def backup_metric = @metric + BACKUP_OFFSET

      # Every label route we want or the kernel holds, as #status does routes.
      def label_status
        keys = (@want_labels.keys | @installed_labels.keys).sort
        keys.map do |k|
          want = @want_labels[k]
          got = @installed_labels[k]
          state = if @failed[[:label, k]] then :failed
                  elsif want && got == want then :installed
                  elsif want && got then :different
                  elsif want then :missing
                  elsif @holding then :held
                  else :extra
                  end
          Entry.new(key: k, want: want, have: got, state: state, error: @failed[[:label, k]])
        end
      end

      # Brings the kernel to the wanted state. Changes first, deletes last.
      def sync(force: false)
        @want = wanted unless force
        @want_labels = wanted_labels unless force
        read_labels_back if @labels_uncertain
        change_labels
        @want.each_value do |r|
          have = @installed[r.kernel_key]
          next if have == r
          # Only a route known to be ours is replaced: a new one must not
          # overwrite another protocol's route to the same prefix.
          apply(r) { have ? @backend.replace(r) : @backend.add(r) }
        end
        @installed.values.each do |r|
          next if @want.key?(r.kernel_key) || (@holding && !force)
          apply(r, delete: true) { @backend.delete(r) }
        end
        delete_labels(force)
        @failed.select! do |k, _|
          k.is_a?(Array) && k[0] == :label ? @want_labels.key?(k[1]) || @installed_labels.key?(k[1]) : @want.key?(k) || @installed.key?(k)
        end
        if (@failed.empty? && !@labels_uncertain) || @detached
          @retry_timer&.cancel
        elsif @retry_timer && !@retry_timer.active?
          @retry_timer.restart
        end
      end

      # Reads the kernel back and repairs what differs from what we put
      # there: a route someone deleted, changed or added under our id.
      def reconcile
        kernel = read_kernel or return
        @last_reconcile = @loop.clock.wall
        (kernel.keys | @installed.keys).each do |k|
          next if kernel[k] == @installed[k]
          why = if kernel[k].nil? then 'missing from the kernel'
                elsif @installed[k].nil? then 'in the kernel, not ours to keep'
                else 'changed in the kernel'
                end
          @repairs += 1
          log(:warn, "FIB repair: #{(kernel[k] || @installed[k]).dest_s} #{why}")
        end
        @installed = kernel
        if (labels = read_labels)
          (labels.keys | @installed_labels.keys).each do |k|
            next if labels[k] == @installed_labels[k]
            @repairs += 1
            log(:warn, "FIB repair: label #{k} #{labels[k] ? 'changed in, or not ours to keep in,' : 'missing from'} the kernel")
          end
          @installed_labels = labels
          @labels_uncertain = false
        end
        sync
      end

      # Every route we want or the kernel holds, compared. With +fresh+,
      # the kernel is read now rather than trusted from memory.
      def status(fresh: false)
        have = fresh ? (read_kernel || @installed) : @installed
        keys = (@want.keys | have.keys).sort
        keys.map do |k|
          want = @want[k]
          got = have[k]
          state = if @failed[k] then :failed
                  elsif want && got == want then :installed
                  elsif want && got then :different
                  elsif want then :missing
                  elsif @holding then :held
                  else :extra
                  end
          Entry.new(key: k, want: want, have: got, state: state, error: @failed[k], backup: k[2] == backup_metric)
        end
      end

      private

      def wanted
        return {} unless @instance
        sr = @labels_on && @instance.respond_to?(:sr_labels) ? @instance.sr_labels : nil
        ti = @instance.respond_to?(:ti_lfa_backups) ? @instance.ti_lfa_backups : nil
        backups = @backups_on ? ti&.routes : nil
        out = {}
        # A held route whose repair failed with no safe fallback is out of
        # the kernel until SPF runs (docs/design/ti-lfa-hold.md, "How the
        # hold ends", check 4).
        withdrawn = ti.respond_to?(:withdrawn_routes) ? ti.withdrawn_routes : []
        @instance.routes.each_value do |r|
          next if r.next_hops.empty? || r.next_hops.any? { |h| h.gateway.nil? }
          next if withdrawn.include?(r.dest_s)
          hops = (ti&.surviving&.[](r.dest_s) || r.next_hops).map do |h|
            label = sr&.out_label(r.dest_s, h)
            [h.interface, h.gateway, label == IMPLICIT_NULL ? nil : label]
          end
          # A failure TI-LFA repairs: the route takes its backup's next hop
          # and labels now, at its own metric, until SPF moves it
          # (docs/design/ti-lfa-repair-on-detection.md).
          rep = ti&.repairs&.[](r.dest_s)
          hops = [[rep.interface, rep.gateway, rep.labels]] if rep && (rep.labels.empty? || sr)
          f = Route.new(r.prefix, r.prefix_len, hops, @metric)
          out[f.kernel_key] = f
          # A Backup has a next hop; Ecmp and Unprotected have none.
          b = backups&.[](r.dest_s)
          next unless b.respond_to?(:gateway) && (b.labels.empty? || sr)
          g = Route.new(r.prefix, r.prefix_len, [[b.interface, b.gateway, b.labels]], backup_metric)
          out[g.kernel_key] = g
        end
        out
      end

      # The label routes the router's label table asks for: a swap or a
      # pop toward each next hop (implicit null pops), and a pop with no
      # next hop looked up again through lo.
      def wanted_labels
        return {} unless @instance && @labels_on && @instance.respond_to?(:sr_labels) && (t = @instance.sr_labels)
        ti = @instance.respond_to?(:ti_lfa_backups) ? @instance.ti_lfa_backups : nil
        # A flexible algorithm's label route a dropped repair left is
        # withdrawn until SPF moves it (docs/design/ti-lfa-flex-algo.md,
        # rule 5).
        withdrawn = ti.respond_to?(:withdrawn) ? ti.withdrawn : []
        t.entries.values.reject { withdrawn.include?(_1.label) }.to_h do |e|
          hops = e.next_hops.map do |h|
            gw = h[:address] && Core::Addr.to_i(h[:address])
            [h[:interface], gw, h[:out_label] == IMPLICIT_NULL ? nil : h[:out_label]]
          end
          if (live = e.kind == :prefix_sid && (e.algorithm.zero? ? ti&.surviving&.[](e.fec) : ti&.label_surviving&.[](e.label)))
            keep = live.map { [_1.interface, _1.gateway] }
            kept = hops.select { |i, g, _| keep.include?([i, g]) }
            hops = kept unless kept.empty?
          end
          hops = [ti.label_repairs[e.label]] if ti&.label_repairs&.key?(e.label)
          hops = [['lo', nil, nil]] if hops.empty?
          [e.label, Label.new(e.label, hops)]
        end.merge((ti&.label_repairs || {}).to_h { |label, hop| [label, Label.new(label, [hop])] }) { |_, mine, _| mine }
      end

      # Label routes added and changed. A batch left uncertain is read
      # back, and what is still wanted sent again, once.
      def change_labels(again: true)
        ops = @want_labels.values.filter_map do |l|
          have = @installed_labels[l.label]
          [have ? :replace : :add, l] unless have == l
        end
        return if apply_labels(ops) || !again
        read_labels_back
        change_labels(again: false) unless @labels_uncertain
      end

      # Label routes no longer wanted, deleted last. None while the kernel's
      # label table is uncertain: a label route we are not sure we put
      # there is not ours to delete.
      def delete_labels(force, again: true)
        return if @labels_uncertain || (@holding && !force)
        ops = @installed_labels.values.reject { @want_labels.key?(_1.label) }.map { [:delete, _1] }
        return if apply_labels(ops) || !again
        read_labels_back
        delete_labels(force, again: false)
      end

      # +ops+ ([op, Label]) in one batch when the backend takes batches,
      # else one by one. False when a batch's outcome is not all known.
      def apply_labels(ops)
        return true if ops.empty?
        unless @backend.respond_to?(:label_batch)
          ops.each { |op, l| apply_label(l, delete: op == :delete) { @backend.public_send(:"#{op}_label", l) } }
          return true
        end
        @backend.label_batch(ops).each_with_index { |err, i| label_done(*ops[i], err) }
        true
      rescue Uncertain => e
        log(:warn, "FIB: a batch of #{ops.size} label route changes is uncertain (#{e.message}), reading the label table back")
        @labels_uncertain = true
        false
      end

      # After an uncertain batch: what the kernel holds replaces what we
      # believed. A read-back that does not finish leaves us uncertain:
      # every wanted label route is sent again as a replace (one already
      # right is not changed), and the retry timer reads back again.
      def read_labels_back
        if (labels = read_labels)
          @installed_labels = labels
          if @labels_uncertain
            @labels_uncertain = false
            log(:info, "FIB: label table read back, #{labels.size} label routes in the kernel")
          end
          return
        end
        @labels_uncertain = true
        log(:warn, "FIB: label table not read back; replacing all #{@want_labels.size} wanted label routes, " \
                   'deleting none until a read-back finishes')
        apply_labels(@want_labels.values.map { [:replace, _1] })
      end

      def apply_label(l, delete: false)
        yield
        label_done(delete ? :delete : :replace, l, nil)
      rescue Error => e
        label_done(delete ? :delete : :replace, l, e)
      end

      # One label route's outcome: installed or deleted on its own ack, or
      # failed and retried.
      def label_done(op, l, err)
        delete = op == :delete
        unless err
          delete ? @installed_labels.delete(l.label) : @installed_labels[l.label] = l
          log(@failed.delete([:label, l.label]) ? :info : :debug, "FIB #{delete ? 'deleted' : 'installed'} #{l}")
          return
        end
        k = [:label, l.label]
        log(:warn, "FIB could not #{delete ? 'delete' : 'install'} #{l}: #{err.message}, will retry") unless @failed[k] == err.message
        @failed[k] = err.message
      end

      def read_labels
        return {} unless @backend.respond_to?(:dump_labels)
        @backend.dump_labels.to_h { |l| [l.label, l] }
      rescue Error => e
        log(:warn, "FIB could not read the kernel's label table: #{e.message}")
        nil
      end

      def apply(route, delete: false)
        yield
        k = route.kernel_key
        delete ? @installed.delete(k) : @installed[k] = route
        log(@failed.delete(k) ? :info : :debug, "FIB #{delete ? 'deleted' : 'installed'} #{route}")
      rescue Error => e
        k = route.kernel_key
        log(:warn, "FIB could not #{delete ? 'delete' : 'install'} #{route}: #{e.message}, will retry") unless @failed[k] == e.message
        @failed[k] = e.message
      end

      def read_kernel
        @backend.dump.to_h { |r| [r.kernel_key, r] }
      rescue Error => e
        log(:warn, "FIB could not read the kernel table: #{e.message}")
        nil
      end

      # Converged when:
      # * every configured interface is running (+settled+) and none is
      #   still in Waiting, choosing its DR;
      # * every neighbor we should be adjacent with is Full, and none is
      #   still one-way (Init);
      # * the database has been quiet a while: SPF back in its RFC 8405
      #   quiet state, so no route changed for its holddown (10 s).
      # What OSPF wants then is what it will want.
      def converged?
        return false unless @instance && @settled.call
        ifaces = @instance.interfaces.values
        return false if ifaces.any? { |i| i.state == :waiting }
        nbrs = @instance.neighbors
        return false if nbrs.none?(&:full?)
        return false if nbrs.any? { |n| n.state == :init || (!n.full? && n.iface.adjacency_ok?(n)) }
        @instance.spf.state == :quiet && @instance.spf.runs.positive?
      end

      # The hold time is up. A database exchange still running is given
      # more time, up to twice the hold: cutting it short would delete
      # routes the next SPF puts back.
      def hold_time_up
        exchanging = @instance&.neighbors&.any? { |n| EXCHANGING.include?(n.state) }
        if exchanging && @loop.now < @hold_until
          @hold_timer = @loop.after(5, :fib_hold) { hold_time_up }
        else
          end_hold('hold time is up')
        end
      end

      def end_hold(why)
        return unless @holding
        @holding = false
        @hold_timer&.cancel
        @hold_check&.cancel
        stale = @installed.keys - @want.keys
        log(:info, "FIB: #{why}, removing #{stale.size} routes OSPF no longer has") unless stale.empty?
        gone = @installed_labels.keys - @want_labels.keys
        log(:info, "FIB: #{why}, removing #{gone.size} label routes OSPF no longer has") unless gone.empty?
        sync
      end

      def log(level, msg)
        @logger&.call(level, msg)
      end
    end
  end
end
