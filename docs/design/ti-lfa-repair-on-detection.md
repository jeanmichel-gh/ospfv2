# TI-LFA: the repair taken at detection

Status: draft, for the owner's approval. It follows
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
address]`, until the next SPF run. Each SPF run clears them: its table
no longer uses them. A neighbor that comes back to Full triggers SPF
already, so it clears itself.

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
  The IP route's primary at metric 20 leaves the kernel, and its backup
  at 120, already there, takes the traffic. The label route for its
  Prefix-SID swaps to the backup's next hop and stack.
- **None survive, and no backup**: nothing changes until SPF, as today.

The label stack for a label route follows RFC 9855 section 7.1. The
in-label is swapped for the repair's labels, which already end with the
destination's SID in Q's SRGB when Q is not the destination. When Q is
the destination, the IP backup ends without it, and the label route
needs a rule of its own: question 4. The tests pin each case on the
`ti_lfa` catalog. `Fib::Label` today carries one out label
per next hop. It gains a stack, as `Fib::Route` already has for
backups, and `fib/netlink.rb` encodes it as `RTA_NEWDST` with several
labels.

### Where it lives

- `Instance`: the failed adjacencies, set from `neighbor_changed` and
  `remove_interface`, cleared in `replace_routes`. A failure posts
  `compute_labels`, so the repair goes in on the next turn of the loop,
  not at the next SPF.
- `TiLfa::Backups`: `hold` by failed adjacency, and `#repairs`, the
  routes repaired now, by destination.
- `Fib::Manager#wanted` and `#wanted_labels`: leave out a repaired
  route's failed hops and primary, and swap its label route.
- No change to `Spf`, the back-off or origination.

## What the views say

Additive only.

- `show.routes`: a repaired route's `backup` gains `active: true`.
- `show.fib`: the primary's row is gone while the route is repaired,
  and the backup's row says `active: true`.
- `show.labels`: a swapped label route's next hop says `backup: true`.
- The `ti_lfa` event, its existing kind, once per failure: "TI-LFA:
  repairing N routes after BFD down of 10.255.0.2 on eth1", with
  `repair: { interface:, neighbor:, reason:, routes: }`. And once when
  SPF ends the repair.
- ospf-cli's `show route` forms: "TI-LFA backup, active" on the line.

## Tests

On the fake clock, each failing before the change:

- `test/unit/daemon/ti_lfa_test.rb`: SPF in its long wait, as the
  held-backups test. Kill 2.2.2.2 with "BFD down", eth1 still up. One
  turn of the loop later, before SPF: the primary to 2.2.2.2/32 is out
  of `Fib::Memory`, the backup at 120 stays, and the label route for
  16002 goes out eth2 with the backup's stack. After the long delay,
  SPF puts the new primary in and the repair ends.
- The same with the dead interval, and on a broadcast interface where
  one neighbor dies and another stays.
- Carrier loss: the label route is swapped too, not only the IP route.
- ECMP: the failed hop leaves, the other stays, no backup used.
- A backup whose own exit failed too: no repair.
- `TiLfa::Backups`: `hold` and `#repairs` on the ring, by adjacency.

The `ospf-tilfa` gate drops its quiet wait before the BFD case, and
holds it to its bound, 200, in the long wait.

## Not changed

- An interface without TI-LFA: nothing repaired, not even the ECMP hop.
  That would change convergence for every user, so it waits for a
  reason to.
- When the repair ends: at the next SPF, as today. Keeping it past SPF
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
