# TI-LFA step 8: per algorithm

Status: draft, for the owner's approval. Step 8 of
`docs/design/ti-lfa.md`, and step 10 of `docs/design/flex-algo.md`. The
owner said "Start TI-LFA step 8" on 2026-12-08.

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

- A router that does not take part in N is not a node.
- A link pruned by N's rules is not an edge, in either direction.
- The metric is N's: IGP, min delay or TE metric (`flex-algo.md`,
  "Calculation").
- A network vertex stays, with its zero-cost links to the routers that
  take part, as in N's tree.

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

### 5. What it costs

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

### Unit tests

- Each entry runs as Core instances on the fake clock over a Hub, and
  the PLR's backup for N's label route is held to it, as 7a held its
  catalog. Each rule is broken once and its entries must fail: N's
  graph replaced by algorithm 0's; algorithm 0's Node-SIDs used for N;
  a pruned link's Adj-SID allowed.
- **The property**, flex-algo step 5's: a FAD with metric type 0 and no
  constraints, every router taking part, gives N's label routes the
  same backups as algorithm 0's, on the 300 random topologies.
- A failure on the fake clock: BFD Down, then carrier loss. N's label
  routes take their repairs in `#label_repairs`, and lose them when SPF
  moves them.

### In namespaces

- **The catalog on real routers.** `TiLfaLab`, ospfd at every node,
  runs the new entries, as step 5a ran algorithm 0's. N's label routes
  in the PLR's kernel are read, not computed.
- **The packets at the PLR.** `kernel_ti_lfa_test.rb` sends a packet
  with N's label for the destination while ospfd runs and the
  protected link loses carrier. It is captured at the repair's first
  hop with N's repair stack. This is the forwarding claim of step 8.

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

- **8a. The computation.** The graph per algorithm, Node-SIDs per
  algorithm, the backups of N's label routes, `show.ti_lfa`,
  `show.labels`, the event, ospf-cli, the README. The catalog entries,
  their unit tests, the sabotages and the property.
- **8b. Forwarding.** N's label routes in `#label_repairs` on a
  failure, with held backups. The catalog in namespaces, and the
  packets at the PLR.
- **8c. FRR.** Skipped, above. Nothing to build until an FRR release
  has flex-algo in ospfd.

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
