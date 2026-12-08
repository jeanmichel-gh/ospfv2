# TI-LFA step 8: per algorithm

Status: approved by the owner, 2026-12-08, with the recommended answer
to each open question. Step 8 of
`docs/design/ti-lfa.md`, and step 10 of `docs/design/flex-algo.md`. The
owner said "Start TI-LFA step 8" on 2026-12-08. 8a is built (#125),
and 8b (#127; the owner: "Start TI-LFA 8b", 2026-12-08); "As built", below,
says where each differs from this text.

## What step 8 is

Steps 1 to 7 protect algorithm 0: its IP routes, and the label routes
of its Prefix-SIDs. Flex-algo's step 5 (#103) gives each algorithm N
that ospfd takes part in its own tree and its own label table. Those
label routes have no backup: `flex-algo.md`, "Labels and forwarding",
says "TI-LFA backs up algorithm 0's label routes only, until step 10".

Step 8 gives each of N's label routes a backup computed under N's
constraints, and takes it on a failure, as algorithm 0's label routes
take theirs.

`ti-lfa.md`, "Per algorithm: flex-algo's step 10", sketched it. This
note fixes what the sketch left open, and how it is tested.

## What the RFCs say

- **RFC 9855 section 8.** TI-LFA for a flex-algo "MAY" be supported.
  If it is, the P-space, the Q-space and the post-convergence path
  "SHOULD" be computed on the algorithm's constrained topology, and
  the repair list "SHOULD only use Node-SIDs/Adj-SIDs bound to the
  Flexible Algorithm and/or unprotected Adj-SIDs of the regular SPF".
- **RFC 9350 section 14.1.** A router "MUST NOT use an Adjacency SID
  that belongs to a link that has been pruned" from the algorithm's
  topology. Each router that takes part "SHOULD advertise at least one
  Flex-Algorithm-specific Node-SID".
- **RFC 9350 section 13.** An algorithm computes intra-area routes
  only, until the M flag (flex-algo.md step 9). So step 8 has no
  inter-area or external case: step 7's exits do not apply.

## What exists

- `Spf::Calculation` with an `Algorithm` applies N's node filter (the
  routers that list N in SR-Algorithm), its link filter (RFC 9350
  section 13's rules on the link's attributes) and its metric, in
  `each_transit_link`. `Calculation#links`, which `TiLfa::Graph`
  reads, goes through `each_transit_link` too.
- `TiLfa::Graph.from_area` builds algorithm 0's graph from
  `Spf.links`. Its Node-SIDs come from `SrLabels#nodes`, which holds
  each router's algorithm 0 index only.
- `TiLfa::Backups` computes each TI-LFA interface's backups, for routes
  and for label routes, holds them across a failure, and takes them on
  BFD Down, the dead interval and carrier loss
  (`ti-lfa-repair-on-detection.md`, `ti-lfa-held-backups.md`,
  `ti-lfa-lsdb-first.md`). `#label_repairs` gives the repaired label
  routes to the FIB.
- `SrLabels` builds N's table from `Instance#flex_trees` and N's
  Prefix-SIDs. Each entry has `algorithm`.
- `show.ti_lfa` rows already say `algorithm: 0`.
- isisd built the same in its flex-algo step 6 (isis
  `docs/design/flex-algo.md`, "TI-LFA per algorithm"). This note
  follows it, with OSPF's networks and areas.

## The rule

For each area and each algorithm N that ospfd takes part in there, on
each interface with `post-convergence-lfa`:

### 1. The graph is N's

`TiLfa::Graph.from_instance(instance, area, algorithm:)` builds the
graph from `Calculation#links` run with N's `Spf::Algorithm`, the same
one `Instance#flex_trees` uses. So the nodes, the links and the
metrics are N's, by one code path:

- **The edges are SPF's, as SPF gives them.** The graph takes each
  directed edge `Calculation#links` returns, `[from, to, cost, link]`,
  as one edge from `from` to `to` at that cost. It adds no rule of its
  own, and drops nothing more. A link is pruned as its originator
  advertises it (RFC 9350 section 13), so one direction can be pruned
  and the other kept: with the delay metric, a link whose delay only
  one end advertises is kept in that end's direction and pruned
  (`no_metric`) in the other. The two-way check stays on the unpruned
  router-LSAs, as in N's tree (`flex-algo.md`, "Calculation").
- A router that does not take part in N is not a node.
- The metric is N's: IGP, min delay or TE metric, per direction.
- A network vertex stays, with its zero-cost links to the routers that
  take part, as in N's tree.

So N's tree and N's repairs agree on every edge, and on its direction,
by construction. A test holds them to it (below).

The post-convergence tree, P-space and Q-space are all on this graph
(RFC 9855 section 8).

### 2. The SIDs are N's

- **Node-SIDs.** A router's Node-SID for N: its Prefix-SID for
  algorithm N on a prefix with the N flag, in its SRGB. `SrLabels`
  gains `node_index(router, area, algorithm)`; algorithm 0's stays as
  it is. A repair that needs the Node-SID of a router without one for N
  is `no_sid`, the reason TI-LFA already gives (open question 2).
- **Adj-SIDs.** ospfd's Adj-SIDs are algorithm 0's and have B clear,
  the "unprotected Adj-SIDs of the regular SPF" section 8 allows. The
  graph has only N's edges, so a repair never uses the Adj-SID of a
  pruned link (RFC 9350 section 14.1). Where parallel links join two
  routers, the Adj-SID is the one of the link N keeps: the graph keys
  each edge by its link data, as today.
- **The destination's label.** The last label is the route's
  Prefix-SID for N in Q's SRGB, as RFC 9855 section 7.1 has it for
  algorithm 0. When Q is the destination, there is none.

### 3. What gets a backup

N's label routes only: no IP route comes from an algorithm. Each label
route of N whose next hops leave on a TI-LFA interface gets a backup,
keyed by its in-label, as algorithm 0's label routes are. Link and node
protection, the fallback to the link's backup, ECMP and the broadcast
case are TI-LFA's as they are: they work on whatever graph they get.

### 4. On a failure

N's label routes join algorithm 0's in `#label_repairs`. On BFD Down,
the dead interval or carrier loss, each takes its repair at once, and
keeps it until SPF moves it, as algorithm 0's does. Held backups
(`ti-lfa-held-backups.md`, `ti-lfa-lsdb-first.md`) are kept per
algorithm.

A label route has no backup in the kernel before the failure: Linux's
MPLS routes have no metric, so there is no second route to fall back
to (`ti-lfa.md`, "The data plane"). With ospfd stopped, N's traffic
through a dead link is dropped until ospfd runs. This is so for
algorithm 0's label routes today.

### 5. A held backup and N's constraints

A held backup was computed on an earlier graph of N, and encoded with
the labels of that time. While it is held, N can change under it
without its number changing: another FAD wins, ospfd stops taking
part, a router stops taking part, or a link's attributes change so that
N prunes it. The labels can change too: an adjacency comes back with
another Adj-SID, or a router on the repair moves its SRGB. A held
backup that kept pushing the Adj-SID of a link N now prunes would break
RFC 9350 section 14.1's "MUST NOT use an Adjacency SID that belongs to
a link that has been pruned"; one that kept an old label would send the
packet somewhere else, or nowhere.

So each computation checks every held backup of N, cached or being
taken as a repair, against N as it is now, in two parts.

**Its constraints and segments.**

- **N itself.** The held backup records N's winning FAD (its
  originator and its content) and that ospfd took part. If either
  changed, every held backup of N fails.
- **Each segment.** Each Adj-SID it pushes must be an edge of N's
  current graph, in the direction it is used, with the same link key.
  Each router whose Node-SID it pushes must still take part in N and
  still have a Node-SID for N. Its first hop's link must still be an
  edge.

**Its labels.** A held backup keeps its segments as identities,
`[:adj, X, Y, key]` and `[:node, X]`, beside its labels. A backup that
passes the first part is encoded again from them with the bindings of
now: each Adj-SID as its owner advertises it now; each Node-SID as its
index in the SRGB of the router that receives it, as that router
advertises it now; the destination's Prefix-SID for N in Q's SRGB now.

- If any binding is missing, the backup fails.
- If the new stack differs from the held one, the held backup takes
  the new stack. Its path and segments are unchanged, and were checked
  above; only the labels follow the bindings. If it is being taken,
  its label route is replaced with the new stack.

**A backup that fails** is dropped:

- Its route becomes `unprotected`, reason `constraints_changed`, a new
  value (additive).
- If it was not being taken, nothing else changes: the label route
  stays on SPF's next hops, which have not failed.
- If it was being taken, its label route is **withdrawn** from the
  kernel, and stays withdrawn until SPF gives it next hops again. The
  route SPF last gave goes out the failed adjacency, or may break N's
  new constraints, so it is not put back. A packet with that label is
  dropped meanwhile, as RFC 9350 section 14.1 has it for a prefix N
  cannot reach. The change that dropped the backup is an LSA change,
  so SPF is already scheduled.
- It is not computed again from the current graph: that graph is the
  one that made the interface not computed (a failed adjacency, or the
  LSDB showing the failure first), and the backup was held because of
  it.

Algorithm 0's held backups keep today's rule (open question 7).

### 6. What it costs

One graph and one set of trees per algorithm and area. ospfd takes part
in at most a few algorithms; each costs what algorithm 0's does.
`show.ti_lfa`'s `trees` and `milliseconds` count them all.

## Views and events

Additive only.

- `show.ti_lfa`: one row per interface, neighbor and algorithm, with
  `algorithm`. Algorithm 0's rows stay as they are.
- `show.labels`: a label row of N carries `backup`, `unprotected` or
  `ecmp`, as algorithm 0's does, with the same fields.
- The `ti_lfa` events (the summary after a computation, and a repair
  taken or ended): `data` gains `algorithm`, one event per algorithm.
- `ospf-cli`: `show ospf backup coverage` gains an algorithm column,
  in the Junos and IOS forms. `show ospf backup spf` names the
  algorithm on a label's backup.
- `unprotected` gains the reason `constraints_changed` (rule 5), in
  `show.ti_lfa`'s counts and on a route's or label's row.
- The README's API and event tables say so.

## Tests

### The catalog

`Fault::FLEX_ALGO_TOPOLOGIES` (`fault/flex_algo.rb`) gains TI-LFA
entries, each with the repair the RFCs expect, written by hand, and
algorithm 0's repair beside it when it differs:

- `ti_lfa_fa_constraint`, isis's `fa_ti_lfa_constraint` in OSPF: S
  protects its link to F; A to D is excluded by the FAD. N's repair
  goes by B, where algorithm 0's goes by A.
- `ti_lfa_fa_metric`: a FAD with the delay metric. The post-convergence
  path at delay differs from the one at IGP, so P and Q differ.
- `ti_lfa_fa_adj_sid`: N prunes the link that algorithm 0's repair
  takes by its Adj-SID, so N's needs another Adj-SID (P to Q, 5.3).
- `ti_lfa_fa_no_sid`: Q takes part in N but sends no Node-SID for N.
  `no_sid`, where algorithm 0 is protected.
- `ti_lfa_fa_not_taking_part`: the only repair for algorithm 0 goes
  through a router that does not take part in N. N's route is
  `no_path`.
- `ti_lfa_fa_broadcast`: the protected link is a broadcast network, in
  N, with node protection; one router on it does not take part.
- `ti_lfa_fa_one_way`: N uses the delay metric, and one link's delay
  is advertised by one end only. N keeps it in that end's direction
  and prunes it in the other. The repair uses it only in the direction
  N keeps, where algorithm 0's uses it in both.

### Unit tests

- Each entry runs as Core instances on the fake clock over a Hub, and
  the PLR's backup for N's label route is held to it, as 7a held its
  catalog. Each rule is broken once and its entries must fail: N's
  graph replaced by algorithm 0's; algorithm 0's Node-SIDs used for N;
  a pruned link's Adj-SID allowed.
- **The edges.** On each catalog topology, N's TI-LFA graph has
  exactly the directed edges and costs `Calculation#links` gives for
  N, no more and no fewer. `ti_lfa_fa_one_way` is the case where the
  two directions differ.
- **The property**, flex-algo step 5's: a FAD with metric type 0 and no
  constraints, every router taking part, gives N's label routes the
  same protection as algorithm 0's, on the 300 random topologies. What
  is compared is the decision (protected, ECMP, or the reason it is
  not) and the segments read back as identities, `[:adj, X, Y]` and
  `[:node, X]`, never the labels: N's Prefix-SIDs differ from
  algorithm 0's even on the same path.
- A failure on the fake clock: BFD Down, then carrier loss. N's label
  routes take their repairs in `#label_repairs`, and lose them when SPF
  moves them.
- **A held backup losing its constraints.** BFD Down on the protected
  link, SPF in its long wait, N's backup held and taken. Then the link
  of the Adj-SID it pushes gets a color N excludes, at its originator.
  After the next computation, no repair or backup of N pushes that
  Adj-SID, the route is `constraints_changed`, and `#label_repairs`
  has no entry for it. While SPF is still pending, the FIB
  (`Fib::Memory`) has no label route for that in-label: not the
  repair, and not SPF's last route out the failed adjacency. When SPF
  runs, the label route comes back on SPF's new next hops. The same
  with the winning FAD replaced by one with another metric type. Each
  is broken once: with the check left out, the Adj-SID is still
  pushed; with SPF's last route put back, the FIB has the failed
  adjacency's next hop.
- **A held backup's labels.** The same held and taken backup, in three
  cases:
  - A router whose Node-SID it pushes moves its SRGB.
  - The owner of an Adj-SID it pushes moves its SRLB, so the Adj-SID
    gets a new label while its adjacency stays up and the link stays
    in N.
  In both, after the next computation the backup and the FIB's label
  route carry the new labels, and the backup is still protected. With
  the re-encoding left out, the old label stays, and the test fails.
  - The adjacency of an Adj-SID it pushes goes down, and comes back
    with a new label. The computation that sees it gone drops the
    backup (rule 5: a binding is missing), and the label route is
    withdrawn. When the adjacency is back, the dropped repair is not
    restored: the label route stays withdrawn until SPF gives it next
    hops.

### In namespaces

- **The catalog on real routers.** `TiLfaLab`, ospfd at every node,
  runs the new entries, as step 5a ran algorithm 0's. N's label routes
  in the PLR's kernel are read, not computed.
- **The packets at the PLR.** This is the forwarding claim of step 8,
  so it must tell the repair taken at detection from SPF's
  convergence. The PLR runs ospfd with RFC 8405's delays held long, a
  test-only option of the core runner (initial delay 30 s), so SPF
  cannot move a route during the test; detection and the FIB still
  run. The protected link loses carrier. Then:
  - the PLR's `show.spf` says SPF is pending, not run;
  - the PLR's label route for N's label of the destination has the
    repair's next hop and stack;
  - a packet with that label, sent into the PLR, reaches the
    destination: an ICMP echo request counted by the destination's
    kernel (`Icmp: InEchos`), as the lab counts them;
  - and it is captured at the repair's first hop with N's repair
    stack, label for label.

### The container lab

`ospf-flexalgo`, flex-algo's step 8, is not built. When it is, its gate
gains a TI-LFA case for N. Step 8 adds no lab of its own (open
question 6).

## FRR

Routescope's `docs/design/protocol-conventions.md`, amendment 1, puts
FRR's work in three places. For step 8:

- **Wire interop: none.** Step 8 changes nothing on the wire. It is a
  computation, and what is installed in the kernel.
- **Mixed-vendor forwarding: none possible.** No FRR ospfd takes part
  in a flex-algorithm: `flex-algo.md`, "Measured", and amendment 1
  both say neither FRR 10.2.1 nor 10.7.1 has it in ospfd. A router that does not take part is not in N's
  topology, so FRR cannot be on N's repair path.
- **Behavioural, last: skipped.** FRR as the PLR for N cannot be run,
  for the same reason. Recorded as unverified. It is worth running once
  an FRR release has flex-algo in ospfd; the namespace lab can then
  take FRR as a node (open question 5).

## Pull requests

- **8a. The computation.** The graph per algorithm from SPF's directed
  edges, Node-SIDs per algorithm, the backups of N's label routes, the
  check of held backups against N (rule 5), `show.ti_lfa`,
  `show.labels`, the event, ospf-cli, the README. The catalog entries,
  their unit tests, the edge test, the sabotages and the property.
- **8b. Forwarding.** N's label routes in `#label_repairs` on a
  failure, with held backups. The core runner's option to hold SPF.
  The catalog in namespaces, and the packets at the PLR, delivered
  while SPF is pending.
- **8c. FRR.** Skipped, above. Nothing to build until an FRR release
  has flex-algo in ospfd.

## As built, 8a (#125)

- **Flex-algo's trees wait for SPF first (#124).** Before it, N's tree
  ran on every labels run, so a failure moved N's routes at once
  (0.25 s, measured 2026-12-08) and no repair of N was ever taken. Now
  N's trees and selection run with SPF, under RFC 8405's back-off.
- **Repairs on detection are in 8a, not 8b** (open question 4). The
  core takes N's repair on BFD Down and carrier loss, which its tests
  run, and on the dead interval, which goes the same way as BFD Down.
  The FIB installs it, as for algorithm 0. 8b keeps the
  namespace catalog, the core runner's option to hold SPF and the
  packets at the PLR.
- **Withdrawal is for a dropped repair only.** A label route of N is
  withdrawn when rule 5 drops the repair it was taking
  (`constraints_changed`). A route of N that never had a backup keeps
  SPF's last route until SPF moves it, as algorithm 0's does.
- **One event per algorithm, each told once per failure,** when it
  first repairs a label route, which may be a computation after
  algorithm 0's.
- **Rule 5 reads N as it is now,** from the LSDB, apart from the last
  SPF run's snapshot, once per computation.

## As built, 8b (#127)

- **The catalog in namespaces** is `test/integration/ti_lfa_flex_algo_test.rb`
  on `test/support/ti_lfa_flex_lab.rb`, the core at every system. S's
  backups of D's label routes, for 128 and for algorithm 0, are read
  from S's state, as S computed them from the LSAs flooded to it. A
  label route's backup is not in the kernel before a failure, so
  "read, not computed" means S's own computation, not the unit tests'.
- **The core runner hears carrier loss.** The design held SPF and let
  "detection and the FIB still run", but the core runner had no link
  watch: a lost carrier waited for the dead interval. It now takes
  ospfd's `LinkWatch` (`"link_watch": true`) and takes an interface
  out when its carrier goes (RFC 2328 section 9.2). Holding SPF is the
  runner's `spf` option, which it already had.
- **The packet test** runs on `ti_lfa_fa_constraint`. Every system's
  kernel forwards labels, not only S's, so the echo goes the whole way;
  and reverse path filtering is off, since nothing routes back to H.
  S's label route for D's 128 SID becomes `as to 21103 via B`; five
  echoes reach D (`Icmp: InEchos`), each seen at B with `[21103]`; and
  S's SPF has not run.
- **Sabotages.** Without the link watch, S's label route still points
  out the dead link and the test fails; so it does with the flex repair
  never taken, and the catalog with the links' attributes left out.
- **Time.** The seven entries and the packet test took 182 s on
  ospflab, 2026-12-08; the packet test alone 69 s, most of it S's held
  SPF converging at the start. They run in `interop-ti-lfa`'s `flex`
  part.

## Open questions for the owner

Each has a recommended answer.

1. **One knob, or one per algorithm?** Junos's `post-convergence-lfa`
   is per interface. *Recommended: no new knob.* An interface with
   `post-convergence-lfa` protects every algorithm ospfd takes part in,
   as isisd's `ti_lfa` does.
2. **A router with no Node-SID for N.** Fall back to its algorithm 0
   Node-SID, or `no_sid`? *Recommended: `no_sid`.* Section 8 asks for
   SIDs "bound to the Flexible Algorithm". An algorithm 0 Node-SID
   would carry the packet on algorithm 0's path from there, outside
   N's constraints.
3. **Adj-SIDs.** Use ospfd's one B-clear Adj-SID per adjacency for
   every algorithm, on N's links only? Or send Adj-SIDs per algorithm?
   *Recommended: the one, on N's links only.* Section 8 allows
   "unprotected Adj-SIDs of the regular SPF". Adj-SIDs per algorithm
   are an extension of RFC 8665's that no peer we have sends.
4. **Repairs on detection for N.** Take N's repairs on BFD Down, the
   dead interval and carrier loss, as algorithm 0's label routes do?
   *Recommended: yes, in 8b.* Without it, N's traffic waits for SPF,
   up to RFC 8405's long delay.
5. **FRR.** Skip stage 4 until an FRR release has flex-algo in ospfd?
   *Recommended: skip, and record it.*
6. **The container lab.** Leave the lab case to flex-algo's own lab,
   when it is built? *Recommended: yes.* Adding N to
   `ospf-tilfa` would prune FRR's f1, which cannot take part, and
   every repair of r1's goes through f1: N's would all be `no_path`.
7. **Algorithm 0's held backups.** Should the segment check of rule 5
   apply to algorithm 0's held backups too? A held backup of algorithm
   0 can push the Adj-SID of a link that went away while it was held.
   *Recommended: not in step 8.* It changes algorithm 0's behaviour,
   which steps 1 to 7 hold, and deserves its own note and tests. A
   follow-up after 8a.
