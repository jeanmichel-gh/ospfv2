# TI-LFA in ospfd

Status: approved by the owner, merged in #85 (2026-12-04). The open
questions at the end keep their recommended answers until the owner
changes them. Step 1 is built (#87), 2a (#89), 2b (#91), 2c (#92), 3 (#93),
4a (#94) and 4b, below. A fix to 2b and 2c, a backup held until SPF
moves its route, is in `docs/design/ti-lfa-held-backups.md`.
The repair taken at detection, for BFD Down and the dead interval, is
built from `docs/design/ti-lfa-repair-on-detection.md`.

This is step 6 of `docs/design/sr-ospf.md`, left there for "a spec of
its own", and step 10 of `docs/design/flex-algo.md`, TI-LFA per
algorithm. It is P3 in routescope's `docs/protocol-coverage.md`, for
OSPF: isisd has TI-LFA (routescope `docs/design/ti-lfa.md`, isis
`docs/ti-lfa.md`), and this document brings the same to ospfd.

ospfd repairs a failed link or neighbor itself, on a path computed
before the failure, while OSPF converges. The computation is isisd's.
What changes is what OSPF has and IS-IS has not: areas, the router and
network LSAs as the graph, the extended link LSA's Adj-SIDs, broadcast
networks as network vertices, virtual links, and Junos style
configuration.

## What it must do

- For each intra-area destination, a backup next hop and label stack,
  computed ahead, that avoid the primary link (link protection) or the
  primary neighbor (node protection).
- Put the IP backups in the kernel, so a lost carrier switches with no
  SPF and no flooding.
- Switch also when BFD says Down or the dead interval expires, then
  converge as today.
- Show the backups to routescope and to ospf-cli, and the destinations
  left unprotected, with why.
- Measure, in a lab, the loss on a link failure with and without it.
- The same for each flex-algorithm, once flex-algo's calculation is
  built.

## The terms, in short

From RFC 9855 section 2.1. A reminder, not a definition.

- **PLR**, Point of Local Repair: the router next to the failure, here
  ospfd.
- **X**: the protected resource, a link S-F or the neighbor F.
- **P-space** P(R, X): the routers R reaches on pre-failure shortest
  paths, none of them, "including equal-cost path splits", through X.
- **Q-space** Q(D, X): the routers that reach D without crossing X.
- **Post-convergence path**: the path on SPT_new(S, X), the tree once
  OSPF has converged without X.
- **Repair list**: the segments pushed on the backup, "(Node-SID(P),
  EP(P, Q))" (section 5).

## What the RFCs say

Read for this document: RFC 9855 sections 1 to 5, 7.1, 8, 9 and 10;
RFC 5286 sections 3.3, 3.5, 4.1, 6.1 and 6.3; from routescope's
`specs/rfc/`. RFC 9855's other sections are as isisd's spec reads
them, and not repeated here.

- **RFC 9855 is TI-LFA**, and says nothing of IS-IS or OSPF in
  particular. Section 1 limits it: "Protection techniques outlined in
  this document are limited to protecting links, nodes, and SRLGs that
  are within a link-state IGP area. Protecting domain exit routers
  and/or links attached to another routing domain is beyond the scope of
  this document."
- **The computation** is section 3 ("pre-compute SPT_new(R, X) and, for
  each destination, encode the repair path as a loop-free segment
  list"), sections 4.1 and 4.2 (the P-space of the post-convergence
  path's neighbors, the Q-space, each intersected with the path), and
  section 5's four forms: a neighbor (5.1), a PQ node (5.2), adjacent P
  and Q (5.3), distant P and Q (5.4). Section 5's Figure 1 and section
  9's Figure 2 give worked answers. isisd's spec reads them in full.
- **MPLS** (7.1): when the active segment is a node segment, pop it
  and "push again with a label value computed according to the Segment
  Routing Global Block (SRGB) of Q", then push the repair list; or, with
  PHP and a list that ends on the penultimate node, pop it and push the
  list.
- **Unprotected Adj-SIDs** (9): an implementation "MAY pick only
  unprotected Adjacency segments when building the RL", so that a
  second failure does not trigger a second repair.
- **External destinations** (10): "The protection mechanism does not
  protect external destinations, but rather provides quick restoration
  for destinations that are internal to a routing domain."
- **Per algorithm** (8): TI-LFA for a flex-algorithm "MAY" be
  supported; if so the P-space, Q-space and post-convergence path
  "SHOULD" come from the algorithm's constrained SPF, and the repair list
  "SHOULD only use Node-SIDs/Adj-SIDs bound to the Flexible Algorithm
  and/or unprotected Adj-SIDs of the regular SPF".

RFC 5286, the base LFA document, has OSPF's particular cases. RFC 9855
cites it in section 10, and RFC 7490's P-space and Q-space build on it:

- **Broadcast links** (3.3): "a broadcast link is represented as a
  pseudo-node with zero-cost links". To protect the link, the
  alternate "SHOULD be loop-free with respect to that link's pseudo-node
  (PN)". And "an LFA from N that is node-protecting is not
  automatically link-protecting for a broadcast or NBMA link".
- **Costed-out links** (3.5): an alternate "MUST NOT" use a link whose
  cost or reverse cost is LSInfinity; for a broadcast link, the reverse
  cost is "the cost towards the pseudo-node advertised by the next-hop
  router".
- **Terminating the alternate** (4.1): a router "MUST limit the amount
  of time an alternate next-hop is used", and "SHOULD continue to use
  the alternate next-hops ... even after the new routing information is
  available", until the new primary was loop-free before the change, a
  hold-down expires, or another change arrives.
- **Multi-homed prefixes** (6.1): a prefix several routers advertise.
  A router "MAY safely simplify ... by assuming that the MHP is solely
  attached to the router that was its pre-failure optimal point of
  attachment", at the cost of some prefixes found unrepairable.
- **OSPF** (6.3): a path can leave an area and come back. Virtual
  links, an alternate ABR (RFC 3509), ASBR summaries and externals
  reached through several areas each make an area's LFAs unsafe:
  "Loop-free alternates should not be used in an area where one of the
  above issues affects that area." And with a forwarding address (6.3.1),
  an external's alternate follows the path to the forwarding address,
  not to the ASBR.

## What exists

Read at ospfv2 `0e2d6b3`, 2026-12-03.

- **SPF** (`core/spf.rb`). `Spf.run` is a pure function: LSAs in, a
  table out. `Spf::Calculation#intra_area` is RFC 2328 section 16.1:
  router vertices and network vertices, `each_transit_link` with each
  link's metric, `links_back?` for the way back, on the unpruned LSAs.
  A network vertex's links to its routers cost 0. It keeps up to
  `max_paths` (16) equal-cost next hops per route. It is rooted at this
  router only and runs with nothing removed: TI-LFA needs both.
- **Routes** keep their advertising router (`Spf::Route#advr`): the
  router for an intra-area route, the ABR for an inter-area one, the
  ASBR for an external (sr-ospf.md, PR 5).
- **Labels** (`core/sr_labels.rb`), after each SPF run: each SR
  router's SRGB per area, the Node-SIDs, an out-label per next hop, and
  `label_at` for an index in a block.
- **Adj-SIDs**: ospfd sends one per full neighbor, V and L set, B clear
  (sr-ospf.md, PR 4). It reads others' from the extended link LSAs
  (`Instance#extended_links(area)`), keyed by link type, link ID and
  link data as RFC 7684 section 3.1 matches them to the router-LSA. A
  LAN Adj-SID names its neighbor's router ID. FRR sends two per
  adjacency, one with B (flags 0xe0) and one without (sr-ospf.md,
  measured on 10.2.1 and 10.5.1, and again below on 10.7.1).
- **The kernel** (`fib/netlink.rb`, `fib/manager.rb`): IP routes at
  one metric (20 by default, the `metric` of the kernel settings), a
  pushed label per next hop, label routes. `Fib::Route#kernel_key` is
  prefix, length and metric: "the same prefix at two metrics is two
  routes". ospfd never overwrites another route to the same prefix at
  the same metric. No backup route, no `ignore_routes_with_linkdown`.
- **Failure detection.** BFD Down (`core/bfd.rb`) and the dead interval
  kill a neighbor. A lost carrier does not, today. ospfd reads its
  interfaces every 5 s (`Daemon::RECHECK`, `recheck_links`), and
  `Daemon::System#links` takes a link as up from `IFF_UP` alone, which is
  the administrative flag. A veth whose far end goes down keeps
  `IFF_UP` and loses only `IFF_RUNNING`, so ospfd waits for BFD or the
  dead interval, 40 s by default. Each death schedules SPF through the
  RFC 8405 back-off (`core/spf_scheduler.rb`), whose initial delay is
  50 ms by default. Then the FIB manager writes the new routes.
- **No LFA of any kind**, and no `backup` in any view.
- **Conventions** (routescope `docs/design/protocol-conventions.md`):
  `core/validation.rb` with its policies and groups, `OSPFv2::Fault` and
  `/api/fault` on the simulator are built (sr-ospf.md step 0). No fault
  matrix and no `test/interop` yet (flex-algo.md question 8).
- **Flex-algo** is approved and being built (#84 is its step 1). Its
  calculation runs the same `Spf::Calculation` per algorithm, keeps
  each pruned link with its rule, and installs label routes only: no IP
  route comes from an algorithm (flex-algo.md, "Calculation").

isisd's, the model (isis `docs/ti-lfa.md`, at isis `67c93bb`):

- `Spf::Graph`: one level as a graph, a tree rooted anywhere, forward or
  backward, with a link or node removed, every equal-cost parent kept,
  and `avoiding`, P-space or Q-space. A link counts when both ends
  report it. Pseudonodes are nodes that are never P or Q.
- `Spf::TiLfa`: the repair for each destination of a failure, `Repair`,
  `Ecmp` or `Unprotected` with a reason (`no_path`, `no_sid`,
  `too_deep`, `neighbor`).
- `Spf::Backups`: the labels, the route's Prefix-SID in Q's SRGB
  (7.1), node protection with link fallback, per algorithm, and a
  summary per protected adjacency.
- The kernel: each IP backup a second route at the route's priority
  plus 100, one encap of its labels, and `ignore_routes_with_linkdown`
  on all, default and each TI-LFA interface. The kernel took the backup
  8 to 75 ms after the far end of a veth went down (five runs, Linux
  7.0). A label route has no backup in the kernel; it switches when
  isisd converges. Whether nexthop objects and a batched label swap are
  worth building was isis's step 2c, measured in isis #177 (below).
- The fault catalog's ten TI-LFA topologies, the packets at the PLR,
  three behaviours, and FRR's isisd held to a recorded table in network
  namespaces.
- **Step 2c, measured** (isis #177, merged as e29b663; isis
  `docs/ti-lfa.md`, "Convergence, measured for step 2c"), on ospflab,
  2026-12-03, in network namespaces, five runs each:
  - On carrier loss, IP took the kernel backup in 0 to 6 ms, but
    labelled traffic was lost for 9.7 to 13.5 s: isisd does not watch
    carrier, so it waited for the hold timer.
  - After the PLR converged, a micro-loop with a neighbor that still
    reached D through the PLR cost 0.4 to 7.9 s more. It ended when that
    neighbor's route changed; isis names flooding pacing as the likely
    cause.
  - The batch moved 1000 label routes in 0.6 to 0.8 ms (one by one, 3.7
    to 8.5 ms); deleting one nexthop object moved 10000 IP routes to
    their backups in about 1 ms (one by one, 0.9 to 1.7 s).
  - Its recommendation: do not build 2c as designed. First, carrier
    loss drops the adjacency at once; then faster flooding; then a
    local convergence delay at the PLR, where the batch and nexthop
    objects belong.

## FRR 10.7.1, measured

On ospflab, 2026-12-03, Linux 7.0.0-43, `quay.io/frrouting/frr:10.7.1`
(`10.7.1_git`). A containerlab probe, `tilfa-ospf-probe`, run from this
session's scratchpad under `vm-lock shared` and destroyed after, named in
`~/vm-changes.md`: RFC 9855 Figure 1 as nine FRR routers (S, N1, N2,
N3, R1, R2, R3, D, the figure's metrics, point-to-point links), plus X
in area 1 behind D (D an ABR) and a static route D redistributes. Each
router has its own SRGB, so a label tells whose block it is from:
router N (S is 1, N1 2, ... D 8, X 9) has SRGB (N + 15) x 1000, size
1000, and Node-SID index N. TI-LFA on S only. One run of each
measurement.

**Configuration.** `strings /usr/lib/frr/ospfd` gives `fast-reroute
ti-lfa` and `fast-reroute ti-lfa node-protection`, under `router ospf`:
the whole router, not per interface. No link fallback statement.
`debug ospf ti-lfa` exists; its lines went to the crash log buffer
only.

**What it shows.** `show ip route` lists each backup as a `b` line;
`show ip route json` gives a route's `backupNexthops`, each with `ip`,
`interfaceName` and `labels`, and each primary next hop's
`backupIndex`. `show ip ospf route json` has no backup field.

**What it protects.** In both modes, only intra-area routes: no backup
for X's /32 or the area 1 link (inter-area), nor for 192.0.2.0/24
(external). With link protection, D, R3, N1 and N1's links had no
backup: their post-convergence paths turn back through N1. With node
protection D and R3 had one. R1, reached over two equal-cost next hops,
got a backup per next hop, each through the other.

**Its labels, read as segments.** S's Adj-SID labels are 1100 to 1105,
two per neighbor; 1102 has B set and 1103 not, both to N2.

| Destination, failure | FRR 10.7.1 pushes, via | RFC 9855's repair, via |
| --- | --- | --- |
| D, node N1 (Figure 1) | 1103, 17008, via N2 | 18005 (R1 in N2's SRGB), Adj-SID(R1-R2), Adj-SID(R2-R3), 22008 (D in R3's), via N2 |
| R2, link S-N1 | 1103, 17006, via N2 | 18005, 20006 (R2 in R1's SRGB): R1 is a PQ node, via N2 |
| N3, link S-N3 | 20005, via N1 | 17005 (R1 in N1's), 20004 (N3 in R1's), via N1 |

So FRR's first label is S's own unprotected Adj-SID to the neighbor the
packet leaves for, a label of S's SRLB that N2 has no route for (`ip -M
route` on N2), and its last is the destination's index in the failed
neighbor's SRGB, not Q's. For N3 it is P's index in P's own SRGB. None of
the three would forward as the RFC's does.

**The kernel.** zebra installed no backup: S's `ip route` had one next
hop for each route, as isis's spec found for FRR's isisd. With the far
end of S-N1 taken down, S's route to R2 was already the new primary
(18006 via N2) at the first `ip route` read, under 100 ms after; a ping
every 10 ms from S lost 1 of 600. FRR converged; no backup was used.

**Crashes.** S's ospfd, the only one with TI-LFA, aborted 7 s after
start (`ospf_spf.c:1269: get_reverse_distance(): assertion (w_lsa &&
w_lsa->data) failed`), and again (signal 11, in
`ospf_spf_calculate_schedule_worker`) right after `fast-reroute ti-lfa
node-protection` was set; watchfrr restarted it each time. With S-N1 a
broadcast network, it aborted on every SPF: `ospf_nexthop_calculation():
assertion (l != NULL) failed` once, signal 11 after. The control: the
same broadcast link with TI-LFA removed ran 50 s with no crash, and
ospfd crashed within 15 s of `fast-reroute ti-lfa`. So FRR 10.7.1's
ospfd cannot be a PLR on a broadcast link.

**Not about TI-LFA.** N1 and D started with the default SRGB
(16000/23999) and an extended prefix LSA FRR's own `show` could not
decode ("TLV size 16 exceeds buffer size"), after "interface for
prefix ... not found" at start. Setting the SRGB and prefix again
through vtysh fixed both. A lab with FRR must check the SRGBs it
expects before it measures.

FRR 10.2.1, the version ospfv2's labs pin, was not measured. Step 5
does.

## FRR 10.5.1, measured

In step 5b, on ospflab, 2026-12-07, in network namespaces
(`test/support/ti_lfa_lab.rb`): the host's FRR, `ospfd version 10.5.1`,
as the PLR on each catalog entry whose PLR has only point-to-point
links, and as B, a bystander, behind an ospfd PLR. ospfd at every other
system; each system's SRGB its own, as in 5a. `fast-reroute ti-lfa`,
`node-protection` for a node failure. The answers are recorded in
`test/integration/frr_ti_lfa_test.rb`, and held there on 10.5.1 only.

**What it shows.** As 10.7.1: the backup is in zebra's route, `show ip
route PREFIX json`, `backupNexthops` and each primary's `backupIndex`.
Its own Adj-SIDs are in `show ip ospf database segment-routing
self-originate json`, two per adjacency, as 10.7.1's; their order in the
SRLB changes from run to run.

**As the PLR, thirteen entries.**

- Five abort ospfd, each in its TI-LFA code: Figure 1 and Figure 2
  (signal 11 in `ospf_ti_lfa_generate_p_spaces`), `ti_lfa_too_deep`
  (`ospf_ti_lfa.c:279: assertion (pc_p_node) failed`),
  `ti_lfa_parallel_links` (`listgetdata`'s assertion), and
  `ti_lfa_lan_adj_sid` (`ospf_spf.c:813: assertion (l != NULL)
  failed`). In that last one the PLR's links are point-to-point: a
  network elsewhere in the area is enough. All three node-protection
  entries abort.
- Three have no backup: `ti_lfa_no_path` and `ti_lfa_costed_out`, as
  the RFC; `ti_lfa_p_and_q_adjacent`, where the RFC has one.
- Five have a backup, and none would forward. The first label is the
  PLR's own Adj-SID toward the first hop (`ti_lfa_neighbor`,
  `ti_lfa_ecmp`), P's index in P's own SRGB (`ti_lfa_pq_node`,
  `ti_lfa_overload`, where B is costed out and the RFC has no repair),
  or the destination's index in its own SRGB (`ti_lfa_parallel_ecmp`).
  The first hop knows none of them. The last label is the destination's
  index in the failed neighbor's SRGB. `ti_lfa_ecmp` gets one though
  another primary next hop is left.

**As a bystander.** FRR as B in `ti_lfa_two_adj_sids`: two Adj-SIDs to
each neighbor, and ospfd's repair through B forwards as the RFC's. FRR
as B in `ti_lfa_lan_adj_sid`, a DROther on M: Adj-SIDs to A and to C,
its DR, and none to D, the other DROther, which it holds at 2-Way. So
FRR does not send what question 12 added to ospfd, and ospfd's repair
through it is `no_sid`.

## The design

### Built to the conventions

Part by part, as `protocol-conventions.md` numbers them.

1. **The codec.** No new LSA, TLV or sub-TLV: TI-LFA has no signalling
   (RFC 9855 section 11). It reads the RI, extended prefix and extended
   link LSAs `core/` already decodes. The label stacks it pushes go
   through `fib/netlink.rb`'s encap, which already takes a list.
2. **Validation.** No new finding: no sender breaks a clause TI-LFA
   reads that SR has not already named. A router with an SR finding
   against it (`core/validation.rb`'s `sr` and `labels` groups) gives
   no Node-SID, and a repair through it is `no_sid`, as in isisd. The
   reasons a destination goes unprotected are problems, reported in
   `show.ti_lfa`, not findings.
3. **The fault catalog.** `Fault::TI_LFA_TOPOLOGIES`, below, and three
   behaviours. A test holds the catalog to `validation.rb` as today.
4. **The injector.** `/api/fault` loads a topology entry into the
   simulator; `/api/behave` runs a behaviour. Both are the simulator's
   HTTP API, with `X-OSPFv2: 1`.
5. to 7. **API, configuration, CLI**: below.
8. **Time.** The computation runs on the event loop after SPF and the
   label table, and is timed with `loop.clock`, so its tests run on
   `Clock::Fake`. No new timer in the first version.
9. **Logs and capture.** The `ti_lfa` event when the summary changes.
   The dissector needs nothing new: a repaired packet's labels are
   MPLS, before the IP header, which `ospfv2 capture` does not read
   (it reads OSPF). routescope's own capture shows them.

### The graph

`core/ti_lfa/graph.rb`, a port of isisd's `Spf::Graph`. The class is
protocol-free: a node is any value, a link has a metric each way and
counts when both ends report it, a tree is rooted anywhere, forward or
backward, with a link or a node removed, keeping every equal-cost
parent; `avoiding` gives P-space or Q-space.

Ported, not shared: ospfv2 takes no gem but bfd4r (`CLAUDE.md`), and
sr-ospf.md copied isisd's label code the same way. Moving both into a
shared gem is protocol-conventions' open question 5.

What is OSPF's is the reader, `Graph.from_area`, which reads one area's
live LSAs the way `Spf::Calculation#intra_area` does, so the
post-convergence tree is the tree SPF will compute after the failure:

- **Router vertices**, by router ID, from router-LSAs. **Network
  vertices** from network-LSAs, with the id `show.topology` gives them,
  `DR-router-ID:DR-address` (`core/lsdb_topology.rb`), so routescope's
  map can draw a repair path across one. A network vertex is isisd's
  pseudonode: never P or Q, its links to its routers cost 0.
- **Links** through `each_transit_link`, at its metrics, and only where
  `links_back?` finds the way back (RFC 2328 section 16.1 (2)(b)).
  Point-to-point links (type 1) and transit links (type 2). Stub links
  (type 3) are prefixes, not graph links. Virtual links (type 4) are
  not read: they carry no traffic in this area's graph.
- **Parallel links.** Two point-to-point links between the same two
  routers are two edges, not one. isisd's graph keys an edge by its two
  nodes; ospfd's keys it by the two nodes and the link data (our
  interface address), so the failure of one link leaves the other. A
  test holds it (`ti_lfa_parallel_links` below).
- **Node-SIDs**: each router's algorithm 0 Prefix-SID with N set, as
  `SrLabels#nodes` reads it.
- **Adj-SIDs**, keyed [from, to, link]: from each router's extended
  link LSAs, matched to the router-LSA link they name (RFC 7684 section
  3.1). On a point-to-point link, the Adj-SID to the link ID's router. On
  a transit link, each LAN Adj-SID to the router it names, and the
  Adj-SID to the DR to the DR's router ID, read from the network-LSA.
  Where a router sends two Adj-SIDs for one adjacency, as FRR does, the
  one with B clear: RFC 9855 section 9's unprotected Adj-SID. With B set
  only, none: the repair is `no_sid` rather than one that may repair
  twice.
- **Our own Adj-SIDs** come from `Instance#adj_labels`, as
  `show.segment_routing` reads them, not from our LSAs in the database,
  which may lag.

### The computation

`core/ti_lfa.rb`, a port of isisd's `Spf::TiLfa`, on the graph above,
per area, after each SPF run and the label table:

1. **X**, the resource: for each full neighbor on an interface with
   TI-LFA, the link to it, or with node protection the neighbor.
2. **On a point-to-point interface** the link is the edge to the
   neighbor. **On a broadcast interface** the link is our edge to the
   network vertex: losing our interface loses the whole segment, and RFC
   5286 section 3.3 asks the alternate to be loop-free with respect to
   the pseudo-node. Every neighbor on that network shares one X. This is
   what isisd does for a LAN: the first hop of a route over a LAN is
   its pseudonode.
3. **The post-convergence tree**, SPT_new(S, X), P-space of the path's
   first hop (section 4.1 excludes "neighbors that are not on the
   post-convergence path"), Q-space by a reverse tree at the
   destination, and the repair, as isisd: the first node of the path in
   both spaces, or P the last in P-space and Q the first after it in
   Q-space; 5.1 to 5.4; the node segment to P left out when P is the
   first hop. A shorter list for 5.4 than its Adj-SIDs stays for later,
   as isis's decision 1.
4. **Results**: `Repair`, `Ecmp` (another primary next hop survives),
   or `Unprotected` with isisd's reasons, `no_path`, `no_sid`,
   `too_deep`, `neighbor`, and OSPF's below.

Every tree is counted and the whole is timed, as isis's decision 5:
compute everything, exactly, measure it, and shortcut only if a
measurement asks.

### From repair to route

`core/ti_lfa/backups.rb`, on isisd's `Spf::Backups`:

- **Which routes.** Each intra-area route whose next hops all leave
  through X gets a backup. A route with another next hop off X is
  `Ecmp`: the kernel drops the dead member itself.
- **The destination** of a route is its advertising router,
  `Spf::Route#advr`. A prefix several routers advertise (a stub on a
  shared subnet, an anycast /32) is repaired toward that one: RFC 5286
  section 6.1's simplification, as isisd does. A transit network's own
  prefix is repaired toward the DR, which advertises it in the
  network-LSA; the network vertex itself is never Q.
- **The labels**, top first, as RFC 9855 section 7.1: each Node-SID
  segment as its index in the first hop's SRGB (RFC 8660 section
  2.10.1), each Adj-SID as its label; then the route's own Prefix-SID
  in Q's SRGB, unless Q advertises the prefix (it arrives as it would
  with its label popped). A route with no Prefix-SID takes the repair's
  labels alone and continues from Q as IP. A label an SRGB cannot give is
  `no_label`.
- **Too deep.** More labels than `maximum-labels` (below), at most the
  kernel's 30 (a push of 31 is refused; isis's spec measured it), is
  `too_deep`.
- **Label routes.** A Prefix-SID's label route takes the backup of its
  prefix, with the same labels, as isisd's do.

**OSPF's own reasons**, each a value of `unprotected`:

- `inter_area` and `external`, in the first version. RFC 9855 section 1
  keeps TI-LFA inside an area, and RFC 5286 section 6.3 shows how an
  inter-area or external path can leave an area and come back. A later
  step (below, step 7) protects them by the repair toward the route's
  ABR or ASBR, or its forwarding address (5286 6.3.1), in an area none of
  6.3's cases touch. FRR 10.7.1 protects neither (measured above).
- `virtual_link`: a route whose primary next hop is through a virtual
  link. A virtual link is not in its transit area's graph (5286 6.3 a).
- `costed_out`: a repair whose path uses a link at RFC 6987's
  MaxLinkMetric, 0xFFFF, or whose first hop is a neighbor whose links
  back to us are all at it (RFC 5286 section 3.5 asks this of
  LSInfinity; a router-LSA metric has 16 bits, and 0xFFFF is how OSPFv2
  costs a link out). The graph keeps such links for the trees, so
  SPT_new is SPF's; the check is on the repair.

### Node protection

With node protection, X is the neighbor F. A route the node failure
leaves unprotected takes the link failure's backup where there is one,
marked `fallback`, as isisd and FRR's IS-IS `link-fallback`. F's own
prefixes always fall back, reason `neighbor`.

On a broadcast interface, RFC 5286 section 3.3 warns that a
node-protecting alternate "is not automatically link-protecting". The
repair against F on a broadcast interface must also avoid our edge to
the network: X is then the node and the link together. Without such a
repair, the link backup, `fallback`. Question 4.

### The data plane

isisd's, and for the same reasons, measured in its spec:

- **IP routes.** Each primary stays at ospfd's kernel metric. Its
  backup is a second route at that metric plus 100 (120 by default),
  leaving on the backup's interface with its labels in one encap. The
  FIB manager diffs backups as it diffs routes: by `kernel_key`, with
  ospfd's protocol id, never over another daemon's route at the same
  metric, held through a restart and reconciled.
- **The sysctls.** ospfd sets `net.ipv4.conf.{all,default,IF}.
  ignore_routes_with_linkdown` to 1 on each TI-LFA interface (`System`,
  beside `System#mpls`). Then a lost carrier makes the kernel pass over
  the routes on that interface and take each backup, with no daemon.
  When it cannot set them, it logs why once, and `show.ti_lfa` says
  `kernel: false`: the backups are computed and shown, not installed.
- **Label routes** have no metric and no backup in the kernel, so they
  switch when ospfd converges, as isisd's. So does any failure carrier
  does not show: BFD Down and the dead interval.
- **Carrier loss kills the neighbors at once.** Without it, labelled
  traffic waits for BFD or the dead interval, as isis #177 measured for
  isisd (9.7 to 13.5 s on its hold timer). ospfd reads `IFF_RUNNING`
  beside `IFF_UP`, and learns a change from an `RTNLGRP_LINK` netlink
  subscription rather than the 5 s poll. A link that loses carrier takes
  its interface down (RFC 2328 section 9.3, InterfaceDown), which kills
  its neighbors and schedules SPF. This is step 2c, below (question 7).
- **Then convergence.** The failure schedules SPF as today, through the
  RFC 8405 back-off; the new primaries replace the old, and the backups
  are computed again. RFC 5286 section 4.1 says to hold the alternate
  until the new primary is safe; the first version converges as today,
  as isis's decision 2 (question 6). isis #177 measured a micro-loop
  after its PLR converged (0.4 to 7.9 s), so the lab measures one here
  too, and step 9 follows if it shows one.

On an interface without TI-LFA, nothing is computed or installed for
routes through it.

### Per algorithm: flex-algo's step 10

Once flex-algo's calculation and labels are built (its step 5), each
algorithm N that ospfd takes part in gets its own backups, as isisd's
`Backups` with `algorithm:` (RFC 9855 section 8):

- **The graph** is N's: `Graph.from_area(algorithm: N, definition:)`
  reads through `Spf::Calculation` with N's node and link filters, at
  N's metric. The post-convergence tree, P-space and Q-space are all on
  it.
- **Node-SIDs** are N's Prefix-SIDs with N set. **Adj-SIDs** only of
  links N keeps, and only with B clear: "unprotected Adj-SIDs of the
  regular SPF", and RFC 9350 section 14.1's "MUST NOT use an Adjacency
  SID that belongs to a link that has been pruned". flex-algo.md keeps
  each pruned link per algorithm for this.
- **Only label routes.** No IP route comes from an algorithm, so an
  algorithm's backups are label routes only, and switch only when
  ospfd converges, unless question 7's answer adds a faster switch.
- `show.ti_lfa` and `show.labels` carry `algorithm` on each row. A
  repair through a router with no Node-SID for N is `no_sid`.
- The catalog gains isis's `fa_ti_lfa_constraint`, which flex-algo.md
  left waiting for TI-LFA.

## Configuration

Checked 2026-12-03 against Juniper's pages for OSPF: TI-LFA is
`post-convergence-lfa` under an area's interface, with
`node-protection` below it; `backup-spf-options` under `protocols ospf`
has `use-post-convergence-lfa`, `use-source-packet-routing`,
`maximum-labels` (2 to 5, default 3) and `maximum-backup-paths` (1 to
8, default 1). Sources: Juniper's "post-convergence-lfa (Protocols
OSPF)", "use-post-convergence-lfa (Protocols OSPF)", "Topology-Independent
Loop-Free Alternate with Segment Routing for OSPF".

ospfd takes Junos's statements:

```
set protocols ospf backup-spf-options use-post-convergence-lfa
set protocols ospf backup-spf-options use-source-packet-routing
set protocols ospf backup-spf-options maximum-labels 30
set protocols ospf area 0.0.0.0 interface eth1 post-convergence-lfa
set protocols ospf area 0.0.0.0 interface eth2 post-convergence-lfa node-protection
```

- `post-convergence-lfa` on an interface turns TI-LFA on for the
  neighbors there: link protection, or node protection with link
  fallback.
- `backup-spf-options use-post-convergence-lfa` is required with it, as
  Junos asks: a commit with an interface's `post-convergence-lfa` and
  without it is refused, by name. `use-source-packet-routing` is
  required too, and `source-packet-routing` with it: TI-LFA's repairs
  are SR labels.
- `maximum-labels`: ospfd's range is 2 to 30 and its default 30, the
  kernel's limit, where Junos's is 2 to 5 and 3. Figure 1's repair is
  four labels, so Junos's default would refuse it. Documented as
  ospfd's own (question 2).
- `maximum-backup-paths` is not taken: ospfd installs one backup per
  route, as isisd.
- Not on a virtual link: the schema has no such leaf there.

Statements go in `config/schema.rb`, so the parser, completion and help
come from it; `config/model.rb` checks them. A commit changes them
while ospfd runs, with no `policy.*` method, as flex-algo.md's question
4 answers for its own leaves.

Adj-SIDs keep B clear: ospfd does not protect them (RFC 9855 section
6.2), question 5.

## The API

Additive, listed in `api.info`, in isisd's shapes so routescope's
`TiLfa.from_isisd` reads both:

- **`show.routes`**: a route TI-LFA covers gains `backup`. An example,
  Figure 1's D under node protection of N1, with made-up Adj-SID
  labels:

  ```json
  { "address": "10.0.13.3", "interface": "eth2", "labels": [18005, 15021, 16034, 22008],
    "case": "p_and_q_apart", "protects": "node",
    "path": ["10.255.0.1", "10.255.0.3", "10.255.0.5", "10.255.0.6", "10.255.0.7"],
    "p": "10.255.0.5", "q": "10.255.0.7" }
  ```

  or `{ "ecmp": true }`, and `"fallback": true` for a link backup under
  node protection; or, in place of `backup`, `"unprotected": "no_sid"`.
  Nodes are router IDs, a network vertex by its `show.topology` id.
  A route TI-LFA does not cover has neither key.
- **`show.labels`**: the same `backup` on a Prefix-SID's label route.
- **`show.fib`**: each backup route as a row with `backup: true`, its
  state against the kernel, as routes and labels are.
- **`show.ti_lfa`**: `{ enabled, kernel, maximum_labels, areas: {
  AREA: { trees, milliseconds, protecting: [ { interface, neighbor,
  mode, protected, ecmp, fallback, unprotected: { reason: count },
  algorithm } ] } } }`. isisd's shape with `areas` for `levels`; the
  neighbor is a router ID, and on a broadcast interface the row names
  the network.
- **An event kind, `ti_lfa`**, when a protecting summary changes, with
  the summary as data. Into `api.info` and the README table.
- **ospf-cli**: a Junos form and an IOS form for the coverage and for
  a route's backup. Their names are read from Juniper's and Cisco's
  pages in PR 2a, not chosen here; the tables are ospfd's own, as
  sr-ospf.md's forms are.
- `test/support/routescope_vocabulary.rb` is refreshed when routescope
  reads these.

## The simulator

The simulator forwards nothing, so a simulated router is never a P or
Q a packet can use. It is what brings the topologies and the
behaviours to a real ospfd:

- **The topology entries** of the catalog as topology files, loaded by
  `/api/fault`, each a simulated area behind the DUT.
- **Two Adj-SIDs per adjacency**, as FRR sends: a topology key that
  makes each simulated link carry one with B set and one without, so a
  test sees ospfd pick the one without.
- **Behaviours**, as isis4r-sim's (`ISIS::Fault::BEHAVIOURS`), by
  `/api/behave`: `flap`, the simulator's hellos stopped and started;
  `stale_lsa`, a router's LSAs left as they were while its neighbors
  report it gone; `srgb_change`, a router's SRGB moved. The simulator's
  timers are threads (`REVIEW.md` item 3); these add to that stack and
  do not rewrite it.

## The fault catalog

`Fault::TI_LFA_TOPOLOGIES`, each with the RFC section it tests and the
repair that section expects, written by hand. isis's ten, as OSPF
point-to-point topologies: `ti_lfa_neighbor` (5.1), `ti_lfa_pq_node`
(5.2), `ti_lfa_p_and_q_adjacent` (5.3), `ti_lfa_figure_1` (5.4, node
N1), `ti_lfa_figure_2` (9, node R3), `ti_lfa_no_path`, `ti_lfa_ecmp`,
`ti_lfa_overload` as OSPF has it, a router-LSA with every transit link
at 0xFFFF (RFC 6987), `ti_lfa_one_way`, and `ti_lfa_too_deep`. Then
OSPF's:

- `ti_lfa_lan_link`: the primary over a broadcast network; the repair
  avoids the network vertex (RFC 5286 3.3).
- `ti_lfa_lan_node`: node protection on that network; the repair avoids
  F and the network, else the link fallback.
- `ti_lfa_lan_adj_sid`: a repair that crosses a broadcast network, by
  the LAN Adj-SID of the router past it.
- `ti_lfa_parallel_links`: two point-to-point links to one neighbor;
  the failure of one is `Ecmp` when both are primaries, else a repair
  over the other with its own Adj-SID.
- `ti_lfa_two_adj_sids`: a P with two Adj-SIDs to Q, B set and clear;
  the repair takes the clear one.
- `ti_lfa_costed_out`: the only repair uses a link at 0xFFFF;
  `costed_out`.
- `ti_lfa_inter_area`, `ti_lfa_external`, `ti_lfa_virtual_link`: the
  first version's `unprotected` reasons.

The packets at the PLR, as isis's step 6c: an IP packet, one on the
destination's Prefix-SID, an IP TTL of 1, an MPLS TTL of 1, an unknown
label, our Adj-SID to the failed link; each sent at a real PLR whose
ospfd is stopped before the link loses carrier, so what follows is the
kernel's alone.

## Tests

The tiers ospfv2 has (unit, integration, lab), named as
protocol-conventions part 10 asks when ospfv2 renames them.

- **Unit, the graph**: built from the LSAs of a simulated area, network
  vertices and their ids, parallel links, the way back, Adj-SIDs from
  extended link LSAs (point-to-point, LAN, to the DR, two with B),
  per algorithm with pruned links left out.
- **Unit, the computation**: Figure 1 and Figure 2 give the RFC's
  repairs; each catalog topology its expected repair or reason; node
  protection and fallback; `too_deep` at `maximum-labels`.
- **A property test**, isisd's: on 300 random topologies with broadcast
  networks and parallel links, for each neighbor as a link and as a
  node, forward each repair's labels hop by hop through every router's
  tables from before the failure, along every equal-cost path. It
  reaches the destination, never crosses X, never loops; with every SID
  present, every destination still reachable is protected.
- **Unit, the daemon**, on `Clock::Fake` over `Hub`: the statements
  to the backups in `Fib::Memory`, the views, the event, the commit
  refusals, a backup withdrawn with its route.
- **Unit, netlink**: a backup route's octets against iproute2's,
  captured with strace, as sr-ospf.md PR 6 did.
- **Integration, kernel**, as root: a route and its backup installed
  through ospfd's FIB in network namespaces; the far end of the link
  down; the kernel takes the backup; back when carrier returns. isis's
  `kernel_backup_test.rb` is the model.
- **Integration, FRR**, `OSPFV2_FRR=1`: the catalog's topologies on
  real routers, ospfd at every node and ospfd or FRR as the PLR; ospfd
  held to the RFC, FRR to a recorded table ("FRR 10.5.1, measured").
  FRR as the PLR where the PLR's links are point-to-point, since it
  crashes on a broadcast one; its crashes are part of the table.
- **Lab**: `test/lab/ti_lfa_test.sh` on the lab below.
- **The fault matrix** joins protocol-conventions item 3's, with the
  SR and flex-algo entries, when ospfv2 generates `docs/fault-matrix.md`;
  until then each step records FRR's answers in its test and here
  (flex-algo.md question 8's answer).

Each fix in these steps gets a test that failed before it, broken on
purpose once to watch it fail (`CLAUDE.md`).

## The lab

**`ospf-tilfa`**, in `routescope/labs/`, ospfv2's lab for testing, as
isis has `isis4r-tilfa`: `role: interop`, `tags: [ospf, sr, mpls]`.

- Six ospfd routers in a ring with a chord, one area, distinct SRGBs, a
  loopback with a Node-SID on each; one link of the ring a broadcast
  network with a third router on it, so a LAN repair runs on real
  routers.
- One FRR node in the ring on point-to-point links, TI-LFA off: a
  bystander that forwards the repairs and whose Adj-SIDs (two, B set and
  clear) ospfd's repairs use. FRR as a PLR is not in the lab: it gives
  unusable stacks and crashes on a LAN (measured above).
- An ospfv2 simulator behind one router, for `/api/fault`'s SR entries
  and the behaviours.
- Its gate checks the repairs r1 computes (one per section 5 case the
  ring gives), the kernel's backups against `show.fib`, a failover with
  a flow every 10 ms, with and without TI-LFA, carrier loss and BFD, and
  each behaviour. `ABOUT.md` holds what each measured.
- In CI, an `ti_lfa` job, loading the MPLS modules as the `sr` job
  does.

A teaching lab, as routescope's `ti-lfa` on Figure 1 for IS-IS, is not
proposed for OSPF: the IS-IS one teaches the idea, and the walkthrough
can say what OSPF adds (question 10).

## routescope

routescope's side is a spec of its own, in routescope, after ospfd's
step 2b. What it needs, from what it already does for isisd and FRR
(routescope `lib/routescope/ti_lfa.rb`):

- **OSPF routes and MPLS labels** gain the Backup column, optional as on
  `isis_routes`, from ospfd's `backup` in `TiLfa.from_isisd`'s shape.
  The Kernel check covers the backup routes, at ospfd's metric plus 100.
- **FRR's OSPF backups** from `show ip route json`'s `backupNexthops`,
  for routes of protocol `ospf`. They are display only: zebra installs
  none (measured above).
- **The map** draws a repair path, which may cross a network vertex,
  by its `show.topology` id.
- **Scenario conditions**: `ospf_backup` (as `isis_backup`), `ti_lfa`
  and `backup_used` taking OSPF nodes. **An action**: a commit of
  `post-convergence-lfa` through ospfd's `config.commit`, so a scenario
  runs the same failure with and without TI-LFA; no `policy.ti_lfa`.

## Pull requests

One topic each, in ospfv2 unless said, in this order:

1. **The graph and the computation.** `core/ti_lfa/graph.rb` with
   `from_area`, `core/ti_lfa.rb`; Figures 1 and 2, the property test,
   the graph's tests. No configuration, nothing installed.

   As built:
   - `Spf.links` gives each two-way link of an area as
     `Spf::Calculation` reads it, so the graph's trees are SPF's.
     `TiLfa::Graph.from_area` builds on it; `read_adj_sids` reads the
     extended link Adj-SIDs, B clear only; `from_instance` adds the
     Node-SIDs from the label table and our own Adj-SIDs from the
     instance.
   - Parallel point-to-point links are separate links, keyed by link
     data, and paired by the stub subnet both ends hold.
   - A failure is a set of edges, so a node failure over a broadcast
     network takes our link to the network too (question 4's answer).
     A first hop over a network is the router past it, `via` the
     network.
   - `costed_out` is checked on the repair's path, at 0xFFFF.
   - **Two bugs of the port, found by the property test with
     networks.** A network's links to its routers cost 0, so a router
     can be settled before an equal-cost parent through a network, and
     isisd's graph then drops that parent. And P-space and Q-space were
     decided in order of distance, where a router and the network
     before it tie. The graph now keeps an equal-cost parent of a node
     already settled, and decides each node after all its parents. The
     same code is in isisd's `Spf::Graph`, where a LAN's pseudonode
     links also cost 0; this pull request does not change isis.
   - Tests: `test/unit/core/ti_lfa_test.rb` (Figures 1 and 2, each case,
     each reason, networks, parallel links, and the property on 300
     random graphs with networks and parallel links) and
     `test/unit/core/ti_lfa_graph_test.rb` (LSAs, Adj-SIDs, and a ring
     of four real routers on the fake clock).
2. **Link protection**, in three, as isisd's:
   - 2a. The statements, `Backups` after each SPF, `backup` in
     `show.routes` and `show.labels`, `show.ti_lfa`, the `ti_lfa` event,
     ospf-cli's forms.

     As built:
     - `core/ti_lfa/backups.rb`, `TiLfa::Backups`, at the end of
       `Instance#compute_labels`, so after each SPF run and each label
       table. `Instance#ti_lfa=` takes `{ interfaces: { name => :link },
       maximum_labels: }`; the daemon sets it on each commit, with no
       interface restart.
     - A route is repaired toward `Route#advr`. A route whose next hops
       are partly on X is `Ecmp` before the graph is asked: a prefix two
       routers advertise at one cost has next hops the advertiser's
       vertex alone does not. A route with a next hop of ours on X with
       no gateway (our own network there) is not covered.
     - `virtual_link` is a route whose area is not the protected
       interface's: its next hop is through a virtual link.
     - The statements: `backup-spf-options` with
       `use-post-convergence-lfa`, `use-source-packet-routing` and
       `maximum-labels` (2 to 30, default 30), and `post-convergence-lfa`
       on an interface, empty. `node-protection` under it waits for step
       3. A passive interface's is a warning and protects nothing.
     - `show.ti_lfa` adds `interfaces`, the configured ones; `kernel` is
       false until 2b. The `ti_lfa` event's message names a broadcast
       interface's network by the DR's address.
     - ospf-cli: `show ospf backup coverage` and `show ospf backup spf`,
       Junos's names (Juniper's "show ospf ospf3 backup coverage" and
       "show ospf ospf3 backup spf" pages); `show ip ospf fast-reroute
       prefix-summary` and `show ip ospf rib`, IOS XE's names for OSPF's
       per-prefix LFA. Cisco's pages found do not show TI-LFA in them;
       the tables are ospfd's own, the same in both styles.
     - Tests: `test/unit/core/ti_lfa_backups_test.rb` (rings with 5.1 and
       5.2, labels in the first hop's and Q's SRGBs, the label route, the
       event, `external`, `too_deep`, a broadcast interface);
       `test/unit/daemon/ti_lfa_test.rb` (the views, a commit on and
       off, a refused commit, ospf-cli's forms); `model_test.rb`.
   - 2b. Backup routes in the kernel at the metric plus 100, the
     sysctls, `show.fib`'s rows; the netlink octets and the kernel test.

     As built:
     - `Fib::Manager` puts each `Backup` in as a second route at the
       metric plus `BACKUP_OFFSET`, 100, one next hop; with the routes it
       diffs, holds through a restart and reconciles. `backups_on` turns
       it on, as `labels_on` does label routes; the daemon sets it from
       `System#ti_lfa`, IPv4's `ignore_routes_with_linkdown` on all,
       default and each TI-LFA interface. A backup with labels needs
       `labels_on`.
     - A next hop's label in `Fib::Route` may be a stack, top first; one
       label is that label, none is nil, so a dump compares equal.
       `Fib::Netlink` sends a stack in one `MPLS_IPTUNNEL_DST`, the
       bottom-of-stack bit on the last entry, and reads it back.
     - The instance tells the FIB when a backup's next hop or labels
       change with no route or label of ours changing: a neighbor's
       SRGB moving does that. `TiLfa::Backups#installable` is what is
       compared.
     - `show.fib`: a backup row has `backup: true`, and its hops
       `labels`, a list. `show.ti_lfa`'s `kernel` is whether the FIB
       installs them. ospf-cli's kernel forms say "TI-LFA backup".
     - A commit is refused when the kernel metric leaves no room at
       plus 100.
     - Tests:
       - `test/unit/fib/netlink_test.rb`: the octets of `ip route add
         ... encap mpls 18005/17004/16002 ... metric 120`, captured
         with strace on ospflab, 2026-12-05.
       - `test/unit/daemon/ti_lfa_test.rb`: the kernel's routes,
         `show.fib`, the sysctls refused, no MPLS, the backup
         withdrawn, a backup that alone changes (sabotaged: without the
         notify it waits for the 60 s reconcile, and fails).
       - `test/unit/daemon/system_ti_lfa_test.rb`.
       - `test/integration/kernel_backup_test.rb`, as root: a route and
         its backup through `Fib::Netlink` in namespaces, the primary's
         far end down, and the kernel takes the backup within a second
         and goes back when carrier returns. With `System#ti_lfa`
         sabotaged to write 0, the kernel kept the dead route.
   - 2c. Carrier loss kills the neighbors at once: `IFF_RUNNING` and an
     `RTNLGRP_LINK` subscription, with a test that fails before it (a
     veth's far end down, the neighbor gone before the dead interval).
     Nexthop objects and a batched label swap are not built here; they
     wait for step 9 (question 7).

     As built:
     - `System#links` gives each link `running`, `IFF_RUNNING`, beside
       `up`, `IFF_UP`. The daemon runs OSPF on a link that has both. A
       link without carrier is removed as a link without `IFF_UP` is:
       `Interface#down`, RFC 2328 section 9.2's InterfaceDown, kills its
       neighbors (9.3) and SPF runs. It waits in `show.interfaces` as
       pending, "no carrier", and comes back with carrier.
     - `Daemon::LinkWatch` (`daemon/link_watch.rb`) is one thread on a
       netlink socket in `RTNLGRP_LINK`. A read with an `RTM_NEWLINK` or
       `RTM_DELLINK`, or `ENOBUFS`, posts the link check to the loop; the
       message is not decoded, `System#links` is read again. The 5 s
       poll stays. `System#watch_links` starts it, so tests pass
       `FakeSystem`, whose `carrier` stands for the kernel's message. When
       the socket cannot open, ospfd logs it once and polls.
     - This holds for every interface, with TI-LFA or not.
     - A route goes within 200 ms of the message on the fake clock, SPF's
       back-off. Within MinLSInterval of the last router-LSA (RFC 2328
       section 12.4), the new one waits, and so does the route; that is
       as before.
     - Tests:
       - `test/unit/daemon/carrier_test.rb`: the neighbor and route gone
         within 200 ms; the poll alone; carrier back; the watch let go on
         stop; `LinkWatch.link_changed?`. Sabotaged: carrier ignored, or
         no watch, each fails.
       - `test/unit/daemon/ti_lfa_test.rb`: eth1 loses carrier, and the
         route and the label route move to eth2 within a second.
       - `test/integration/kernel_backup_test.rb`, as root: a veth's far
         end down keeps `IFF_UP` and clears `IFF_RUNNING`, and the watch
         hears it within a second. Sabotaged: `running` read from
         `IFF_UP`, or the socket in no group, each fails. CI's `sr` job
         now runs this file.
3. **Node protection**, with link fallback and the broadcast rule.

   As built:
   - `post-convergence-lfa node-protection`, a flag under the
     interface's container; the model gives the interface `:node`.
   - `TiLfa::Backups`, as isisd's: the link failure is computed as
     before, and the node failure of F beside it. A route the node
     leaves unprotected takes the link's backup where there is one,
     `fallback: true`; F's own prefixes always do (`neighbor`).
   - F is the router the route's next hops on the interface lead to,
     by their gateway. A route is `Ecmp` under the node only when a
     next hop survives that does not go to F: a hop to F over another
     interface goes with it.
   - On a broadcast interface X is F and our edges to the network
     (`TiLfa#node` with `via`), RFC 5286 section 3.3. The summary has a
     row per neighbor that has routes, `neighbor` F and `network` the
     DR. A route through more than one router on the network has no
     one F: the link's backup, `fallback`, counted in the row of the
     lowest router ID among them.
   - The event's message says "(node)" and the fallback count; ospf-cli's
     coverage table gains a Fallback column, and its header no longer
     says "link protection".
   - Tests: `test/unit/core/ti_lfa_backups_test.rb` (the ring under
     node protection, a broadcast interface where only the rule keeps
     the repair off the network, a route through two routers on it, a
     neighbor over two interfaces); `test/unit/daemon/ti_lfa_test.rb`
     (by commit, the views, the event, ospf-cli, the kernel);
     `model_test.rb`. Sabotaged: the broadcast rule dropped, the
     fallback dropped, the hops to F elsewhere left out; each fails.
4. **The catalog and the simulator**: `Fault::TI_LFA_TOPOLOGIES`, the
   topology files, the simulator's two Adj-SIDs, `/api/behave` and its
   three behaviours. In two, as step 2 was:
   - 4a. The catalog, held to the computation.

     As built:
     - `lib/ospfv2/fault/ti_lfa.rb`: `Fault::TI_LFA_TOPOLOGIES`,
       seventeen entries. isis's ten, with `ti_lfa_overload` as OSPF has
       it: B's router-LSA with every link at 0xFFFF (RFC 6987), so the
       repair is `costed_out` where isis's is `no_path`. Then OSPF's
       `ti_lfa_lan_link`, `ti_lfa_lan_node`, `ti_lfa_lan_adj_sid`,
       `ti_lfa_parallel_links`, `ti_lfa_two_adj_sids`,
       `ti_lfa_costed_out`, and `ti_lfa_parallel_ecmp`, the parallel
       links' other half.
     - `Fault.ti_lfa_area` builds an entry as its routers would flood
       it: router-LSAs, network-LSAs, and the extended links' Adj-SIDs in
       `Instance#extended_links`' shape, B-set ones included. Systems
       are numbered as isis's: router ID 10.255.0.N, index N, SRGB 16000
       + 1000 N.
     - `test/unit/fault_ti_lfa_test.rb` reads each back as ospfd reads
       an area (`Graph.from_area`, `read_adj_sids`) and holds TI-LFA at
       the PLR to the entry. Sabotaged, each failed its entry: the B flag
       ignored, the broadcast rule dropped, `costed_out` off, a one-way
       link reported both ways.
     - `ti_lfa_inter_area`, `ti_lfa_external` and `ti_lfa_virtual_link`
       are reasons of a route, not of the graph: they come with 4b, where
       the simulator floods them to a real ospfd.
   - 4b. The simulator: `/api/fault` loading an entry, a second Adj-SID,
     and the route entries.

     As built:
     - The simulator's topology files have routers and point-to-point
       links in the older codec's `LSDB::Link` registry; networks,
       parallel and one-way links and MaxLinkMetric do not fit it, and
       rewriting it is `REVIEW.md`'s topic. So the simulator floods an
       entry as `Fault.ti_lfa_lsas` builds it, in the core's codec, as it
       floods a fault LSA: router-LSAs, network-LSAs, each router's Router
       Information (its SRGB), its Node-SID, and its extended links with
       their Adj-SIDs. The PLR links to the simulator at metric 1, and
       the simulator's router-LSA links back.
     - `POST /api/fault` takes a topology's name as `case`
       (`Simulator#ti_lfa_topology`). A second load flushes only what the
       new one does not send again and replaces the rest: a flush and a
       new instance at once, the receiver discards within MinLSArrival
       (RFC 2328 section 13, 5a). `GET /api/faults` lists the topologies.
     - `segment_routing: { adj_sids: 2 }` gives each simulated link end a
       second Adj-SID, B set, before its own, as FRR sends.
     - `Fault::TI_LFA_ROUTES`, `ti_lfa_inter_area` and `ti_lfa_external`:
       simulator topology files with a summary-LSA and an
       AS-external-LSA. The router under test is the PLR, TI-LFA on its
       link to the simulator, and the route is unprotected for the
       entry's reason. `ti_lfa_virtual_link` needs a transit area on the
       router under test; it is left to the FRR step, 5, whose topologies
       run in network namespaces with real areas.
     - Tests: `test/integration/ti_lfa_topology_test.rb`, the simulator
       beside the core in real time: every topology loaded in turn and
       held, from the core's own database, to its entry; the route
       entries; the clear. Sabotaged: LAN Adj-SIDs not flooded, and the
       inter-area check dropped; each failed. `server_test.rb`: the API.
       `sr_test.rb`: `adj_sids: 2`.
   - 4c. `/api/behave` and its three behaviours: `flap`, `stale_lsa`,
     `srgb_change`.

     As built:
     - `lib/ospfv2/fault/behaviours.rb`: `Fault::BEHAVIOURS`, in isis's
       shape: name, what the simulator does, RFC, what the RFC expects,
       parameters and the required ones. `Simulator#behave` runs one at a
       time; `behave_stop` ends it and undoes it. `POST /api/behave`
       takes `name` and the parameters, `POST /api/behave/stop` ends it,
       `GET /api/faults` lists them and the one running.
     - `flap`: the simulator's neighbor stopped for `down` seconds, so it
       sends nothing and the router's InactivityTimer fires (RFC 2328
       10.2, 10.3), then started for `up`, `count` times, on one thread
       as the link flap is. `down` defaults to the RouterDeadInterval and
       one HelloInterval, `up` to the RouterDeadInterval, from the hellos
       it sends.
     - `stale_lsa`: a topology router. The far end of each of its up
       links drops it from its router-LSA; its own LSAs are not sent
       again (`reoriginate` skips them) nor refreshed (the LSDB's
       `stale` set), and the simulator takes the router's flush of them
       at MaxAge (RFC 2328 14) where it would otherwise go past it (13.4).
       Its links, its LSAs and `flush_all` are refused until it stops.
       The simulator's own router is refused: stopping the neighbor is
       that case.
     - `srgb_change`: a router's RI LSA with the SRGB moved to `start`,
       100000 up by default, its size kept, inside 16 to 1048575 and off
       the SRLB (RFC 8665 section 3.2). The simulator's own router is
       allowed, so a route's out label through it moves.
     - The topology routers only, not a TI-LFA topology's: those are fault
       LSAs, flooded as built (4b).
     - Tests: `test/unit/sim/behave_test.rb`, what the simulator sends;
       `test/integration/behave_test.rb`, a router core beside it, which
       loses r1c2's route while it is stale, reads the moved SRGB and its
       out label, and loses and gets back the adjacency. `server_test.rb`:
       the API. Sabotaged, each failed a test: stale LSAs sent again,
       refreshed, or sent past their flush; the far ends kept; a stale
       router's links allowed; the RI's sequence floor dropped; hellos
       never stopped.
5. **FRR**: the topologies in network namespaces against FRR 10.2.1
   and 10.7.1, as bystander and as point-to-point PLR, their tables
   recorded; the packets at the PLR. In three, as step 4 was:
   - 5a. The namespace lab, ospfd at every system and as the PLR, held
     to the RFC.

     As built:
     - `test/support/ti_lfa_lab.rb`, `TiLfaLab`: a namespace per system
       of an entry, a veth pair per point-to-point link, a bridge in a
       namespace of its own per network, and the core in each through
       `test/support/core_runner.rb`, numbered and addressed as
       `Fault.ti_lfa_area` does. A network's DR has priority 1 and its
       other members 0. A `max_metric` router has every interface at
       65535, which gives the router-LSA RFC 6987 asks: ospfd has no
       max-metric statement. Hellos every second, dead after 10, so
       ti_lfa_too_deep's 34 routers keep their adjacencies.
     - `core_runner.rb` takes `ti_lfa` and writes each route's backup.
     - `test/integration/frr_ti_lfa_test.rb`: each entry waits until every
       adjacency is full and the PLR has a route to every loopback, then
       reads the PLR's backup twice, 3 s apart. The labels are read back
       as the routers forward them, as isis's test does: a label in a
       router's SRGB is a Node-SID, one of its Adj-SIDs an Adj-SID. The
       core is held to the entry, with 7.1's last label. ti_lfa_too_deep
       takes node protection's link fallback, through A0. In CI's
       `interop-frr` job.
     - Not on real routers: `ti_lfa_one_way`, since two routers report a
       link both ways or neither; `ti_lfa_two_adj_sids`, since ospfd sends
       one Adj-SID per adjacency (5b, with FRR as B).
     - **Found: `ti_lfa_lan_adj_sid` is `no_sid` on real ospfd routers.**
       B and D are both DROthers on M, so they stay 2-Way (RFC 2328
       10.4), and ospfd sends LAN Adj-SIDs to Full neighbors only
       (sr-ospf.md, "As built, pull request 4"). RFC 8665 7.4.2: DROthers
       "maintain 2-Way adjacency state with each other", and a router
       "MAY also advertise a LAN Adjacency SID for other neighbors (e.g.,
       Backup Designated Router, DR-OTHER, etc.)". The entry assumes B
       does. Measured 2026-12-06: B's Adj-SIDs go to A and to C, the DR.
       The owner answered question 12 yes (2026-12-06): ospfd now sends a
       LAN Adj-SID to each neighbor at 2-Way or above on a network, in its
       own pull request, and the entry gives the RFC's repair on real
       routers.
     - Sabotaged, each failed: the labels reversed; node protection
       configured as link.
   - 5b. FRR as point-to-point PLR and as a bystander, its answers
     recorded. The namespaces run the host's FRR: 10.5.1 here and in
     CI's `interop-frr` job, as isis's test records. 10.2.1 and 10.7.1
     are the labs' images, measured in the lab, step 6.

     As built:
     - `TiLfaLab.new(prefix, name, frr: [...])` runs FRR's zebra and
       ospfd on the named systems, with the same addresses, costs,
       timers, SRGB, SRLB and index as the core, each under a pathspace
       of its namespace's name. FRR's backup is read from zebra's route,
       its Adj-SIDs from its SR database. A label no router on the path
       knows is read as whose it is, `[:unknown, [:adj, PLR, neighbor]]`
       or `[:unknown, [:index, X, Y]]`, since FRR's SRLB order changes.
       An FRR PLR whose ospfd stopped reads `{ crashed: true }`.
     - Each system has an SRLB of its own, 10000 + 100 N, size 100. With
       one SRLB for all, the PLR's Adj-SID to A was also A's to D, and
       FRR's repair on `ti_lfa_ecmp` read either way by the order labels
       were handed out.
     - FRR's PLR gets `fast-reroute ti-lfa` through vtysh once it holds
       every system's Prefix-SID. With it in FRR's file, ti_lfa_overload
       had no backup in one run of seven: FRR computes backups in SPF,
       and a Prefix-SID that came after the last SPF did not bring one.
     - `frr_ti_lfa_test.rb`: `test_frr_*`, FRR as the PLR on the thirteen
       entries whose PLR is point-to-point only, held to the table
       "FRR 10.5.1, measured" gives; two bystander tests, FRR as B. On
       another FRR version they are omitted.
     - FRR's half needs MPLS in the kernel. Without it, in CI's first
       run, zebra kept the first label of each backup's stack and five
       entries read short; CI's `interop-frr` job loads `mpls_router`
       and `mpls_iptunnel` now, as the `sr` job does.
     - Sabotaged, each failed: FRR's Adj-SIDs not read (the bystander
       test); a stopped ospfd not seen (Figure 1 never settles).
     - The host's ospfd runs only with Ubuntu's AppArmor profile for it
       unloaded (`CLAUDE.md`), as CI's job does.
   - 5c. The packets at the PLR.

     As built:
     - `Fault::TI_LFA_PACKETS` (`fault/ti_lfa_packets.rb`), isis's six:
       an IP packet and one on the destination's Prefix-SID, expected to
       take the repair; an IP TTL of 1, an MPLS TTL of 1, an unknown
       label and the PLR's Adj-SID to the failed neighbor, recorded. Each
       on its own UDP source port, so an ICMP error that quotes it names
       it.
     - `TiLfaLab.new(..., sender: true)`: a host H behind the PLR, the
       PLR's kernel set as `Daemon::System#mpls` and `#ti_lfa` set it,
       and the core installing its routes, label routes and backups
       (`core_runner.rb`'s `fib` with `ti_lfa`). `test/support/frames.rb`
       sends and captures Ethernet frames through a packet socket, with
       Ruby's `Socket` alone: no gem.
     - `test/integration/kernel_ti_lfa_test.rb`, on `ti_lfa_pq_node`: the
       PLR's daemon stopped (SIGSTOP), the far end of S-F down, then
       every packet from H, captured at A and at H. In CI's
       `interop-frr` job.
     - Measured 2026-12-07 on ospflab, Linux 7.0, the same as isis's:
       - ospfd's kernel takes the backup, and the IP packet reaches A
         with B's Node-SID in A's SRGB, then D's in B's, IP TTL 63: RFC
         9855's repair.
       - The packet on D's Prefix-SID is dropped. A label route has no
         backup in the kernel ("The data plane"); the test holds it as
         a gap, and fails when the gap closes.
       - An IP TTL of 1 gets time exceeded (11/0) from S. An MPLS TTL of
         1, an unknown label, and S's Adj-SID to F are dropped, nothing
         back.
       - FRR 10.5.1 as the PLR: zebra installs one route to D and no
         backup. When the carrier goes, nothing reaches A; the IP packets
         get destination unreachable (3/0), the labelled ones nothing.
     - Sabotaged, each failed: the core's backups not installed; a label
       stack read without its bottom-of-stack bit.
6. **The lab** `ospf-tilfa`, `test/lab/ti_lfa_test.sh`, CI's job.

   As built:
   - `routescope/labs/ospf-tilfa`: isis4r-tilfa's ring, with r1-r2 a
     broadcast network, N, on a bridge in its own container, sw, and r6
     on N too. Six ospfd, f1 FRR 10.2.1 (the labs' pinned version), s1
     the simulator with t1 behind it. f1-r6 at 30 keeps r6 out of r1's
     P-space, so r1's node repairs start with f1's Adj-SID. The design
     was computed with `Core::TiLfa` on the catalog's format before the
     lab was built, and the routers gave the same.
   - Six routers, as above: r6 is the third router on N and in the
     ring. Each has an SRLB of its own, as the namespace lab does.
   - r1 gives 5.3 and 5.4, link and node protection, the fallback and
     the LAN; r6 gives 5.1. The ring gives no PQ node (5.2) at r1 or
     r6; `ti_lfa_pq_node` has it in the namespaces.
   - `test/lab/ti_lfa_test.sh` reads the labels as the routers forward
     them (`test/lab/ti_lfa_repairs.rb`), never by number: Adj-SID
     labels follow the order adjacencies come up. f1's Adj-SID in r1's
     repairs has B clear.
   - The failover counts at r3's kernel (`Icmp: InEchos`); a capture
     dropped packets on the loaded VM. With r1's ospfd stopped, the
     kernel alone carries the flow on the backup: 0 or 1 lost of 800,
     and 622 without TI-LFA. With ospfd running on a quiet network,
     3 to 10 lost, with TI-LFA or without: step 2c converges in about
     50 ms. BFD alone, 72 to 81.
   - **Found: ospfd withdraws a down interface's backups before its
     routes move.** Carrier loss takes eth1 out (2c), and TI-LFA runs
     again without it, which withdraws eth1's backups. The routes move
     only when SPF runs on r1's new router-LSA. Right after another
     change, MinLSInterval and the back-off's long delay hold that 5 s,
     and the routes stay on the dead link with no backup: 428 to 443
     lost, with TI-LFA or without. Not fixed here; its own pull
     request. The gate waits for a quiet back-off (`show.spf` `state`)
     before each failure.
   - Found: a BFD `minimum-interval` under bfdd4r's floor (300 ms) is
     taken by ospfd and refused by bfdd4r, which ospfd logs; the
     session stays down, `bfd: "down"` on a Full neighbor. Not fixed
     here.
   - The gate runs s1's three behaviours, read at r3 and r1. It does not
     send `/api/fault`'s SR entries through s1; the namespace and unit
     tests hold them.
   - CI's `ti_lfa` job runs the gate.

Then routescope's spec and its pull requests.

Later, each after the lab, each its own pull request:

7. **Inter-area and external routes**, repaired toward their ABR,
   ASBR or forwarding address, where RFC 5286 section 6.3's cases do
   not touch the area. Needs the two-area lab sr-ospf.md left open.
   Its design: `docs/design/ti-lfa-inter-area.md`, approved
   2026-12-07. 7a built: the computation and its catalog (#110). 7b
   built: the catalog in namespaces, an area per link, with FRR and
   the packets at the PLR (#113). 7c built: a second area in the lab
   `ospf-tilfa`, and its gate's cases (#120).
8. **Per algorithm**, flex-algo's step 10, after flex-algo's step 5.
   Its design: `docs/design/ti-lfa-flex-algo.md` (#122), approved
   2026-12-08. 8a built: the computation, with repairs on detection
   (#125), after flex-algo's trees moved onto SPF's schedule (#124).
   8b built: the catalog in namespaces, and the packets at the PLR
   while SPF waits (#127).
9. **Holding the alternate** (RFC 5286 section 4.1, RFC 8333's local
   convergence delay), if a lab shows a micro-loop, as isis #177's did.
   The batched label swap and nexthop objects belong here, as isis
   #177 recommends. Its design: `docs/design/ti-lfa-hold.md`. 9a,
   measuring the micro-loop, and 9c, the batch, approved by the owner
   on 2026-12-08; 9b, the hold, waits for the owner's approval of its
   revision after the third review. Its part B is faster daemon-driven MPLS failover, a
   batched label swap. **Open:** a backup for a label route that the
   kernel holds and takes alone, as it does an IP route's. Linux 7.0
   has nowhere to put one: no metric, no nexthop objects for label
   routes, and two next hops load share (measured, ti-lfa-hold.md).

`CLAUDE.md`'s "Where the work is going" gains a TI-LFA table in this
pull request, and its status moves with each step.

## Out of scope

- Protecting Adj-SIDs (RFC 9855 section 6.2) and setting their B flag.
- SRLG protection.
- TI-LFA for SRv6: SRv6 in OSPF needs OSPFv3.
- `maximum-backup-paths` above 1.
- LFA and remote LFA without SR.
- Graceful restart, which ospfd does not have.

## Open questions for the owner

Each with the recommended answer.

1. **Junos's statements.** Per-interface `post-convergence-lfa
   [node-protection]`, with `backup-spf-options use-post-convergence-lfa`
   and `use-source-packet-routing` required, as Junos has them?
   *Recommended: yes*, Junos's shape, as the sr-ospf leaves did.
2. **`maximum-labels`.** ospfd's range 2 to 30, default 30 (the
   kernel's), where Junos's is 2 to 5, default 3? *Recommended: yes*,
   documented as ospfd's own: Junos's default would refuse Figure 1's
   four labels, and isisd's limit is the kernel's.
3. **Intra-area first.** Inter-area and external routes `unprotected`
   in the first version, protected in step 7? *Recommended: yes.* RFC
   9855 keeps TI-LFA inside an area, RFC 5286 6.3 names the OSPF cases
   where it breaks, FRR protects neither, and it needs a two-area lab
   that does not exist yet.
4. **Node protection on a broadcast interface** avoids the network too,
   else falls back to the link? *Recommended: yes*, RFC 5286 3.3; a
   node repair that crosses the same LAN does not survive the failure
   of our interface.
5. **Adj-SIDs unprotected.** B stays clear, and a repair uses only
   B-clear Adj-SIDs of others? *Recommended: yes*, as isis's decision 3
   and RFC 9855 section 9.
6. **Converge at once.** No hold of the alternate in the first version,
   as isis's decision 2, though ospfd's back-off already delays SPF by
   50 ms? *Recommended: yes*; the lab measures the micro-loop isis #177
   found in isisd (0.4 to 7.9 s), and step 9 follows if ospfd has one.
7. **Carrier loss first, not 2c as isis designed it.** Step 2c here is
   carrier loss killing the neighbors at once, and nexthop objects and a
   batched label swap wait for step 9, as isis #177 recommends?
   *Recommended: yes.* Today ospfd sees only `IFF_UP`, every 5 s, so a
   lost carrier waits for BFD or the 40 s dead interval. isis #177
   measured the same gap costing labelled traffic 9.7 to 13.5 s. It
   matters more here than in isisd: per algorithm, every backup is a
   label route.
8. **FRR in the tests.** FRR 10.7.1's ospfd gives repair stacks that do
   not forward and crashes as a PLR on a broadcast link. Use FRR as a
   bystander, hold it as a point-to-point PLR to a recorded table, and
   leave it out of the lab as a PLR? *Recommended: yes.* Whether to
   report the crashes upstream is the owner's call; this spec does not.
9. **Ported code.** Copy isisd's graph and computation, as sr-ospf.md
   copied the label code, until protocol-conventions' question 5
   decides on a shared gem? *Recommended: yes.*
10. **No OSPF teaching lab.** routescope's `ti-lfa` teaches the idea on
    IS-IS; OSPF gets the testing lab only, and a section in the
    walkthrough? *Recommended: yes*; a teaching lab for OSPF later if
    the owner wants one.
11. **Per algorithm in this spec**, as step 8 after flex-algo's step 5?
    *Recommended: yes*, as flex-algo.md's question 7 answered.
12. **LAN Adj-SIDs to 2-Way neighbors** (found in step 5a). Should ospfd
    also send a LAN Adj-SID to each 2-Way neighbor on a network, the
    other DROthers, as RFC 8665 7.4.2 allows? Without one, a repair
    that must cross a network between two DROthers has no label, and
    `ti_lfa_lan_adj_sid` is `no_sid` on real routers. *Recommended:
    yes*, in its own pull request, since it changes what sr-ospf.md
    built. Whether FRR sends them is measured in 5b: FRR 10.5.1 does not.
    **Answered yes by
    the owner, 2026-12-06**; built in its own pull request.
