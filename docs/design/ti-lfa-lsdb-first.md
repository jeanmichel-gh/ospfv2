# TI-LFA: the LSDB shows the failure before our BFD does

Status: approved by the owner, 2026-12-08. A fix to
`docs/design/ti-lfa-repair-on-detection.md`, found by the `ospf-tilfa`
gate in CI.

## The gap

CI run 48084214911, 2026-12-08, on #117, which changes only a design
document. The case "failover: r1's port out of N's bridge, carrier
kept, BFD" lost 518 of 800 packets, against a limit of 200. The same
code passed on #115. r1's log, all at 14:42:52:

1. r2 and r6 lose r1 by BFD first. r2 is N's DR, and floods a
   network-LSA without r1. It reaches r1 through r7, on eth2.
2. r1 computes TI-LFA again (an LSA changed, so the label table does).
   "eth1 10.255.0.2 (node): 0 protected, 0 ecmp, unprotected 11
   no_path". SPF is in RFC 8405's long wait, so the routes still go out
   eth1.
3. r1's BFD says Down for r2. eth1 has a failed adjacency now, so it is
   not computed again, and its routes keep the last computation's
   backups: step 2's, all `no_path`. "repairing 0 routes after BFD down
   of 10.255.0.2".
4. SPF runs at 14:42:57, after the long delay, and moves the routes.

`ti-lfa-repair-on-detection.md`, "As built", already keeps the last
backups once an adjacency has failed. Here the LSDB showed the failure
before any adjacency of ours did.

## Why the computation finds nothing

`TiLfa::Graph` keeps a link only when both ends list it: RFC 2328
section 16.1, step (2)(b): W is skipped if its LSA "does not have a
link back to vertex V". r2's network-LSA no longer lists r1, so the graph has no
edge from r1 to N. Our link to N, the failure eth1 protects against, is
not in the graph. Its primary tree does not go out eth1, so
`TiLfa#protect` finds no destination behind it, and each route the last
SPF still sends out eth1 is `no_path`.

The route table and the graph disagree: the routes are the last SPF's,
the graph is the LSDB now. The backups are meant for the routes.

## The rule

An interface whose link is not in the graph is not computed. Its routes
keep the last computation's backups, as an interface with a failed
adjacency does (`Backups#hold`, unchanged). The link is the one
`Backups#protect` fails today: to the Full neighbor on a point-to-point
interface, to the DR's network on a broadcast one. Not in the graph:
`graph.keys(me, target)` is empty.

- It ends by itself. When SPF runs on that LSDB, no route goes out the
  link any more, and nothing is held (`routes_through` is empty).
- If the neighbor stays up and the LSDB heals, the link is in the graph
  again, and the interface is computed as today.
- A new DR whose network-LSA has not arrived is the same case, before
  any BFD: the network is not in the graph.
- An interface that has just come up, with its LSAs not yet exchanged:
  no route goes out it yet, so nothing is held. As today.
- Nothing is repaired before our own detection. The kernel keeps the
  route through the dead neighbor until BFD Down, as RFC 5286 section 4
  says: the repair follows a failure "detected via a local interface
  failure or other failure detection mechanisms". The LSDB alone does
  not take the repair.

## What the views say

No new field. The interface's rows say `held: true` and "held until
SPF", as they do after a failed adjacency.

## Options not taken

- **Compute on a graph with our link put back.** It would answer the
  right question, but the graph's other changes (r6's, r2's) are of the
  same failure. Holding the backups computed before it is what the
  failed adjacency already does. No.
- **Take the repair when the LSDB shows the failure.** The neighbor may
  only have restarted, and our own BFD says it is up. RFC 5286 section 4
  asks for detection. No.

## Tests

`test/unit/core/ti_lfa_backups_test.rb`,
`test_the_drs_lsa_before_our_bfd_down_keeps_the_repairs`, on the fake
clock. a on a LAN with b (DR) and c, a-d at 50. SPF in its long wait.
The LAN drops everything; b and c kill a by BFD. b's network-LSA
without a reaches a through d; a's neighbors on the LAN are still Full
and its routes still go out eth0. A computation keeps the backups, held,
and repairs nothing. Then a's BFD takes b, then c: every protected route
is repaired, 4.4.4.4 by eth1. SPF moves them, and nothing is held.
Without the fix it fails: after b's LSA, eth0's routes have no backup.

The gate, `test/lab/ti_lfa_test.sh`, under `vm-lock shared`.
