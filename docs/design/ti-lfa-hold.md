# TI-LFA step 9: holding the repair, and label routes in the kernel

Status: approved by the owner, 2026-12-08: 9a, 9b and 9c, and the nine
open questions as recommended, after the owner's third review (the
last section). The owner
said "both" on 2026-12-08: holding the alternate, and a label route's
backup in the kernel. Step 9 of
`docs/design/ti-lfa.md`. 9a is built, 2026-12-09: "9a, measured",
below. 9b is built, 2026-12-09: "9b, as built", below. 9c is built,
2026-12-09: "9c, measured", below.

## What step 9 is

Two parts, each its own pull requests:

- **A. Holding the repair.** After SPF moves the routes away from a
  failed link, ospfd installs them at once. A neighbor that has not
  converged yet may still send the traffic back: a micro-loop. RFC 5286
  section 4.1 and RFC 8333 hold the repair a while longer instead.
- **B. Faster daemon-driven MPLS failover.** An IP route's backup sits
  in the kernel, and the kernel takes it alone when carrier goes. A
  label route has none: ospfd swaps it. This part says what the kernel
  allows, measured, and makes ospfd's swap faster. A backup the kernel
  holds for a label route stays open.

## What the RFCs say

Read on 2026-12-08 from rfc-editor.org.

- **RFC 5286 section 4.1.** "A router MUST limit the amount of time an
  alternate next-hop is used after the primary next-hop has become
  unavailable." Its Figure 5: S's new primary N2 was not loop-free
  before the failure, so "if S starts using N2 as soon as S can compute
  and install its new primary, it is probable that N2 will not have yet
  installed its new primary next-hop". So "an implementation SHOULD
  continue to use the alternate next-hops for packet forwarding even
  after the new routing information is available". It ends:
  - "a. if the new primary next-hop was loop-free prior to the topology
    change, or
  - b. if a configured hold-down, which represents a worst-case bound on
    the length of the network convergence transition, has expired, or
  - c. if notification of an unrelated topological change in the
    network is received."
- **RFC 8333 section 5.3.** The delay is for "a single local link
  failure". The router "SHOULD implement logic to correlate the
  protocol messages (LSP/LSA) received during the SPF scheduling period"
  to decide that, independent of their order. Otherwise "the regular IP
  convergence MUST be used".
- **RFC 8333 section 5.4.** After SPF, on a single local link-down,
  "an update of the RIB and the FIB MUST be delayed for
  ULOOP_DELAY_DOWN_TIMER ms". "If a new convergence occurs while
  ULOOP_DELAY_DOWN_TIMER is running, ULOOP_DELAY_DOWN_TIMER is stopped,
  and the RIB/FIB SHOULD be updated as part of the new convergence
  event." It "SHOULD only be done for a non-urgent convergence ... or
  when the traffic is protected by FRR".
- **RFC 8333 sections 4, 6 and 8.** Local only: "it ... does not
  require interoperability". It avoids loops between the PLR and its
  neighbors, not remote ones (6.2). Link-down only; link-up is not
  covered (8). The timer "should be set according to the maximum IGP
  convergence time observed in the network" (8).
- **RFC 9855 section 1** keeps a TI-LFA repair "until the IGP
  convergence at the PLR is fully achieved", and points at RFC 8333 for
  the micro-loops convergence may cause.

## What ospfd does today

- At detection (carrier, BFD Down, the dead interval) ospfd takes the
  repair for each route through the failed adjacency, IP and label,
  algorithm 0 and each flexible algorithm
  (`ti-lfa-repair-on-detection.md`, `ti-lfa-flex-algo.md`).
- SPF runs after RFC 8405's delay, 50 ms when quiet. Its routes go to
  the kernel at once, and the repairs end. Until then a route still out
  of the failed interface keeps its backup (`ti-lfa-held-backups.md`).
- The kernel takes an IP backup alone when carrier goes: the backup is
  a second route at the metric plus 100, with
  `ignore_routes_with_linkdown`. A label route is swapped by ospfd, one
  netlink request each.

Whether ospfd makes a micro-loop has not been measured. isis #177
measured one for isisd after its PLR converged: 0.4 to 7.9 s
(`ti-lfa.md`, "Step 2c, measured"). The `ospf-tilfa` lab's failover
lost 3 to 5 packets of 800 on a quiet network (its `ABOUT.md`), on a
ring where the new primary was loop-free before the failure.

## Measured: the kernel

On ospflab, 2026-12-08: Linux 7.0.0-43, iproute2 6.19.0. In network
namespaces, under `vm-lock shared`. The scripts were in this session's
scratchpad. Two namespaces joined by two veth pairs, toB1 and toB2, and
a third as a host sending frames.

| What | Result |
| --- | --- |
| A label route on a nexthop object, `ip -f mpls route add 100 nhid 1` | refused: "Unknown attribute" |
| An IP nexthop object with an MPLS encap | accepted |
| A label route with two next hops, both up, 200 packets of one flow (one source, one destination, ports varied) | 205 frames on toB1, 4 on toB2: one path by hash. ECMP, not a primary and a backup |
| The same, toB1 without carrier | 0 on toB1, 202 on toB2: the kernel marks the next hop `linkdown` and skips it |
| An IP route at metric 20 and its backup at 120, toB1 without carrier, `ignore_routes_with_linkdown` | the primary marked `dead linkdown`; local and forwarded lookups take the backup |
| 1000 label routes replaced through ospfd's `Fib::Netlink`, one request each, three runs | 12.7, 9.5, 7.3 ms |
| The same 1000 in one batch, two datagrams, one ack asked for the batch (the first probe) | 0.6, 2.0, 0.6 ms |
| 5000 label routes, one by one / batched with one ack | 55.2, 42.6, 47.0 ms / 5.0, 3.3, 2.5 ms |
| 5000 in six datagrams sent at once, an ack asked for each message | `recvfrom` failed with ENOBUFS: the replies overran the socket's receive buffer |
| An ack asked for each message, each datagram's replies read before the next is sent: 1000 label routes, one by one / batched, three runs | 7.3, 7.4, 7.2 ms / 2.5, 2.7, 2.6 ms |
| The same, 5000 label routes | 37.4, 36.2, 37.6 ms / 11.5, 12.5, 11.6 ms |
| 10000 IP routes on one nexthop group, moved by one `ip nexthop replace` | 5.1, 6.7, 4.9 ms, of which a fork and exec cost 0.6 to 0.9 ms |

Not measured here: IP routes replaced one by one through ospfd's
netlink. isis #177 measured 0.9 to 1.7 s for 10000 in isisd.

What follows from it:

- **A label route cannot hold a backup that the kernel takes alone.**
  It has no metric, so not two routes as IP has. It refuses nexthop
  objects. Two next hops are load sharing, so the backup would carry
  traffic before any failure.
- **ospfd's swap is the cost to cut.** One request per label route
  costs 7 to 13 ms per thousand. A batch with an ack per message, its
  replies drained per datagram, costs about a third of that. The first
  probe's tenth asked one ack for the whole batch, which 9c will not
  do (below). These are probe numbers; 9c measures its own code.
- **Replies must be drained as they come.** An ack per message, sent
  all at once, overran the receive buffer at 5000 messages.

## Part A: holding the repair

### When

After an SPF run whose only change, against the database the previous
SPF run used, is one local failure. ospfd decides it as RFC 8333
section 5.3 asks: by correlating what changed, "independent of the
order of reception".

- **Against the previous SPF's database.** Each SPF run keeps, per
  area, the live LSAs it ran on, by reference (LSAs are immutable
  bytes). The next run compares the database it runs on against that
  one. Nothing is collected from the moment of detection: the far
  end's LSA can come before our detection, and it counts the same.
- **Routing content, not instances.** An LSA whose new instance has the
  same routing content is no change: a refresh, a new sequence number
  or checksum, its age. The content compared:
  - a router-LSA: its options bits that SPF reads (V, E, B, Nt) and its
    links, each by type, ID, data and metric (and TOS metrics);
  - a network-LSA: its mask and its attached routers;
  - summary and external LSAs: their prefix, metric, forwarding address
    and type;
  - an extended link LSA or ASLA: per link, its Adj-SIDs and attributes;
    an extended prefix LSA: its Prefix-SIDs; an RI LSA: SR-Algorithm,
    SRGB, SRLB and FADs.
- **The single failure.** The changes must be exactly these, per link
  within each LSA, nothing more:
  - in our router-LSA, the failed link removed (or its network, on a
    broadcast link), and nothing else;
  - in the neighbor's router-LSA, its link to us removed (absent from
    the database yet is fine: it may not have arrived), and nothing else;
  - on a broadcast network we left, its network-LSA without us, or the
    neighbor without it;
  - the extended link LSAs and ASLAs of the removed links, gone.

  With node protection, the neighbor and all its links to us. A
  router-LSA that removes the failed link and also changes another
  link's metric is two changes: no hold.

Anything else is "an unrelated topological change" (RFC 5286 4.1 c).
Then there is no hold: the routes go to the kernel at once, as today.

### Which routes

This is ospfd's policy, per route, from RFC 5286 section 4.1, which
decides per next hop. RFC 8333 section 5.4 delays the whole update,
"the RIB and the FIB", for a single local link-down; ospfd does not
(question 4).

Each route that SPF moves and that is on a repair now: an IP route
whose repair the kernel or ospfd took, and a label route of any
algorithm whose repair ospfd took. For each:

- **The new primary was loop-free before the failure:** install it now
  (RFC 5286 4.1 a). Loop-free is RFC 5286's Inequality 1 (section 1,
  used in 3.1) on the previous SPF's database: Distance_opt(N, D) <
  Distance_opt(N, S) + Distance_opt(S, D), for each new first hop N.
- **Otherwise:** the new primary is staged, and the repair is kept.

Routes with no repair taken go to the kernel at once.

### How the hold ends

The hold has a staged primary per held route, from the SPF run that
started it. Ending it never installs a staged primary that something
since may have made wrong.

- **The delay runs out** (RFC 5286 4.1 b): nothing has changed since
  the SPF run, or the hold would have ended another way. Every staged
  primary is installed, in one pass.
- **Anything else changes:** an LSA change that is not this failure, a
  second local failure, a commit that changes TI-LFA, the delay or SR.
  The hold stops waiting for its delay, and the staged primaries are
  dropped, not installed. The change triggers SPF, as today (RFC
  8405). Release follows that SPF run's result for the new topology,
  as RFC 8333 section 5.4 says: "the RIB/FIB SHOULD be updated as part
  of the new convergence event". Until it runs, each held route is
  checked, as held backups are (`ti-lfa-held-backups.md`):
  1. a flexible algorithm's label route whose repair rule 5 of
     `ti-lfa-flex-algo.md` drops is withdrawn. Rule 5's withdrawal
     comes first: no fallback is tried for it;
  2. a repair still valid (its interface up, its first hop not failed)
     stays: the route stays on it;
  3. a repair not valid, and a **safe fallback**: the route takes it
     (below);
  4. neither: the route is withdrawn from the kernel until a fresh SPF
     run gives it routes.

  A safe fallback is a next hop known not to send the traffic back to
  us. It is one of:
  - a next hop the route had before the failure and still has, alive:
    an equal-cost survivor, which was forwarding the traffic already;
  - a next hop of the staged primary that passed the loop-free check of
    "Which routes" (RFC 5286 Inequality 1 on the previous SPF's
    database), alive.

  A next hop being alive is not enough. In Figure 5, N2 is up and
  still sends D's traffic back to S until N2 converges; it failed the
  loop-free check, so it is never a fallback, and the staged primary
  through it is never one either.

  **The proof must hold for the topology now, not only the previous
  SPF's.** Both kinds of fallback are proved by Inequality 1 on the
  previous SPF's database. (An equal-cost survivor N meets it there:
  Distance_opt(N, D) is Distance_opt(S, D) less the cost of S's link to
  N.) RFC 5286 section 3.1 guarantees that condition "will not result
  in a loop after a link failure"; it says nothing of another change.
  So the proof is kept only while every change since that SPF run
  removes links at S, and nothing else:
  - S's own links, in S's router-LSA, or S on a broadcast network;
  - a neighbor's link to S, in its router-LSA, or S in a network-LSA.

  Such a removal keeps Inequality 1 true. N's shortest path to D does
  not go through S (else N's distance to D would be at least
  Distance_opt(N, S) + Distance_opt(S, D)), so removing S's links leaves
  Distance_opt(N, D) as it was; and removing links can only make
  Distance_opt(N, S) and Distance_opt(S, D) longer. Any other change,
  even a removal elsewhere, can move N's path through S: a metric raised
  on N's path to D, a link on it gone, a node gone. Then the proof is
  void. The comparison is the one "When" uses, by routing content and
  per link, against the previous SPF's database.

  ospfd does not prove it again on the new database: that is a reverse
  SPF from N, and the fresh SPF run is already scheduled. With the
  proof void, the route has no safe fallback: check 4, withdrawn until
  that run.

  When that SPF runs, its routes go to the kernel as today. Whether
  they are held again is decided afresh: a second failure is not a
  single local failure, so no hold.
- **The repair alone fails** (its interface or first hop goes, or rule
  5 drops it), with no other change yet: the same four checks, for
  that route. A failure at S removes only S's links, so the fallbacks'
  proof still holds. The failure will change LSAs and trigger SPF; the
  other held routes follow the rule above when it does.

The case the first review named: a second failure takes down the
first hop of a staged primary. The staged primary is dropped; the
route stays on its repair if the repair survives, else on a safe
fallback, else is withdrawn, until the SPF run for the new topology.
The case the second review named: in Figure 5 the repair through N1
fails while N2 is up and still routes D through S. N2 is no safe
fallback, so D's routes are withdrawn until SPF runs.
The case the third review named: a fallback stays up while an
unrelated change moves its path to D through S. The change voids the
proof, so the route takes no fallback; if its repair also fails, it is
withdrawn until SPF runs.

The adjacency coming back is an LSA change: the hold ends that way.
Link-up is never held (RFC 8333 section 8).

### What is held, and where

The routing table takes SPF's new routes at once. Summaries, NSSA
translation and BGP-LS read it, and other routers' convergence must not
wait on ours (question 6). Only the FIB keeps the repair. `Backups`
already keeps a taken repair for a route until SPF moves it
(`#repairs`, `#label_repairs`, `#flex_repairs`). The hold keeps it
after SPF too, for the held routes, and the FIB manager installs the
repair in place of the staged primary until the hold ends.

### Configuration

Junos has `[edit protocols ospf spf-options microloop-avoidance
post-convergence-path] delay milliseconds` (its OSPFv2 page, read
2026-12-08). It is segment routing micro-loop avoidance. For each
network event, local or remote, link down, link up or metric change,
the router installs a path of SIDs for the delay, then the plain route.
Junos says to configure it on every router, beside TI-LFA. Its page
gives no range and no default; its example uses 60000.

For a local link down at the PLR, the SID path Junos installs is the
post-convergence path, which is what TI-LFA's repair is. So step 9 is
that statement's local case. Remote events and link up are not built
(question 2). The statement:

```
set protocols ospf spf-options microloop-avoidance post-convergence-path delay 5000
```

Off when absent. The range is 100 to 60000 ms (question 3).

### What it shows

- `show.ti_lfa` gains `hold`: `{ until:, routes:, failure: }` while a
  hold runs, else nil. `routes` counts the held routes per algorithm.
- The `ti_lfa` event gains two `repair` forms: `{ held: true, routes:,
  until:, algorithm: }` when SPF runs and the hold starts, and `{ ended:
  true, reason:, routes:, algorithm: }`, where reason is `delay`,
  `change`, `failure`, `repair` or `config`. Additive: the forms of
  today stay.
- ospf-cli: `show ospf backup coverage` names the hold and its time
  left. Both the Junos and IOS forms.
- `show.timers` lists the hold's timer.

## Part B: faster daemon-driven MPLS failover

The deliverable is faster label route failover driven by ospfd. A
backup that the kernel holds and takes alone, as it does for IP, stays
open: the measurements show Linux 7.0 has nowhere to put one, and the
owner's original request for it is recorded as open in `ti-lfa.md` and
`CLAUDE.md`.

The measurements leave four options.

1. **A batched swap (the deliverable).** At detection, and at a hold's
   end, the FIB manager sends every label route of the change as one
   batch. In the probe, with an ack per message, 1000 label routes went
   in 2.5 to 2.7 ms against 7.2 to 7.4 ms one by one. How a batch that
   is not wholly applied is recovered is below.
2. **Nexthop objects for IP routes.** The kernel already takes IP
   backups on carrier alone. Nexthop objects would make ospfd's own
   moves faster: BFD Down, the dead interval, the end of a hold. One
   replace moved 10000 routes in about 5 ms. But it changes how every
   IP route is installed, dumped and reconciled. Not in step 9
   (question 5).
3. **A two-next-hop label route.** Measured above: load sharing. No.
4. **Pop to IP and look up again,** so the IP route's kernel backup
   serves. It drops the labels below the top, breaks TTL as the
   destination's Prefix-SID carries it, and needs the destination's
   prefix in the IP table. Not measured. No.

So a label route still needs ospfd at a failure: with ospfd stopped,
labelled traffic waits, as `kernel_ti_lfa_test.rb`'s GAPS says. Step 9
does not close that gap.

### A batch, and what it leaves uncertain

netlink(7): "Netlink is not a reliable protocol." An acknowledgement
is asked with NLM_F_ACK; "the kernel tries to send an NLMSG_ERROR
message for every failed packet"; and if the socket buffer is full
"the message will be dropped and the kernel and the user-space process
will no longer have the same view of kernel state. It is up to the
application to detect when this happens (via the ENOBUFS error
returned by recvmsg(2)) and resynchronize."

So:

- **Every message asks for an ack** (NLM_F_ACK on each, not only the
  last as the probe did). Each message's outcome is then its own reply:
  an ack (error 0) or an error. A batch is closed when every sequence
  number of it has a reply.
- **The installed state advances per reply.** The FIB manager moves an
  entry to installed only on its own ack, as it does today per request
  (`Manager#apply_label`). An error marks it failed and retried, as
  today.
- **Uncertain entries.** An entry is uncertain when its outcome is not
  known: its datagram's send failed (earlier datagrams may have been
  applied), the receive returned ENOBUFS, or no reply came within a
  bound (one second). The manager then stops trusting its memory of
  every entry of the batch: it reads the label table back
  (`dump_labels`), sets its installed state from what the kernel holds,
  and runs `sync` against the routes it wants now, not the ones of the
  batch. That is the same resynchronisation `reconcile` does every 60
  s, done at once.
- **Chunks, their replies drained.** Replies to a batch of N messages
  are N acks. Sent all at once, 5000 overran the receive buffer
  (measured above). So a batch goes as datagrams of at most 60 KB, and
  each datagram's replies are read before the next is sent. ENOBUFS is
  then the exception, and is handled as an uncertain batch.
- **The read-back has a deadline too.** `dump_labels` reads until the
  kernel's NLMSG_DONE. It gets the same bound as the acks (one second),
  and an ENOBUFS during it counts as a failure. A read-back that does
  not finish leaves the batch's entries uncertain. The manager then
  sends every label route it wants as a replace (a replace of a route
  already right changes nothing), and logs it. Deletes wait: a label
  route the manager is not sure it put there is not deleted until a
  read-back completes. The read-back is tried again on the retry timer
  (5 s), and `reconcile` every 60 s, until one completes.
- **Timing.** 9c measures its own batch, with an ack per message and
  the replies drained, against one by one, before and after; the probe
  numbers above are not its measure.

## Tests

- **Unit, fake clock.**
  - A catalog entry for RFC 5286 Figure 5 (`ti_lfa_rfc5286_figure_5`):
    S, E, D, N1, N2. S to E, E to D, N2 to S at 1; S to N1, N1 to D, N2
    to D at 10. S protects its link to E. S's new primary for D is N2,
    which was not loop-free before; N1 is the LFA.
  - The hold starts after SPF, holds D's IP and label routes on the
    repair, and ends at the delay.
  - **The correlation**, against the previous SPF's database: the far
    end's router-LSA before our detection, and after it; a refresh of
    an unrelated LSA in the window (still a hold); a router-LSA that
    removes the failed link and changes another link's metric (no
    hold).
  - **The ends.** Another LSA change, a commit, the repair's own
    interface: none installs a staged primary. A second failure that
    takes out the staged primary's first hop: the route stays on its
    repair, or is withdrawn when the repair died too, until the next
    SPF run, whose routes then go in. A flexible algorithm's held label
    route whose repair rule 5 drops is withdrawn, as rule 5 says, even
    when a safe fallback exists.
  - **The repair fails, N2 alive.** In Figure 5, during the hold, S's
    link to N1 goes, while N2 is up and its route to D still goes
    through S. D's IP and label routes are withdrawn, not sent to N2,
    until S's next SPF run. With an equal-cost survivor instead (a
    variant with two links S to N1), the route takes the survivor.
  - **The fallback stays up, its path changes.** A variant of Figure 5
    where D's route has a safe fallback through a neighbor X. During
    the hold, X's router-LSA raises the metric of X's link towards D,
    so X's shortest path to D now goes through S; X stays up. Then the
    repair's link fails. D's routes are withdrawn, not sent to X, until
    S's next SPF run. The control: with no change at X, only a second
    failure at S, the route takes the fallback through X.
  - A route whose new primary was loop-free before is not held: a
    variant where N2's metric to D makes it loop-free.
  - Two failures in one SPF window: no hold.
  - Each rule broken once must fail its test: the loop-free check left
    out; the unrelated change ignored; a staged primary installed on a
    second failure; refreshes counted as changes; a live next hop taken
    as a fallback without the loop-free check; a fallback taken after a
    change not at S.
- **The batch.** On a fake netlink socket, then in namespaces:
  - 1000 label routes swapped in one batch, read back;
  - a failed replacement between successful ones (a next hop on an
    interface that does not exist): the others installed, that one
    failed and retried, the installed state matching the kernel;
  - a missing completion reply (the fake socket withholds the last
    ack): the manager reads the label table back and syncs, and its
    installed state matches the kernel's;
  - a failed send after an earlier datagram went: the same;
  - ENOBUFS on a receive: the same;
  - a missing dump completion (the fake socket withholds NLMSG_DONE of
    the read-back): after the deadline the manager replaces every label
    route it wants, deletes nothing it is unsure of, logs it, and reads
    back again on the retry timer; once a read-back completes, its
    installed state matches the kernel's.
- **The micro-loop in namespaces, 9a.** Figure 5 on real routers
  (`TiLfaLab`), a flow from a host behind N2 to D, every 10 ms. Proof
  of a loop, not only loss:
  - S's state shows the repair taken, then S's SPF run;
  - N2's state, read after S's SPF run, still has D through S;
  - an identified probe (its UDP source port, as the catalog's packets
    are named) captured on S-N2 in both directions, with its TTL lower
    the second time;
  - loss counted at D (`Icmp: InEchos`).

  Two runs: natural convergence, recorded; and a **controlled N2
  delay**, N2's RFC 8405 initial delay held at 2 s (the core runner's
  `spf` option; FRR's `timers throttle spf` when N2 is FRR), which
  makes the loop repeatable. The controlled run is the regression case
  (question 7).
- **With the hold, 9b.** The same two runs: no probe crosses S-N2 in
  both directions, and no more loss than the repair alone, while S's
  SPF has run and the hold runs.
- **The packets.** During the hold a labelled echo for D, sent into S,
  leaves by N1 with the repair's stack, and reaches D.

## FRR

Routescope's `protocol-conventions.md`, amendment 1, in its order:

- **Wire interop: none.** The hold is local (RFC 8333 section 4): no
  LSA, TLV or bit changes. The batch is between ospfd and its kernel.
- **Mixed-vendor forwarding.** FRR as N2 in Figure 5, the neighbor that
  converges late. That is the case the hold is for: a slow neighbor of
  another vendor. The namespace test runs it with N2 as FRR 10.5.1, on
  every pull request, as the mixed TI-LFA tests run.
- **Behavioural, last: none to compare.** FRR 10.5.1's ospfd has no
  local convergence delay. Its binary has no microloop or
  convergence-delay statement, only LDP-sync's holddown (read on
  ospflab, 2026-12-08). Nothing to hold FRR to. Recorded, so a later
  FRR that adds one shows.

## Pull requests

- **9a. The micro-loop, observed.** Figure 5 in the catalog; the
  namespace test, natural and with the controlled N2 delay, ospfd alone
  and with FRR as N2, proving the loop as above. In CI's namespace gate
  (`interop-ti-lfa`). No change to ospfd.
- **9b. The hold.** Part A: the snapshot and the correlation, the
  per-route check, the ends, the statement, `show.ti_lfa`, the event,
  ospf-cli, the README. The unit tests; the namespace test, now held to
  "no loop".
- **9c. Faster MPLS failover.** Part B: the batch in `Fib::Netlink`,
  its recovery in the FIB manager, at detection and at a hold's end;
  its tests.

## 9a, measured

Built: `ti_lfa_rfc5286_figure_5` in the catalog,
`test/support/micro_loop_lab.rb` and
`test/integration/micro_loop_test.rb`, in CI's `interop-ti-lfa`:
ospfd as N2 in its `core` part, FRR as N2 in `mixed`. No change to
ospfd.

On ospflab, 2026-12-09, at 023e812 plus this branch: Linux
7.0.0-43, six CPUs, under `vm-lock shared`. Six routers in network
namespaces, every one installing its routes and label routes in its
kernel, every core one with `link_watch` as ospfd has it. H, behind
N2, sends 600 UDP probes to D, one every 10 ms, each named by its
source port. 1.5 s in, E's end of S-E goes down, so S loses carrier.
Times are in ms from that moment.

What the lab found first: **the loop is in label routes.** With SR,
N2 puts D's traffic in D's Prefix-SID in S's SRGB (17003), and S
forwards it by its label route, not its IP route. S's label route
goes from "swap to 18003 out toE" to the repair "swap to N2's Adj-SID
to D out toN2" at detection, then to "swap to 20003 (D in N2's SRGB)
out toN2" at S's SPF. N2's route for 20003 still swaps to 17003 back
to S until N2 runs its SPF. The probe's MPLS TTL falls by one at each
router, so a looping probe crosses S-N2 63 times and dies: each one is
lost, not late. The lab reads S's forwarding from the route the flow
takes (the label route here), and a crossing from S to N2 counts
toward a loop only when it is not on the repair's labels. The repair's
own hairpin (N2, S, then back to N2 with N2's Adj-SID) is not a loop,
and is not counted.

The repair's first hop is N2: TI-LFA follows the post-convergence path
(RFC 9855 section 5), not the LFA N1, so N1 carried no probe in any
run.

**The controlled run.** N2's RFC 8405 initial and short delays at
2 s. Five runs (three with the script, two as the test):

| Run | Repair | S's SPF route | N2 converged | Looped | Loop window | Lost |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 8 | 56 | 2007 | 195 | 59 to 1998 | 195 |
| 2 | 5 | 55 | 2006 | 195 | 61 to 2001 | 195 |
| 3 | 9 | 54 | 2003 | 196 | 57 to 2007 | 196 |
| test | 6 | 53 | 2009 | 195 | 61 to 2001 | 196 |

(One run of the first batch is left out: it ran before the lab read S's
label route.) Every run proves the loop as the design asks: S's kernel
took the repair, then its SPF's route; N2's kernel still sent D
through S at its first sample after; and probes crossed S-N2 both ways,
not on the repair, TTL 63 at S, 62 at N2, 61 at S again. Every probe
sent between S's SPF and N2's was lost. Question 1's condition holds:
9b may start, on the owner's word.

**Natural convergence, ospfd as N2.** Six runs, RFC 8405's defaults
everywhere (50 ms initial):

| Run | Repair | S's SPF route | N2 converged | Looped | Lost |
| --- | --- | --- | --- | --- | --- |
| 1 | 7 | 59 | 59 | 1 | 2 |
| 2 | 3 | 54 | 57 | 0 | 0 |
| 3 | 6 | 55 | 56 | 0 | 0 |
| 4 | 4 | 52 | 55 | 0 | 0 |
| 5 | 12 | 58 | 59 | 0 | 0 |
| test | 6 | 52 | 58 | 1 | 2 |

S and N2 hear the failure within a millisecond of each other (S at
carrier, N2 from S's router-LSA, flooded at once) and wait the same
50 ms. So N2 converged 0 to 6 ms after S. In two runs of six, one probe
was sent into that gap and looped until it died. The other lost probe
of those runs was on S-E when it went down. On a quiet network of
ospfd routers the window is a few ms. It grows with anything that
makes N2 slower than S: a back-off already raised, a larger database,
a slower router, a neighbor of another vendor.

**FRR as N2.** FRR 10.5.1's ospfd at N2, the core at the other five,
the same flow and failure. AppArmor's `ospfd` profile was unloaded on
ospflab for these runs, on the owner's word (CLAUDE.md, "AppArmor").

The controlled run, N2's "timers throttle spf 2000 2000 5000", four
runs (three with the script, one as the test):

| Run | Repair | S's SPF route | N2 converged | Looped | Loop window | Lost |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 8 | 54 | 2015 | 196 | 58 to 2007 | 197 |
| 2 | 1 | 54 | 2016 | 196 | 62 to 2012 | 197 |
| 3 | 7 | 56 | 2014 | 197 | 54 to 2014 | 198 |
| test | 9 | 59 | 2023 | 196 | 66 to 2016 | 197 |

The same loop as with ospfd: TTL 63, 61, 59 at S, 62, 60 at N2, 63
crossings. The lost probe more than the looped ones was on S-E when it
went down.

FRR 10.5.1's ospfd took signal 11 in `ospf_lsa_install`, during its
first database exchange, whenever "timers throttle spf" was in its
startup configuration here: four runs of four. Set with vtysh once
the area is up, as the lab now does, it never crashed. Recorded, not
chased.

Natural convergence, FRR's defaults, six runs (five with the script,
one as the test):

| Run | Repair | S's SPF route | N2 converged | Looped | Lost |
| --- | --- | --- | --- | --- | --- |
| 1 | 5 | 55 | 13 | 0 | 1 |
| 2 | 4 | 55 | 14 | 0 | 0 |
| 3 | 5 | 53 | 16 | 0 | 1 |
| 4 | 5 | 53 | 16 | 0 | 0 |
| 5 | 6 | 54 | 13 | 0 | 0 |
| test | 5 | 52 | 18 | 0 | 0 |

FRR's N2 converged 13 to 18 ms after the failure, about 40 ms before
S's SPF: it ran its SPF sooner than ospfd's 50 ms. So N2 already sent
D's traffic straight to D when S's route changed, and no probe looped.
Each lost probe was on S-E when it went down. With FRR as N2 the
natural window is closed, because N2 is faster than S. A slower N2
opens it, as the controlled run shows.

FRR as the PLR on Figure 5 (`test_frr_ti_lfa_rfc5286_figure_5`): no
backup, twice, as on `ti_lfa_p_and_q_adjacent`, the same case.

**What it says of the delay (question 3).** The loop lasts as long as
N2 converges after S: here 0 to 6 ms naturally with ospfd as N2, none
with FRR, which converged first, and 2 s whenever N2's
SPF waits 2 s. RFC 8333 section 8 sets the delay from the slowest
router. isis #177 measured up to 7.9 s with isisd. 9a's numbers do not
narrow the recommended 100 to 60000 ms range. A delay of 100 ms would
cover the natural runs here with a margin of more than ten times. A
neighbor whose SPF runs at RFC 8405's long delay (5 s by default) needs
more than 5 s.

## 9b, as built

Part A as specified, in `core/ti_lfa/hold.rb` (the correlation, the
failure, the hold), `Instance` (the snapshot, the decision, the ends)
and `TiLfa::Backups#apply_hold` (the four checks). Where the build
departs from the text, or settles what it left open:

- **No `repair` reason.** "How the hold ends" says a repair failing
  alone does not end the hold: that route is checked again and the
  others wait for the LSA change that follows. So a hold ends by
  `delay`, `change`, `failure` or `config` only.
- **The failure's link is kept with the failed adjacency.** An
  interface that loses carrier is gone from the instance by the time
  SPF runs. `failed_adjacencies` now keeps its address, mask and DR
  (`link`), which the correlation reads.
- **The equal-cost survivor.** A next hop that was loop-free and is on
  the new path is always TI-LFA's repair itself: it is in P- and
  Q-space and needs no label. So a safe fallback other than the repair
  is the same neighbor on another link. The test has X on two links
  from S, as the design's "two links S to N1".
- **A failed repair outlives the delay.** A held route whose repair
  failed during the hold is not let go when the delay runs out: its
  staged primary was not loop-free, and no SPF run has seen the
  failure. It stays on its fallback or withdrawn until the next SPF
  run; the other held routes take their staged primaries. `show.ti_lfa`
  then shows the hold `ended`, reason `delay`, with those routes. The
  window is real when no LSA of ours says the failure at once: the
  router-LSA waits for MinLSInterval, and a link with no Adj-SID has no
  extended link LSA to flush (the owner's review of #131).
- **"Repair over" waits for the hold.** The `ended` event of
  `ti-lfa-repair-on-detection.md` is not told while a hold exists; the
  hold's own `ended` event says it.
- **A neighbor's extended link LSA for its link to us** counts as a
  removal at S: it goes with the link.

Measured on ospflab, 2026-12-09, `micro_loop_test.rb`, ospfd at every
node, S's delay 3 s, 800 probes, times in ms from the failure:

| Run | Repair | S's route moves | N2 converged | Looped | Lost |
| --- | --- | --- | --- | --- | --- |
| N2 held 2 s, S holds | 20 | 3063 | 2017 | 0 | 1 |
| natural, S holds | 4 | 3055 | 57 | 0 | 0 |
| N2 held 2 s, no hold (9a) | 10 | 55 | 2010 | 195 | 195 |

The one probe lost with the hold was on S-E when it went down. S's SPF
ran at 52 to 60 ms in each, and the kernel kept the repair until the
delay.

Found, not fixed: `EventLoop#run_until` on the fake clock spins for
ever when its timeout is not a multiple of its step and the float
sum falls short of it (`advance` of a few ulps leaves the clock where
it was). The tests here use whole steps.

## 9c, measured

Built: `Fib::Netlink#label_batch`, and the FIB manager sending each
sync's label changes as one batch and its label deletes as another,
with the recovery of "A batch, and what it leaves uncertain". Every
netlink read now has a deadline, one second: `collect` (requests and
dumps) and the batch's acks. A reply late past it is told apart from a
later request's by its sequence number. The IP routes still go one by
one. Nothing here is specific to detection or to a hold's end: both
change routes, and every route change runs the manager's sync, which
batches what it sends. 9b's hold ends the same way.

Tests:

- `test/unit/fib/netlink_batch_test.rb`, over a fake netlink socket
  with a kernel's label table behind it (`test/support/fake_netlink.rb`):
  1000 changes of every kind, batched and one by one, give the same
  results, the same messages and the same table; each datagram is sent
  with every earlier reply read; a refused label among others; a
  missing ack, ENOBUFS and a failed second send make the batch
  uncertain; a request whose ack never comes and a dump whose
  NLMSG_DONE never comes time out; a late reply is not taken for the
  next request's.
- `test/unit/fib/label_batch_manager_test.rb`, the manager on the fake
  clock: changes and deletes as two batches; a refused label retried
  alone; an uncertain batch read back and synced; an uncertain delete
  batch; a read-back that does not finish (every wanted label route
  replaced, none deleted, read back again on the retry timer); a
  reconcile ends the uncertainty; a backend with no batch, one by one.
- `test/integration/netlink_test.rb`, in a real kernel: the same 1000
  changes, one by one and then batched from the same table, give the
  same outcomes and the same `ip -M route show`.

From the owner's review of #130, 2026-12-09, two fixes, each with
tests that failed before it:

- **A dump that is not whole is no read-back.** A dump whose
  NLMSG_DONE carries an error, or with a part flagged NLM_F_DUMP_INTR
  (the table changed while it was read; docs.kernel.org, netlink
  introduction, "Dump consistency"), now raises. The manager stays
  uncertain and deletes nothing, so a label route the dump left out
  cannot drop out of its inventory. Tests: an interrupted dump and a
  failed one refused; over `Fib::Netlink` and the fake socket, a
  delete batch whose send fails, then an interrupted read-back: no
  label route deleted until a clean read-back, then every unwanted
  one.
- **The deadline is checked before every read**, not only when the
  socket is empty. Before, replies to other requests arriving without
  end kept a request waiting past it. Test: a missing ack amid a
  steady stream of other replies, for a request, a batch and a dump.

Each rule was broken once and its tests failed: no deadline on a read
(four tests), no read-back after an uncertain batch (three), deletes
while uncertain (one), a replace of a gone route not sent again as an
add (two), datagrams sent before the earlier replies were read (two).

**Timing.** On ospflab, 2026-12-09, at 64e93b4 plus this branch:
Linux 7.0.0-43, six CPUs, Ruby 3.3.8, under `vm-lock shared`, the VM
shared with other sessions (load average 1.6). A namespace with two
veths, `net.mpls.platform_labels` 100000. N label routes on one
interface replaced by routes on the other, through `Fib::Netlink`,
timed from the first encoding to the last ack, then read back and
checked. Five runs each, in ms
(`test/support/label_batch_bench.rb`):

| Label routes | master, one by one | 9c, one by one | 9c, batched |
| --- | --- | --- | --- |
| 1000 | 7.2, 8.7, 7.5, 8.0, 7.4 | 5.6, 5.4, 4.7, 5.1, 5.0 | 5.2, 4.6, 5.5, 4.6, 3.8 |
| 5000 | 34.6, 35.8, 36.5, 35.1, 35.8 | 24.7, 26.9, 25.4, 27.4, 26.1 | 23.4, 22.3, 21.2, 23.1, 22.0 |

What the numbers say:

- **The batch takes about 40 % off master's swap**, not the probe's
  two thirds. The probe sent bytes encoded beforehand; ospfd encodes
  each label route in Ruby, and reads one datagram per ack (an ack per
  message, as the design requires). Measured inside a batch of 1000:
  encoding 1.2 to 2.0 ms, sending and reading the acks 2.2 to 3.8 ms.
  The bare send and receive syscalls alone, with no Ruby around them,
  took 1.5 to 2.4 ms.
- **Most of the gain reaches the one-by-one path too.** The first
  batch measured was no faster than master: 8.1 to 10.6 ms per 1000,
  and one by one slowed to 10 to 17 ms, because the deadline added a
  `poll` before every read. Two changes made both paths faster: a read
  that tries the socket first and waits only when nothing is there
  (the kernel answers while the request is being sent, so the ack is
  usually there), and an encoder of one `pack` per attribute (3 µs a
  label route before, 1 µs after; the iproute2 octets in
  `test/unit/fib/netlink_test.rb` unchanged). What the batch adds on
  top is one send per datagram rather than one per label route: by
  the medians, 0.4 ms at 1000 (8 %) and 3.8 ms at 5000 (15 %).
- **A thousand label routes now move in about 5 ms**, the time the
  labelled traffic of a failure waits on ospfd once its decision is
  made.

## Open questions for the owner

Each has a recommended answer.

1. **What 9a must show before 9b.** `ti-lfa.md` made step 9 depend on a
   lab showing a micro-loop; the first draft let 9b go ahead without
   one. *Recommended: 9b starts only once 9a has observed a loop, as
   defined above, in the controlled-delay run.* The natural runs are
   recorded, not required: ospfd's back-off may well converge N2 in
   time. If even the controlled run shows no loop, step 9 stops there
   and 9a reports why. 9a's numbers then guide the delay of question 3.
2. **Only the local case of Junos's statement?** *Recommended: yes.*
   Junos's mechanism covers remote events and link up with SID paths
   at every router. That is a larger step: a post-convergence path per
   prefix for any change. The local case reuses TI-LFA's repair. The
   statement is accepted, and `show` says local link down only.
3. **The delay's range and default.** *Recommended: 100 to 60000 ms,
   no default: off unless set.* RFC 8333 section 8 sets it from the
   slowest router's convergence; 9a's measurements guide the value to
   configure. isis #177's micro-loop lasted up to 7.9 s; Junos's
   example uses 60000.
4. **Per route, not the whole FIB.** *Recommended: per route,* ospfd's
   policy from RFC 5286 4.1, which decides per next hop: routes with no
   repair and routes whose new primary was loop-free go at once. RFC
   8333 section 5.4 delays both the RIB and the FIB; ospfd departs from
   it there, and says so in its docs.
5. **Nexthop objects in step 9?** *Recommended: no.* The kernel
   already takes IP backups alone on carrier. Nexthop objects speed up
   ospfd's own IP moves, at the cost of a new way to install, dump and
   reconcile every route. Their own spec, if a lab shows the time.
6. **The routing table at once, the FIB held.** *Recommended: yes,*
   another departure from RFC 8333 section 5.4. An ABR's summaries and
   BGP-LS read the routing table, and other routers should not wait on
   our hold. `show.routes` gives SPF's routes; `show.ti_lfa` and
   `show.labels` say which are held on a repair.
7. **Where the regression runs.** *Recommended: the namespace gate,*
   CI's `interop-ti-lfa`, in step 9, with the controlled N2 delay, so
   it repeats. Not `ospf-tilfa`'s container gate: its ring has no
   Figure 5 neighbor, so nothing would be held.
8. **Part B's deliverable.** *Recommended: faster daemon-driven MPLS
   failover,* the batch and its recovery. A kernel-resident backup for
   label routes stays open, with the measurements that show why.
9. **A held repair after an unrelated change.** *Recommended: as
   today.* A TI-LFA repair is also proved on the database before the
   failure, so the third review's argument reaches it as well. But
   `ti-lfa-held-backups.md` (approved) already keeps a taken repair
   until the next SPF run, whatever else changes, and for IP routes the
   kernel holds the backup alone. The hold changes nothing there: check
   2 keeps the repair exactly as ospfd does today. Withdrawing a valid
   repair on any change would lose traffic on every unrelated LSA in
   the window. If the owner wants it, it is its own change to the
   held-backups rule, for held routes and the rest alike.

## From the review of 2026-12-08

The owner's review of the draft at 6023f5e asked for changes. Each
finding was read against the RFC text, netlink(7) and the code before
this revision.

1. **P1, ending the hold could install a stale primary.** Agreed. The
   draft installed every staged primary on any end, including a second
   failure that kills a staged primary's first hop. RFC 8333 section
   5.4 says the RIB and FIB "SHOULD be updated as part of the new
   convergence event", that is, from the next SPF run, not the last.
   "How the hold ends" now drops staged primaries on any end but the
   delay, keeps a valid repair until the next SPF run, falls back to a
   live primary, else withdraws, and keeps rule 5's withdrawal.
2. **P1, a partial netlink batch.** Agreed. netlink(7) says netlink is
   not reliable and that a full receive buffer drops replies (ENOBUFS),
   after which the application must resynchronise. The draft's probe
   asked one ack for the whole batch, which says nothing of the
   messages before it. Now: an ack per message, installed state per
   reply, and a read-back of the label table on any uncertainty. Tests
   for a failed replacement among successes, a missing reply and a
   failed send are added.
3. **P2, correlation across the whole SPF window.** Agreed. The draft
   collected changes from detection, so the far end's LSA arriving
   first, or a refresh, would have been misread. RFC 8333 section 5.3
   asks for a decision "independent of the order of reception". Now:
   against the database the previous SPF used, by routing content, per
   link. ospfd keeps no such snapshot today; 9b adds it.
4. **P2, 9a must prove a loop.** Agreed. Loss at D also happens while
   a repair is installed. 9a now records the repair taken, S's SPF run,
   N2 still through S, and one probe crossing S-N2 both ways; and adds
   the controlled N2 delay for a repeatable case. The acceptance rule
   is question 1.

The owner's decisions on the questions, as the review recommends: the
hold local, per route, off unless configured, the RIB at once (now
described as ospfd's policy from RFC 5286, departing from RFC 8333
section 5.4); the delay guided by 9a; nexthop objects out of step 9;
the Figure 5 regression in the namespace gate; and Part B's deliverable
faster daemon-driven MPLS failover, with the kernel-resident backup
left open. Questions 4, 6, 7 and 8 are reworded to match.

Where this revision does not simply follow the review: none of the
four findings is disputed. Two notes. The review's "retry by sequence
number" covered only error replies; with an ack on every message, a
missing reply is the only uncertainty left, and it is handled by
reading the kernel back, not by guessing. And a bug found while
checking finding 2, not fixed here: `Fib::Netlink#collect` waits on
`recv` with no timeout, so a reply that never comes would block the
event loop today, batch or not. 9c bounds it.

## From the owner's second review, 2026-12-08

The owner reviewed this design at 3840d5c, approved 9a, and asked for
two clarifications before approving 9b and 9c. Each was read against
the RFCs and the code first.

1. **9b, which primary may be a fallback.** Agreed. The revision let a
   route fall back to "a primary from the last SPF run whose next hops
   are all alive". For a held route that is the staged primary, and in
   RFC 5286's Figure 5 its first hop N2 is alive while still sending
   the traffic back to S: section 4.1's whole point. Now a fallback
   must be safe: an equal-cost next hop the route had before the
   failure, or a new next hop that passed the loop-free check. Else
   the route is withdrawn until a fresh SPF run. Rule 5's withdrawal
   comes first. A test with the repair failing while N2 still routes
   through S is added.
2. **9c, bound the recovery, and measure the real batch.** Agreed on
   both. `dump_labels` reads until NLMSG_DONE with the same unbounded
   `recv` as `collect`, so a read-back could hang as an ack could. It
   now has the same deadline, and what follows a read-back that does
   not finish is defined: replace all wanted, delete nothing uncertain,
   read back again. A test withholds the dump's completion. On the
   timing: the 0.6 to 2.0 ms was the one-ack probe. This session
   re-ran the probe with an ack per message, the design's batch:
   - sent all at once, 5000 messages overran the receive buffer
     (ENOBUFS), the failure the first review predicted, now measured;
   - with each datagram's replies drained before the next send, 1000
     label routes took 2.5 to 2.7 ms against 7.2 to 7.4 ms one by one,
     and 5000 took 11.5 to 12.5 ms against 36.2 to 37.6 ms.

   So the batch saves about two thirds, not nine tenths, and it must
   drain replies per datagram. The design now says both. 9c still
   measures its own code before and after, as the review asks.

Nothing in this review is disputed.

## From the owner's third review, 2026-12-08

The owner reviewed this design at 62143c5 and approved 9c's design:
the read-back's deadline, its recovery and its test, and the
re-measured batch. 9c still measures its own code. One clarification
was asked for 9b.

1. **9b, a fallback's proof after a second change.** Agreed. Both
   kinds of fallback are proved by Inequality 1 on the previous SPF's
   database, and RFC 5286 section 3.1 guarantees it only "after a link
   failure". An unrelated change can move the fallback neighbor's path
   through S while the neighbor stays up. "How the hold ends" now keeps
   the proof only while every change since that SPF run removes links
   at S, which keeps Inequality 1 true, as shown there. Anything else
   voids it: with its repair gone, the route is withdrawn until a fresh
   SPF run. A regression is added: the fallback stays up, its path
   changes.

One point beyond the review: the same argument reaches the repair
itself, which `ti-lfa-held-backups.md` already keeps until the next SPF
run. The hold does not change that. Question 9 asks whether it should.

## Proposed: opaque changes and the hold (question 10)

From the review of #133, 2026-12-10. **Proposed, not approved.** No
code changes until the owner answers.

### What ospfd does today

"When" counts opaque routing content as a change: an extended link
LSA's Adj-SIDs and attributes, an extended prefix LSA's Prefix-SIDs,
and an RI LSA's SR-Algorithm, SRGB, SRLB and FADs. So any such change
since the previous SPF run is "an unrelated topological change" (RFC
5286 section 4.1 c), and the hold does not start.

An opaque LSA runs no SPF unless flex-algo reads it (`lsdb_changed`).
So a change that came well before the failure is still in the next
run's comparison. In `micro_loop_test.rb` FRR as N2 sent such an LSA
during setup, and the hold ended as `other_changes` twice in CI on
2026-12-09. #133 made the lab run SPF before the cut. On a real router
the same LSA would still stop the hold.

### What the RFCs say

- RFC 5286 section 4.1 (read in `specs/`): the alternate SHOULD stop
  being used "if notification of an unrelated topological change in
  the network is received" (c). It does not say whether a SID change
  is topological.
- RFC 8333 section 5.3, "Local Events" (not in `specs/`; read on
  rfc-editor.org for this proposal): an implementation "SHOULD
  implement logic to correlate the protocol messages (LSP/LSA) received
  during the SPF scheduling period". If the change is "a single local
  link failure", the router MAY delay; "otherwise, the regular IP
  convergence MUST be used". It does not mention SIDs or opaque LSAs.
- RFC 9350 section 13 (not in `specs/`; read on rfc-editor.org) defines
  how an algorithm's paths are computed. It says nothing about a
  definition or attribute that changes, so it is not cited for this.

### The proposal

Classify each opaque change, instead of counting all of them:

1. **It changes an algorithm's topology:** a FAD, a router's
   SR-Algorithm, or a link's attributes that an algorithm reads. That
   algorithm's held routes are not held. Algorithm 0's routes are held
   if algorithm 0 reads none of it.
2. **It changes a held repair's labels:** an SRGB or SRLB, a
   Prefix-SID, or an Adj-SID that a held repair's label stack uses
   (P's or Q's Node-SID, the destination's Prefix-SID, an Adj-SID on
   the repair path). That route is not held. Its repair is not valid.
3. **Anything else:** for example the Prefix-SID of a prefix no held
   repair uses. It is not topological. The hold starts, if the failure
   is otherwise the only change.

Class 1 and 2 decide per route. The hold then starts with the routes
that remain. "When" already compares snapshots, not arrivals, so the
order in which the two ends' LSAs arrive does not matter. That stays
true, and a test checks it in both orders.

*Recommended: approve the three classes, per route.* The simpler
alternative is to keep today's rule (any opaque change stops the whole
hold), which is safe but loses the hold to changes that cannot affect
it.

### Tests, if approved

- Unit, on `Correlation` and a hold: one case for each class, each
  failing before. Class 2 with a repair whose stack uses the changed
  SID, and one whose stack does not.
- Both orders of arrival: the far end's LSA before our detection, and
  after it.
- Namespace, in `micro_loop_test.rb`: N2's Prefix-SID moved before the
  cut, without the lab's SPF run. Whether that SID is in S's repair
  stack decides class 2 or 3. The test must read the stack first and
  say which case it is.
