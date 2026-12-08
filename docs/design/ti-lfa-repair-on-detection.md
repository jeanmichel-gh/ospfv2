# TI-LFA: the repair taken at detection

Status: approved by the owner, 2026-12-08, with the recommended answers;
answer 4 taken from RFC 9855 section 7.1 once read. Built; "As built"
below says where the build differs from the draft. It follows
`docs/design/ti-lfa-held-backups.md`, whose "Not changed" left this gap
open, and comes before step 9 of `docs/design/ti-lfa.md`, holding the
alternate.

## The gap

When BFD says Down, or the dead interval expires, the interface stays
up and keeps carrier. ospfd kills the neighbor (RFC 5882 section
10.1.2; `core/bfd.rb`). Then:

1. The kernel keeps the route through the dead neighbor at metric 20.
   `ignore_routes_with_linkdown` does nothing, since the link is not
   down. The backup at metric 120 is never used.
2. The routes move only when SPF runs. SPF waits for the RFC 8405
   back-off, 50 ms when quiet, 5 s in its long wait.
3. Label routes have no backup in the kernel at all (`ti-lfa.md`, "The
   data plane"), so labelled traffic waits for SPF whatever the
   failure. On carrier loss too: the held backups fixed IP routes only.

Measured by the `ospf-tilfa` gate in CI, 2026-12-07, BFD at 300 ms
times 3, carrier kept: 63 of 800 lost after a quiet back-off (run
47816599909), and 518 of 800 in the long wait (run 47815254436). The
gate now waits for a quiet back-off before that case, so it does not
see this.

ospfd computed the repair for this failure before it happened. It does
not use it.

## What the RFCs say

Read in routescope's `specs/rfc/`.

- **RFC 5286 section 4**: "When a next-hop failure is detected via a
  local interface failure or other failure detection mechanisms ...,
  the router SHOULD: 1. Remove the primary next-hop associated with the
  failure. 2. Install the loop-free alternate calculated for the failed
  next-hop if it is not already installed." BFD is such a mechanism.
- **RFC 9855 section 1**: "TI-LFA paths are activated from the instant
  the PLR detects a failure in a local link and remain in effect until
  the IGP convergence at the PLR is fully achieved." It is "a backup
  forwarding entry ... ready to be activated upon detection of the
  failure".
- **RFC 8405 section 3**: an IGP event is "the reception or origination
  of an IGP LSDB change". Section 8: the back-off exists so routers
  update their FIBs together, against micro-loops. Section 6 asks for
  the same values on every router of an area.
- **RFC 5286 section 4.1** and **RFC 9855 section 1**: a PLR that
  converges early, before the routers on its new path, can make a
  micro-loop. "One of the possible ways to prevent such micro-loops is
  local convergence delay [RFC8333]." That is step 9.

## Options

1. **Take the repair at detection (chosen).** On a local failure, each
   route through the failed adjacency drops that next hop. When none is
   left, the route takes its backup, IP and label. SPF keeps its timing
   (RFC 8405), and moves the routes when it runs. This is what RFC 5286
   section 4 and RFC 9855 section 1 describe.
2. **Run SPF at once on a local adjacency loss,** past the back-off.
   ospfd would converge before the other routers of the area. RFC 8405
   section 8 and RFC 9855 section 1 both warn that this makes
   micro-loops, and section 6 asks for one timing across the area. On a
   large table SPF and the FIB also take time, which the repair is
   there to cover. No.
3. **Shorter back-off values for ospfd alone.** The same objection as
   2, and it changes behaviour for every failure, not only local ones.
   No.

## The rule

### A local failure

An adjacency on an interface with TI-LFA fails when:

- its neighbor goes from Full to Down while the interface stays up: BFD
  Down, the dead interval, any KillNbr; or
- its interface goes down or is removed: carrier loss (step 2c).

The instance keeps the failed adjacencies, as `[interface, neighbor
address]`, until the neighbor is Full again. A repair lasts while a
route still goes through one, so it ends when SPF moves the route.

### The backups through it

`TiLfa::Backups#hold` (held-backups) keeps a route's last backup while
the route goes out an interface that is gone. It widens to a route whose
next hops go through a failed adjacency, whether or not the interface is
up. On a point-to-point interface whose neighbor died, `protect`
returns early today (no Full neighbor), and the routes lose their
backups as they did on carrier loss. A held backup still needs its own
next hop's adjacency to be up.

### The repair

For each route with a next hop through a failed adjacency:

- **Some next hops survive** (`Ecmp`): the failed ones leave the route.
  RFC 5286 section 4, step 1.
- **None survive, and it has a held `Backup`**: the route is repaired.
  The IP route at metric 20 takes the backup's next hop and labels, in
  place; its backup at 120 stays. The label route for its Prefix-SID
  swaps to the backup's next hop and stack.
- **None survive, and no backup**: nothing changes until SPF, as today.

The label stack for a label route follows RFC 9855 section 7.1. The
in-label is swapped for the repair's labels, which already end with the
destination's SID in Q's SRGB when Q is not the destination (rule 2).
Rule 1: when the SID asks for PHP (NP clear, RFC 8665 section 5) and the
list ends with an Adj-SID onto the destination's penultimate node, the
SID is popped. When Q is the destination itself, rule 2 would push the
destination's own SID in its own SRGB; under PHP the destination
expects no label (RFC 8665 section 5: "Any upstream neighbor of the
Prefix-SID originator MUST pop the Prefix-SID"), and ospfd installs none
for its own PHP SID, so it is popped there too. With NP set it is
pushed. `Fib::Label` today carries one out label
per next hop. It gains a stack, as `Fib::Route` already has for
backups, and `fib/netlink.rb` encodes it as `RTA_NEWDST` with several
labels.

### Where it lives

- `Instance`: the failed adjacencies, set in `neighbor_changed` when a
  neighbor leaves Full, deleted when it is Full again. A failure on a
  TI-LFA interface posts `compute_labels`, so the repair goes in on the
  next turn of the loop, not at the next SPF.
- `TiLfa::Backups`: `hold` by failed adjacency, `#repairs` (the routes
  repaired now, by destination), `#surviving` (ECMP's hops left) and
  `#label_repairs` (in-label to next hop and stack).
- `SrLabels#in_labels`: each Prefix-SID's in-label, with or without an
  entry. A route whose only neighbor failed has no entry (no neighbor to
  label for), and its label route left the kernel at BFD Down; the
  repair puts it back.
- `Fib::Manager#wanted` and `#wanted_labels`: a repaired route's next
  hop, an ECMP route's surviving hops, a repaired label route.
- No change to `Spf`, the back-off or origination.

## What the views say

Additive only.

- `show.routes`: a repaired route's `backup` gains `active: true`.
- `show.fib`: the route's row says `repair: true` and has the backup's
  next hop.
- `show.labels`: a swapped label route's next hop says `backup: true`,
  and its `backup` gains `active: true`. A label route with no entry
  gets its row from the repair.
- The `ti_lfa` event, its existing kind, once per failure: "TI-LFA:
  repairing N routes after BFD down of 10.255.0.2 on eth1", with
  `repair: { interface:, neighbor:, reason:, routes: }`. And once when
  SPF ends the repair: "TI-LFA: repair over, SPF moved N routes",
  `repair: { ended: true, routes: }`.
- ospf-cli's `show route` and `show ip route`: "TI-LFA repair until
  SPF, push L" on the route's line.

## Tests

On the fake clock, each failing before the change or when the change
is broken on purpose:

- `test/unit/daemon/ti_lfa_test.rb`,
  `test_bfd_down_in_the_long_wait_takes_the_repair`: SPF in its long
  wait, the LAN silent, 2.2.2.2 killed with "BFD down", eth1 still up.
  Within a second, before SPF: the route and the label route to
  2.2.2.2 go out eth2 pushing 18002, the backup stays, the views and
  ospf-cli say so, the event counts 2 routes. After the long delay SPF
  moves the route, and the repair ends.
- `test_carrier_loss_in_the_long_wait_keeps_the_backup` and
  `test_carrier_loss_converges_at_once` now see the kernel route
  repaired at once on carrier loss.
- `test/unit/core/ti_lfa_backups_test.rb`:
  `test_bfd_down_takes_the_repair_at_once` on the ring (point to point,
  the label route's stack, the event, the end);
  `test_a_gone_interface_holds_its_backups` (repairs, and the ECMP
  route's surviving hop); `test_a_held_backup_needs_its_own_way_out`
  (no repair); `test_a_repaired_label_route_by_rfc_9855_7_1` (rule 1,
  rule 2, Q the destination with NP clear and set).
- `test/unit/fib/netlink_test.rb`: a swap to a stack, the octets
  iproute2 sends for `ip -M route add 16004 as 18005/17004`, and read
  back.

Not tested on its own: the dead interval, which takes the same path as
BFD (a neighbor leaving Full).

The `ospf-tilfa` gate drops its quiet wait before the BFD case, and
holds it to its bound, 200.

## As built

- The IP route is repaired in place, at its own metric, rather than
  deleted so the backup at 120 takes over. One netlink replace either
  way, and it works when the kernel backups are off (the sysctls
  refused).
- The failed adjacencies are not cleared at the next SPF run. SPF reads
  our router-LSA, which still lists a dead neighbor until it is sent
  again, up to MinLSInterval later (RFC 2328 section 12.4), so a run
  before then keeps the route on it. A failure lasts until the neighbor
  is Full again, or until it has been announced and no route goes
  through it any more: SPF moved off it, and a neighbor that never
  comes back must not hold its interface as it was.
- An interface with a failed adjacency is not computed again while the
  failure lasts. Its routes keep the backups of the last computation,
  the one SPF's table came with, failed or not. The lab's BFD case,
  measured in CI on 2026-12-08 (run 47953255815), lost 516 of 800
  without this. r1 was cut from the broadcast network, and BFD took
  r2, the DR, then r6. Once r2 was down, r1 elected r6 DR, and r6's
  network-LSA was not in the LSDB yet. So a computation then found no
  path for anything on eth1 and repaired 0 routes. A second failure on
  the same interface needs the first's backups too: after r2 the routes
  through r6 still had to keep theirs. The repair avoids the network
  under node protection as well (RFC 5286 section 3.3), so it holds
  when every neighbor on it fails. Test:
  `test_bfd_down_of_the_dr_takes_the_repair`.
- Question 4's answer is RFC 9855 section 7.1's, above, not the draft's.
- An interface whose own link a neighbor's LSA already removed, before
  our BFD fires, is not computed either: `docs/design/ti-lfa-lsdb-first.md`.

## Not changed

- An interface without TI-LFA: nothing repaired, not even the ECMP hop.
  That would change convergence for every user, so it waits for a
  reason to.
- When the repair ends: when SPF moves the route. Keeping it past SPF
  (RFC 5286 section 4.1, RFC 8333) is step 9.
- The simulator: it has no TI-LFA.

## Open questions for the owner

1. **IP and label routes together?** *Recommended: yes.* Labelled
   traffic is what SR carries. Today it waits for SPF on every failure,
   carrier loss included.
2. **ECMP hop removal in the same pull request?** *Recommended: yes.*
   It is RFC 5286 section 4's step 1, and the same code.
3. **Only on interfaces with TI-LFA?** *Recommended: yes*, as above.
4. **A label route whose Q is the destination.** The IP backup ends
   with the repair, and Q forwards the packet as IP. A label route must
   still carry the destination's SID. *Recommended:* push the
   destination's Prefix-SID in Q's SRGB after the repair, unless Q is
   the first hop and the SID asks for PHP (NP clear, RFC 8665 section
   5), when the in-label is popped toward Q. To be checked against the
   catalog's entries before coding.
