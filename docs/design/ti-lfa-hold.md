# TI-LFA step 9: holding the repair, and label routes in the kernel

Status: a draft for the owner's approval. No code until it is
approved. The owner said "both" on 2026-12-08: holding the alternate,
and a label route's backup in the kernel. Step 9 of
`docs/design/ti-lfa.md`.

## What step 9 is

Two parts, each its own pull requests:

- **A. Holding the repair.** After SPF moves the routes away from a
  failed link, ospfd installs them at once. A neighbor that has not
  converged yet may still send the traffic back: a micro-loop. RFC 5286
  section 4.1 and RFC 8333 hold the repair a while longer instead.
- **B. Label routes in the kernel.** An IP route's backup sits in the
  kernel, and the kernel takes it alone when carrier goes. A label
  route has none: ospfd swaps it. This part says what the kernel allows,
  measured, and how the swap gets faster.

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
| The same 1000 in one batch, two datagrams, one ack asked | 0.6, 2.0, 0.6 ms |
| 5000 label routes, one by one / batched | 55.2, 42.6, 47.0 ms / 5.0, 3.3, 2.5 ms |
| 10000 IP routes on one nexthop group, moved by one `ip nexthop replace` | 5.1, 6.7, 4.9 ms, of which a fork and exec cost 0.6 to 0.9 ms |

Not measured here: IP routes replaced one by one through ospfd's
netlink. isis #177 measured 0.9 to 1.7 s for 10000 in isisd.

What follows from it:

- **A label route cannot hold a backup that the kernel takes alone.**
  It has no metric, so not two routes as IP has. It refuses nexthop
  objects. Two next hops are load sharing, so the backup would carry
  traffic before any failure.
- **ospfd's swap is the cost to cut.** One request per label route
  costs 7 to 13 ms per thousand. A batch costs about a tenth of that.

## Part A: holding the repair

### When

After the SPF run that follows a local failure, if that failure is the
only change. ospfd decides it as RFC 8333 section 5.3 asks, from the
LSAs that changed between the failure and the SPF run, whatever their
order:

- our router-LSA, with the failed link gone or its network gone;
- the neighbor's router-LSA, with its link to us gone;
- on a broadcast network, its network-LSA, without us or without the
  neighbor;
- the extended link LSAs and ASLAs of that link, gone.

Anything else in the window is "an unrelated topological change" (RFC
5286 4.1 c). Then there is no hold: the routes go to the kernel at
once, as today. The failure is one adjacency: the link, or with node
protection the neighbor and its links to us. Two failures in the
window are not "a single local link failure", so no hold.

### Which routes

Each route that SPF moves and that is on a repair now: an IP route
whose repair the kernel or ospfd took, and a label route of any
algorithm whose repair ospfd took. For each, the new primary is
checked before the hold:

- **The new primary was loop-free before the failure:** install it now
  (RFC 5286 4.1 a). Loop-free is RFC 5286's Inequality 1 (section 1, used in 3.1)
  on the graph before the failure: Distance_opt(N, D) <
  Distance_opt(N, S) + Distance_opt(S, D), for each new first hop N.
- **Otherwise:** keep the repair until the hold ends.

Routes with no repair taken go to the kernel at once. RFC 8333 delays
the whole update. RFC 5286 decides per next hop, and RFC 8333 itself
says the delay is for traffic "protected by FRR". So only protected
routes wait.

### Until when

The hold ends, and every held route takes its new primary, on the
first of:

1. the delay, the configured hold-down (RFC 5286 4.1 b; RFC 8333's
   ULOOP_DELAY_DOWN_TIMER);
2. an LSA change that is not this failure (RFC 5286 4.1 c; RFC 8333
   5.4: "the RIB/FIB SHOULD be updated as part of the new
   convergence");
3. another local failure;
4. the repair itself failing: its interface or first hop goes, or rule
   5 drops a flexible algorithm's repair (`ti-lfa-flex-algo.md`);
5. a commit that changes TI-LFA, the delay, or SR.

The adjacency coming back during the hold is case 2: its LSAs change.
Link-up is never held (RFC 8333 section 8).

### What is held, and where

The routing table takes SPF's new routes at once. Summaries, NSSA
translation and BGP-LS read it, and other routers' convergence must not
wait on ours. Only the FIB keeps the repair. `Backups` already keeps a
taken repair for a route until SPF moves it (`#repairs`,
`#label_repairs`, `#flex_repairs`). The hold keeps it after SPF too, for
the held routes, and the FIB manager installs the repair in place of
the new primary until the hold ends. Then one pass installs the new
primaries.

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

## Part B: label routes in the kernel

The measurements leave four options.

1. **A batched swap (recommended).** At detection the FIB manager sends
   every label route of the failure in one netlink batch, with one ack
   asked, then reads the errors. The same at the end of a hold. 1000
   label routes went in 0.6 to 2.0 ms against 7 to 13 ms. A failed
   message in a batch comes back as an error with its sequence number;
   the manager retries that one alone and logs it.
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
does not close that gap. It records it with the reason measured.

## Tests

- **Unit, fake clock.**
  - A catalog entry for RFC 5286 Figure 5 (`ti_lfa_rfc5286_figure_5`):
    S, E, D, N1, N2. S to E, E to D, N2 to S at 1; S to N1, N1 to D, N2
    to D at 10. S protects its link to E. S's new primary for D is N2,
    which was not loop-free before; N1 is the LFA.
  - The hold starts after SPF, holds D's IP and label routes on the
    repair, and ends at the delay. Each end case once: another LSA, a
    second failure, the repair's own interface, a commit.
  - A route whose new primary was loop-free before is not held: a
    variant where N2's metric to D makes it loop-free.
  - Two failures in one SPF window: no hold.
  - A flexible algorithm's label route is held as algorithm 0's.
  - Each rule broken once must fail its test: the loop-free check left
    out; the unrelated change ignored; the FIB installing the new
    primary during the hold.
- **The FIB.** The batch on `Fib::Memory`, and its encoding against
  iproute2's, as `netlink_test.rb` does. In namespaces: 1000 label
  routes swapped in one batch, read back.
- **The micro-loop in namespaces, first.** Figure 5 on real routers,
  ospfd everywhere (`TiLfaLab`), a flow of echoes from a host behind
  N2's far side to D, every 10 ms, counted at D (`Icmp: InEchos`), S's
  link to E losing carrier. Run before part A is built, so the loss is
  recorded (question 1). Then with the hold: no more loss than the
  repair alone, while S's SPF has run and the hold runs.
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

- **9a. The micro-loop, measured.** Figure 5 in the catalog, the
  namespace test with the loss recorded, ospfd alone and with FRR as
  N2. No change to ospfd.
- **9b. The hold.** Part A: the correlation, the per-route check, the
  ends, the statement, `show.ti_lfa`, the event, ospf-cli, the README.
  The unit tests, and the namespace test held to "no more loss than the
  repair".
- **9c. The batched swap.** Part B, option 1: the FIB manager and
  `Fib::Netlink`, at detection and at a hold's end, with the namespace
  test of 1000 routes.

## Open questions for the owner

Each has a recommended answer.

1. **Measure first?** `ti-lfa.md` made step 9 depend on a lab showing a
   micro-loop. *Recommended: 9a measures it on Figure 5, ospfd and FRR
   as N2, before 9b.* If ospfd shows none, the hold is still built:
   FRR or a slower router as N2 can make one, and RFC 5286 4.1 asks for
   it. 9a's numbers then set the default delay of question 3.
2. **Only the local case of Junos's statement?** *Recommended: yes.*
   Junos's mechanism covers remote events and link up with SID paths
   at every router. That is a larger step: a post-convergence path per
   prefix for any change. The local case reuses TI-LFA's repair. The
   statement is accepted, and `show` says local link down only.
3. **The delay's range and default.** *Recommended: 100 to 60000 ms,
   no default: off unless set.* RFC 8333 section 8 sets it from the
   slowest router's convergence. isis #177's micro-loop lasted up to
   7.9 s; Junos's example uses 60000.
4. **Per route, not the whole FIB.** *Recommended: per route,* as RFC
   5286 4.1 decides per next hop: routes with no repair and routes whose
   new primary was loop-free go at once. RFC 8333 delays the whole FIB
   update but scopes the delay to protected traffic.
5. **Nexthop objects in step 9?** *Recommended: no.* The kernel
   already takes IP backups alone on carrier. Nexthop objects speed up
   ospfd's own IP moves, at the cost of a new way to install, dump and
   reconcile every route. Their own spec, if a lab shows the time.
6. **The routing table at once, the FIB held.** *Recommended: yes.*
   An ABR's summaries and BGP-LS read the routing table, and other
   routers should not wait on our hold. `show.routes` gives SPF's
   routes; `show.ti_lfa` and `show.labels` say which are held on a
   repair.
7. **The lab.** Add a case to `ospf-tilfa`'s gate? *Recommended: not in
   step 9.* Its ring has no Figure 5 neighbor: its new primaries were
   loop-free, so nothing would be held. The namespace test carries it.
