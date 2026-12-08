# frozen_string_literal: true

# Reads a PLR's backups in the ospf-tilfa lab back as segments, as the
# routers along the repair forward them, for test/lab/ti_lfa_test.sh:
#
#   ruby ti_lfa_repairs.rb TABLES.json
#
# TABLES: { "routes": the PLR's show.routes, "adj": { router ID =>
# { label => neighbor's router ID } }, every router's Adj-SIDs }. Prints
# one line per loopback the PLR has a backup for, and per external:
#
#   10.255.0.3 via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4
#   10.255.0.10 inter via f1 node p_and_q_apart: ..., node r3@r4, node t1@r3; exit r3
#
# An intra-area route's line is as it was. Another route's starts with
# its path type, inter, ext1 or ext2, and ends with its repair's exit
# (docs/design/ti-lfa-inter-area.md, 7c). A loopback stays without /32.
#
# A label is read where it arrives: one of that router's Adj-SIDs is
# "adj X-Y", and the packet goes on at Y; a label in its SRGB is "node
# D@X", D's Node-SID in X's SRGB, and the packet goes on toward D. A
# label neither is "unknown N@X". Without a backup, the line says why:
# "unprotected REASON", or "none".

require 'json'

# The lab's plan (routescope/labs/ospf-tilfa/ospf-tilfa.clab.yml).
NAMES = { 7 => 'f1', 9 => 's1', 10 => 't1' }.freeze
SRGB = { 'f1' => 16_000, 's1' => 30_000, 't1' => 30_000 }.freeze
ADDRESS = { '10.0.126.1' => 'r1', '10.0.126.2' => 'r2', '10.0.126.6' => 'r6', '10.0.17.1' => 'r1',
            '10.0.17.2' => 'f1', '10.0.67.1' => 'r6', '10.0.67.2' => 'f1' }.freeze

def name(rid)
  n = Integer(rid.split('.').last)
  NAMES.fetch(n) { "r#{n}" }
end

def srgb(name) = SRGB.fetch(name) { 20_000 + (1000 * Integer(name.delete('r'))) }

def index_name(index) = NAMES.fetch(index) { "r#{index}" }

def segments(labels, at, adj)
  labels.map do |label|
    if (to = adj.dig(at, label))
      "adj #{at}-#{to}".tap { at = to }
    elsif (label - srgb(at)).between?(0, 999)
      dest = index_name(label - srgb(at))
      "node #{dest}@#{at}".tap { at = dest }
    else
      "unknown #{label}@#{at}"
    end
  end
end

tables = JSON.parse(File.read(ARGV.fetch(0)))
adj = tables['adj'].to_h { |rid, t| [name(rid), t.to_h { |l, n| [Integer(l), name(n)] }] }
tables['routes'].fetch('routes').each do |r|
  loopback = r['prefix'].start_with?('10.255.0.') && r['prefix'].end_with?('/32')
  next unless loopback || r['path_type'].to_s.start_with?('ext')
  next if r['next_hops'].any? { _1['interface'] == 'lo' }

  b = r['backup']
  line = if b.nil? then r['unprotected'] ? "unprotected #{r['unprotected']}" : 'none'
         elsif b['ecmp'] then 'ecmp'
         else
           first = ADDRESS.fetch(b['address'])
           mode = [b['protects'], ('fallback' if b['fallback'])].compact.join(' ')
           exit = "; exit #{name(b['exit'])}" if b['exit']
           "via #{first} #{mode} #{b['case']}: #{segments(b['labels'], first, adj).join(', ')}#{exit}"
         end
  kind = r['path_type'] unless r['path_type'].to_s == 'intra'
  puts [loopback ? r['prefix'].delete_suffix('/32') : r['prefix'], kind, line].compact.join(' ').strip
end
