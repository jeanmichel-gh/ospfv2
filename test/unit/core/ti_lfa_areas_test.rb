# frozen_string_literal: true

require 'test/unit'
require 'ospfv2/core'
require 'ospfv2/fault'
require 'ospfv2/daemon'
require 'ospfv2/command_line/shell'
require 'support/core_lab'

# TI-LFA for inter-area and external routes (docs/design/ti-lfa-inter-area.md,
# step 7a): each entry of Fault::TI_LFA_AREAS on Core instances, on the
# fake clock, ABRs and ASBRs included. The PLR's backup for the entry's
# route is held to what the entry expects.
class TestCoreTiLfaAreas < Test::Unit::TestCase
  include OSPFv2
  include OSPFv2::Core
  A = ->(s) { Addr.to_i(s) }

  Fault::TI_LFA_AREAS.each do |name, *|
    define_method("test_#{name}") { check(Fault.ti_lfa_area_entry(name)) }
  end

  def check(entry)
    got = backup(entry)
    want = entry[:expect]
    if want[:unprotected]
      assert_equal [false, want[:unprotected]], [got.protected?, got.respond_to?(:reason) && got.reason], entry[:description]
    else
      assert_instance_of TiLfa::Backups::Backup, got, "#{entry[:description]}: #{got.inspect}"
      assert_equal [rid(entry, want[:exit]), rid(entry, want[:first_hop]), want[:labels]],
                   [got.exit[1], got.repair.first_hop[1], got.labels], entry[:description]
    end
  end

  # show.routes gives the exit, and ospf-cli says it.
  def test_the_exit_in_the_views_and_ospf_cli
    entry = Fault.ti_lfa_area_entry(:ti_lfa_ia_one_abr)
    got = backup(entry)
    fields = Daemon::Views.allocate.send(:backup_fields, @plr, got)[:backup]
    assert_equal ['10.255.0.3', [20_003, 19_005], '10.255.0.4'], fields.values_at(:exit, :labels, :q)
    data = { 'routes' => [{ 'prefix' => entry[:route], 'backup' => JSON.parse(JSON.generate(fields)) }] }
    assert_match %r{^10\.255\.0\.5/32\s+10\.0\.3\.2\s+eth1\s+20003 19005\s+neighbor, P 10\.255\.0\.4, Q 10\.255\.0\.4, exit 10\.255\.0\.3$},
                 CommandLine::Format.render(:backups, :junos, data)
  end

  def rid(entry, name) = A["10.255.0.#{Fault.ti_lfa_area_systems(entry).index(name) + 1}"]

  # The entry on a CoreLab, converged, then TI-LFA at the PLR on its link
  # to the failed neighbor: the backup of the entry's route.
  def backup(entry)
    t = entry[:topology]
    systems = Fault.ti_lfa_area_systems(entry)
    lab = CoreLab.new
    ifaces = Hash.new { |h, k| h[k] = [] }
    t[:links].each_with_index do |(a, b, metric, area), k|
      hub = lab.segment
      opts = { type: :p2p, cost: metric.to_i, area: (area || 0).to_i }
      ifaces[a] << [hub, "10.0.#{k + 1}.1/30", opts]
      ifaces[b] << [hub, "10.0.#{k + 1}.2/30", opts]
    end
    routers = systems.each_with_index.to_h do |name, i|
      n = i + 1
      links = ifaces[name] + [[:passive, "10.255.0.#{n}/32", { area: Fault.ti_lfa_area_loopback(entry, name) }]]
      (t[:stubs]&.[](name) || []).each { |prefix, area| links << [:passive, prefix, { area: area }] }
      r = lab.router("10.255.0.#{n}", *links)
      r.opaque = true
      r.segment_routing = { srgb: [16_000 + (1000 * n), 1000], srlb: [15_000, 1000], index: n }
      [name, r]
    end
    vls = (t[:virtual_links] || []).flat_map do |a, b, transit|
      [routers[a].add_virtual_link(neighbor: routers[b].router_id_s, transit_area: transit.to_i),
       routers[b].add_virtual_link(neighbor: routers[a].router_id_s, transit_area: transit.to_i)]
    end
    lab.start
    (t[:externals] || {}).each do |name, list|
      routers[name].externals = list.map do |e|
        p, len = e[:prefix].split('/')
        { prefix: A[p], prefix_len: len.to_i, metric: e[:metric], type: e[:type], tag: 0,
          forwarding: e[:forwarding] ? A[e[:forwarding]] : 0 }
      end
    end
    plr = @plr = routers[entry[:plr]]
    p, len = entry[:route].split('/')
    all = routers.values
    assert lab.run_until(300) { plr.routes[[A[p], len.to_i]] && vls.all? { _1.full_neighbors.any? } && lab.quiet?(*all) },
           "#{entry[:name]}: no route"
    lab.advance(10)
    assert lab.run_until(60) { lab.quiet?(*all) }
    on = t[:links].index { _1.first(2) == entry[:failure] } or raise "no link #{entry[:failure]}"
    name = "eth#{ifaces[entry[:plr]].index { _1[1] == "10.0.#{on + 1}.1/30" }}"
    plr.ti_lfa = { interfaces: { name => :link }, maximum_labels: t[:maximum_labels] }.compact
    plr.ti_lfa_backups.routes[entry[:route]] or flunk("#{entry[:name]}: no backup entry, #{plr.routes[[A[p], len.to_i]].inspect}")
  end
end
