# frozen_string_literal: true

# Runs one core router on real interfaces and writes its state as JSON
# once a second. Used by the FRR interop tests, which start it inside a
# network namespace:
#
#   ip netns exec ns1 ruby -Ilib test/support/core_runner.rb CONFIG.json STATE.json
#
# CONFIG: {"router_id": "1.1.1.1",
#          "interfaces": [{"name": "veth0", "address": "10.0.12.1/24", "type": "broadcast",
#                          "hello": 1, "dead": 4, "priority": 1, "area": "0.0.0.0", "cost": 10,
#                          "auth": {"type": "md5", "keys": {"1": "secret"}}},
#                         {"name": "lo", "address": "1.1.1.1/32", "passive": true}]}
#
# "areas": {"0.0.0.1": {"stub": {"no_summaries": true}}} sets area options;
# {"nssa": {"default_lsa": {"metric": 5, "type": 2}, "no_summaries": false}}.
#
# "virtual_links": [{"neighbor": "2.2.2.2", "transit_area": "0.0.0.1"}] sets
# up virtual links.
#
# "externals": [{"prefix": "203.0.113.0/24", "metric": 7, "type": 1, "tag": 9,
# "forwarding": "192.0.2.5"}] are advertised as AS-external-LSAs.
#
# "opaque": true turns on opaque LSAs (RFC 5250), and "opaque_lsas":
# [{"type": 10, "area": "0.0.0.0", "opaque_type": 4, "opaque_id": 0,
# "body": "00010004..."}] originates them, the body in hex. "sr":
# {"algorithms": [0], "srgb": [[16000, 8000]], "srlb": [[15000, 1000]]}
# puts SR's TLVs in its Router Information LSA. STATE's
# router_information, extended_prefixes and extended_links are area 0's, as
# the Instance methods of those names read them.
#
# "ti_lfa": {"interfaces": {"toF": "link", "toN": "node"}} turns on TI-LFA
# on those interfaces (docs/design/ti-lfa.md); "hold": seconds holds a
# repair after SPF (docs/design/ti-lfa-hold.md); STATE's ti_lfa gives each
# route's backup by prefix: its interface, gateway, labels top first, case,
# fallback, and the exit of an inter-area or external route; or {"ecmp": true}; or {"unprotected": reason}.
#
# With "fib": true the routes go into the namespace's kernel table over
# netlink (protocol 89, main table), and SIGTERM withdraws them; with
# "ti_lfa" too, each route's backup at its metric plus 100. The host's
# sysctls are the caller's: net.mpls.platform_labels, MPLS input,
# ignore_routes_with_linkdown (Daemon::System#mpls and #ti_lfa).
#
# "segment_routing" may hold "flex_algo": {"128": {"participate": true,
# "definition": {...}, "index": 103}} and "link_attributes": {"toB":
# {"affinity": [1], "delay": 1000}}, as Instance#segment_routing= takes
# them (docs/design/flex-algo.md). STATE's flex gives, per algorithm, its
# routes, the in-label of each prefix's SID for it, and each label
# route's backup, in ti_lfa's shape (docs/design/ti-lfa-flex-algo.md).
#
# "spf": {"initial": 30, "short": 30, "long": 30} sets RFC 8405's delays.
# Held long, it is the option a test uses to tell a repair taken at
# detection from SPF's convergence (ti-lfa-flex-algo.md, step 8b).
#
# "link_watch": true takes an interface out when its link loses carrier,
# heard from the kernel at once, as ospfd's Daemon does (LinkWatch;
# RFC 2328 section 9.2, InterfaceDown), not after the dead interval.
#
# STATE's sampled_at is when it was taken, on the loop thread, by
# CLOCK_MONOTONIC, which every process on the host shares: a test that
# waits for one later than a moment it noted waits for a state whose
# routes and SPF were read after that moment, not only written after.
#
# STATE holds neighbors, virtual links and whether each is full, LSDB keys, packet counters, the routing table,
# and every LSA in hex (lsas: {area: [hex]}, externals: [hex]) so a test
# can rerun SPF on the same database from another router's point of view.
#
# Stops on SIGTERM or SIGINT.

require 'json'
require 'ospfv2/core'
require 'ospfv2/fib'
require 'ospfv2/fib/netlink'
require 'ospfv2/daemon/link_watch'

config = JSON.parse(File.read(ARGV.fetch(0)), symbolize_names: true)
state_file = ARGV.fetch(1)

def auth_spec(spec)
  return nil unless spec
  spec = spec.dup
  spec[:type] = spec[:type].to_sym
  spec[:keys] = spec[:keys].to_h { |id, secret| [id.to_s.to_i, secret] } if spec[:keys].is_a?(Hash)
  spec
end

loop_ = OSPFv2::EventLoop.new.start
router = OSPFv2::Core::Instance.new(
  router_id: config.fetch(:router_id), loop: loop_, spf: config[:spf] || {},
  logger: ->(level, msg) { warn "#{level} #{msg}" unless level == :debug }
)
router.area_options = (config[:areas] || {}).to_h do |id, o|
  opts = {}
  opts[:stub] = { default_metric: o[:stub][:default_metric], no_summaries: o[:stub][:no_summaries] == true } if o[:stub]
  if o[:nssa]
    dl = o[:nssa][:default_lsa]
    opts[:nssa] = { default_lsa: dl && { metric: dl[:metric] || 1, type: dl[:type] || 2 },
                    no_summaries: o[:nssa][:no_summaries] == true }
  end
  [OSPFv2::Core::Addr.to_i(id.to_s), opts]
end
(config[:interfaces] + (config[:passive] ? [{ name: config[:passive][0], address: config[:passive][1], passive: true }] : [])).each do |i|
  ip = i.fetch(:address).split('/').first
  opts = { name: i.fetch(:name), address: i.fetch(:address), area: i[:area] || 0 }
  opts[:cost] = i[:cost] if i[:cost]
  if i[:passive]
    router.add_interface(**opts, passive: true)
  else
    router.add_interface(
      **opts, transport: OSPFv2::Transport::RawSocket.new(ip, interface: i[:name]),
              type: (i[:type] || 'broadcast').to_sym, hello_interval: i[:hello] || 1, dead_interval: i[:dead] || 4,
              priority: i[:priority] || 1, auth: auth_spec(i[:auth])
    )
  end
end
(config[:virtual_links] || []).each do |v|
  router.add_virtual_link(neighbor: v.fetch(:neighbor), transit_area: v.fetch(:transit_area))
end
loop_.call { router.opaque = true } if config[:opaque]
loop_.call { router.sr_capabilities = config[:sr] } if config[:sr]
# "segment_routing": {"srgb": [16000, 8000], "srlb": [15000, 1000], "index": 1}
# turns SR on, as source-packet-routing does; "passive": ["lo", "1.1.1.1/32"]
# adds the loopback that holds the Node-SID.
if (sr = config[:segment_routing])
  sr = sr.dup
  sr[:flex_algo] = sr[:flex_algo].to_h { |k, v| [k.to_s.to_i, v] } if sr[:flex_algo]
  sr[:link_attributes] = sr[:link_attributes].to_h { |k, v| [k.to_s, v] } if sr[:link_attributes]
  loop_.call { router.segment_routing = sr }
end
loop_.call { router.start }
if config[:ti_lfa]
  t = config[:ti_lfa]
  cfg = { interfaces: t.fetch(:interfaces).to_h { |k, v| [k.to_s, v.to_sym] } }
  cfg[:maximum_labels] = t[:maximum_labels] if t[:maximum_labels]
  cfg[:hold] = t[:hold] if t[:hold]
  loop_.call { router.ti_lfa = cfg }
end
if config[:opaque_lsas]
  list = config[:opaque_lsas].map { |o| o.merge(body: [o.fetch(:body)].pack('H*')) }
  loop_.call { router.opaque_lsas = list }
end
if config[:externals]
  ext = config[:externals].map do |e|
    ip, len = e.fetch(:prefix).split('/')
    { prefix: OSPFv2::Core::Addr.to_i(ip), prefix_len: len.to_i, metric: e[:metric] || 20, type: e[:type] || 2,
      tag: e[:tag] || 0, forwarding: e[:forwarding] ? OSPFv2::Core::Addr.to_i(e[:forwarding]) : 0 }
  end
  loop_.call { router.externals = ext }
end
fib = nil
if config[:fib]
  log = ->(level, msg) { warn "#{level} #{msg}" unless level == :debug }
  fib = OSPFv2::Fib::Manager.new(loop: loop_, backend: OSPFv2::Fib::Netlink.new, logger: log)
  loop_.call do
    fib.backups_on = true if config[:ti_lfa]
    fib.attach(router)
  end
end

watch = nil
if config[:link_watch]
  carrier = ->(name) { File.read("/sys/class/net/#{name}/carrier").strip == '1' rescue false } # rubocop:disable Style/RescueModifier
  watch = OSPFv2::Daemon::LinkWatch.new do
    loop_.post do
      router.interfaces.each_value.reject(&:passive?).map(&:name).each do |name|
        router.remove_interface(name) unless carrier.call(name)
      end
    end
  end.start
end

# A backup in ti_lfa's shape.
def backup_view(b)
  case b
  when OSPFv2::Core::TiLfa::Backups::Backup
    { interface: b.interface, gateway: OSPFv2::Core::Addr.to_s(b.gateway), labels: b.labels,
      case: b.repair.case.to_s, fallback: b.fallback ? true : nil,
      exit: b.exit && OSPFv2::Core::Addr.to_s(b.exit[1]) }.compact
  when OSPFv2::Core::TiLfa::Backups::Ecmp then { ecmp: true }
  else { unprotected: b.reason.to_s }
  end
end

stop = false
%w[TERM INT].each { |sig| trap(sig) { stop = true } }
# USR1 asks for an SPF run, so the database the next run compares
# against is the one the router holds now (MicroLoopLab#fresh_snapshot).
spf_asked = false
trap('USR1') { spf_asked = true }
correlation = OSPFv2::Core::TiLfa::Correlation

until stop
  state = loop_.call do
    if spf_asked
      spf_asked = false
      router.spf.trigger(:config, 'test: a fresh snapshot', source: { source: 'test' })
    end
    # The database the last SPF run read, kept while a hold is configured.
    snap = router.instance_variable_get(:@spf_snapshot)
    {
      pid: Process.pid,
      sampled_at: Process.clock_gettime(Process::CLOCK_MONOTONIC),
      # What changed since the last SPF run read the database, as the
      # hold's comparison sees it (ti-lfa-hold.md, "When"); nil without
      # a hold. An opaque LSA runs no SPF, so its change stays here.
      since_spf: snap && correlation.changes(snap, correlation.snapshot(router)).map do |c|
        { kind: c.kind.to_s, type: c.key[0], ls_id: OSPFv2::Core::Addr.to_s(c.key[1]), advr: OSPFv2::Core::Addr.to_s(c.advr) }
      end,
      neighbors: router.neighbor_summaries.map { |n| n.slice(:router_id, :address, :state, :opaque) },
      virtual_links: router.virtual_links.values.map do |v|
        { neighbor_id: OSPFv2::Core::Addr.to_s(v.neighbor_id), full: v.full_neighbors.any? }
      end,
      lsdb: router.database.map { |_, l| [l.type, OSPFv2::Core::Addr.to_s(l.ls_id), OSPFv2::Core::Addr.to_s(l.advr)] }.sort,
      stats: router.interfaces.values.to_h { |i| [i.name, i.stats] },
      routes: router.routes.values.to_h do |r|
        [r.dest_s, { path_type: r.path_type, cost: r.cost, type2_cost: r.type2_cost,
                     next_hops: r.next_hops.map { |h| [h.interface, h.gateway && OSPFv2::Core::Addr.to_s(h.gateway)] } }]
      end,
      lsas: router.areas.values.to_h { |a| [a.id_s, a.lsdb.live.map { |l| l.bytes.unpack1('H*') }] },
      fib: fib && { holding: fib.holding?, failed: fib.failed.size },
      # The last SPF runs: when one was asked for, when it ran, and which
      # RFC 8405 delay it waited (initial, short, long). A test that
      # times a failover says where its seconds went with these.
      # An SPF run is due (RFC 8405's delay): what the routes and backups
      # say is from before the database's last change.
      spf_pending: router.spf.pending?,
      # RFC 8405's state: quiet, short_wait or long_wait.
      spf_state: router.spf.state.to_s,
      spf: router.spf_log.last(5).map do |r|
        { n: r.n, delay: r.delay, triggered_at: r.triggered_at&.utc&.iso8601(3), time: r.time.utc.iso8601(3),
          reasons: r.reasons.first(3).map(&:to_s) }
      end,
      externals: router.as_lsdb.live.map { |l| l.bytes.unpack1('H*') },
      router_information: router.opaque? ? router.router_information(0) : {},
      extended_prefixes: router.opaque? ? router.extended_prefixes(0) : {},
      extended_links: router.opaque? ? router.extended_links(0) : {},
      labels: (router.sr_labels&.entries || {}).values.map { |e| { label: e.label, op: e.op, kind: e.kind, fec: e.fec, next_hops: e.next_hops } },
      ti_lfa: (router.ti_lfa_backups&.routes || {}).to_h { |prefix, b| [prefix.to_s, backup_view(b)] },
      # The hold after SPF (docs/design/ti-lfa-hold.md): the last SPF
      # run's decision, and each hold's start and end as the ti_lfa
      # event told them, with the wall time.
      hold: { decision: router.hold_decision&.to_s,
              events: router.events.select { |e| e.kind == :ti_lfa && e.data[:repair]&.then { _1[:held] || (_1[:ended] && _1[:reason]) } }
                            .last(10).map { |e| { time: e.time.utc.iso8601(3), **e.data[:repair] } } },
      # Each Adj-SID: [interface, the neighbor's router ID, label].
      adj_labels: router.adj_labels.map { |(ifname, rid), label| [ifname, OSPFv2::Core::Addr.to_s(rid), label] },
      flex: (router.flex_trees || {}).group_by { |(_, n), _| n }.to_h do |n, trees|
        sids = (router.sr_labels&.flex_sids || {}).select { |(m, _), _| m == n }
        [n.to_s, {
          routes: trees.flat_map { |_, t| t.routes.values }.to_h do |r|
            [r.dest_s, r.next_hops.map { |h| [h.interface, h.gateway && OSPFv2::Core::Addr.to_s(h.gateway)] }]
          end,
          in_labels: sids.to_h { |(_, dest), v| [dest, v[:in_label]] },
          ti_lfa: (router.ti_lfa_backups&.flex || {}).select { |(m, _), _| m == n }.to_h { |(_, dest), b| [dest, backup_view(b)] }
        }]
      end
    }
  end
  tmp = "#{state_file}.tmp"
  File.write(tmp, JSON.generate(state))
  File.rename(tmp, state_file)
  10.times { sleep 0.1 unless stop }
end
watch&.stop
loop_.call do
  router.stop
  fib&.detach
end
