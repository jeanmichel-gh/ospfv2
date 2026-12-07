# TI-LFA: a backup held until SPF moves its route

Status: approved by the owner, 2026-12-07. A fix to steps 2b and 2c of
`docs/design/ti-lfa.md`, found by step 6's lab (#106).

## The gap

The lab `ospf-tilfa` found it, on ospflab, 2026-12-07. r1 loses carrier
on eth1, right after another change:

1. `Daemon#sync_interfaces` removes eth1 at once (step 2c).
2. `Instance#remove_interface` schedules the router-LSA and triggers SPF.
3. The area builds its opaque specs, and `Area#sr_specs` calls
   `schedule_labels`. On the next turn of the loop, `compute_labels`
   runs `compute_backups`. eth1 is not in `Instance#interfaces` any
   more, so `TiLfa::Backups#compute` protects nothing on it.
4. The FIB hears that the backups changed, and deletes eth1's backups
   from the kernel.
5. The routes are still the last SPF's, through eth1. The kernel passes
   over them (`ignore_routes_with_linkdown`), and has no backup to take.
6. SPF runs when the RFC 8405 back-off lets it. After another change
   that is the long delay, 5 s by default. Then the routes move.

Between 4 and 6, traffic to those routes is lost: 428 to 443 of 800
packets in the lab, with TI-LFA or without. On a quiet network SPF waits
only the initial delay, 50 ms, and 3 to 10 were lost.

The backup was computed for exactly this failure. Step 3 takes it away
before anything has replaced it.

## Does SPF wait for our new router-LSA?

No. `Instance#spf_areas` gives SPF only the interfaces that are up. When
our router-LSA still lists a link on an interface that is gone,
`Spf#next_hops` finds no interface for it, and the run skips that link
(`core/spf.rb`, "Our LSA can still list a link whose interface just went
down"). So SPF already treats a down interface's links as gone. Its
answer does not wait for MinLSInterval (RFC 2328 section 12.4). It waits
only for the back-off. Nothing to change there.

## Options

1. **Hold the backups (chosen).** While a route still goes out an
   interface that is gone or down, it keeps the backup it had. The next
   SPF moves the route, and the held backup goes with it. SPF's timing,
   RFC 8405, does not change. The kernel keeps doing the switch, as step
   2b intended.
2. **Run SPF at once on a lost interface,** past the back-off. This
   would converge sooner, but RFC 8405 section 1 exists to damp exactly
   this: a link that flaps would run SPF on every flap. It also does not
   remove the gap: on a large table SPF and the FIB take time, and the
   backup is the thing meant to cover that time. No.
3. **Keep the interface in `Instance#interfaces` until SPF runs.** It
   would hold more than the backups: the interface's neighbors, its
   timers and its show output. Step 2c chose to take it out at once
   (RFC 2328 section 9.3). No.

## The rule

In `TiLfa::Backups#compute`, given the backups of the last computation:

- For each interface with TI-LFA that is not up (removed, or down):
- each route of the current table with a next hop out of that interface,
  by name, keeps the backup it had in the last computation,
- if that was a `Backup` (a next hop and labels), and its own outgoing
  interface is still up. An `Ecmp` or `Unprotected` result is kept as it
  was, for the views.

That is all. The route table is the last SPF's, so the rule ends by
itself: once SPF moves the routes, no route goes out that interface, and
nothing is held. If the interface comes back first, it is up, and is
computed again as today.

A held backup's repair was computed on the graph before the failure. It
is the path the failure was computed for, so it is the right one until
SPF has the new topology. If something else changed meanwhile (a
neighbor's SRGB, say), the held labels may be stale for up to the
back-off's delay. That is what the kernel already does with a backup
during any convergence, and SPF fixes it.

## What the views say

Additive only (CLAUDE.md, "These APIs are the contract").

- `show.ti_lfa`: the interface's rows stay, from the last computation,
  each with `held: true`. Its area stays too, with the last run's trees
  and time, if no other interface keeps it there.
- `show.routes`: a held route's `backup` as before, with `held: true`.
- The `ti_lfa` event: it fires when the summaries change, as today, so
  once when the interface goes (`held`) and once when SPF moves the
  routes. Its text says "held until SPF".
- `show.fib`: no change. The held backup is in the kernel at the backup
  metric, as before.

## Tests

Built on the fake clock, each one failing without the fix:

- `test/unit/daemon/ti_lfa_test.rb`,
  `test_carrier_loss_in_the_long_wait_keeps_the_backup`. A commit
  changes eth2's metric, so our router-LSA was just originated and SPF
  is in its long wait. Then eth1 loses carrier. One second later the
  route to 2.2.2.2 still goes out eth1, and its backup is still in the
  kernel (`Fib::Memory`), marked `held` in `show.routes` and
  `show.ti_lfa`. After the long delay SPF moves the route to eth2, and
  the backup goes.
- `test/unit/core/ti_lfa_backups_test.rb`,
  `test_a_gone_interface_holds_its_backups`: the held backups, their
  summary, the event's text, and nothing held once SPF has run.
- `test_a_held_backup_needs_its_own_way_out`: a held backup whose own
  next hop's interface is gone too is dropped.

An interface that comes back before SPF is up, so it is computed again
as before; no test of its own.

## The lab

`test/lab/ti_lfa_test.sh` (in #106) waits for `show.spf` `state: quiet`
before each failure. With the fix it can drop that wait. The gate can
then also check a failure right after N comes back, when SPF is in its
long wait: a loss close to the quiet case, not 428.

## Not changed

- isisd may have the same gap: its `docs/ti-lfa.md` measured "0 to 5,
  then 3302 to 4198 in 3 runs" on carrier loss. Not looked at here; a
  follow-up for isis.
- The label routes have no backup in the kernel. They switch when SPF
  runs, as before.
- A failure that carrier does not show (BFD Down, the dead interval)
  is not helped. The interface stays up, so the kernel keeps using the
  route through it and never takes the backup. The flow moves when SPF
  runs, and in the back-off's long wait that is 5 s: 518 of 800 lost in
  the lab's BFD case, CI run 47815254436, 2026-12-07, against 62 to 67
  with a quiet back-off. The gate waits for a quiet back-off before that
  case only. Switching to the backups at BFD Down, before SPF, is a
  design question for the owner.
