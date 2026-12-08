# TI-LFA step 7: inter-area and external routes

Status: approved by the owner, 2026-12-07, with the recommended answer
to each open question. Step 7 of `docs/design/ti-lfa.md`. 7a built
(#110), 7b built (#113). 7c: the owner said start it, 2026-12-08,
which answers open question 3 (#117); built (#120).

## What step 7 is

Steps 1 to 6 protect intra-area routes. An inter-area route is
`unprotected: inter_area`, and an external one `unprotected: external`.
`ti-lfa.md` deferred them, answer 3: "protected in step 7". Its step
list says: "repaired toward their ABR, ASBR or forwarding address, where
RFC 5286 section 6.3's cases do not touch the area. Needs the two-area
lab sr-ospf.md left open."

This note says which exit a repair goes to, the labels it pushes, which
areas are not safe, and how it is tested.

## What the RFCs say

Read from the RFC texts on 2026-12-07.

- **RFC 9855 section 1**: the techniques "are limited to protecting
  links, nodes, and SRLGs that are within a link-state IGP area.
  Protecting domain exit routers and/or links attached to another
  routing domain is beyond the scope of this document." Step 7 still
  protects only our own link or neighbor. Only the destination is
  outside the area.
- **RFC 9855 section 10**: TI-LFA "does not protect external
  destinations". This is about the destination, not the failure, as
  section 1 is. For an external route, step 7 repairs the path to the
  ASBR or to the forwarding address, inside our area.
- **RFC 5286 section 6.1**, multi-homed prefixes: a router "SHOULD
  compute the alternate next-hop for an IGP multi-homed prefix by
  considering alternate paths via all routers that have announced that
  prefix". It "MAY safely simplify ... by assuming that the MHP is
  solely attached to the router that was its pre-failure optimal point
  of attachment". Steps 1 to 6 take the simplification for intra-area
  routes (`Route#advr`).
- **RFC 5286 section 6.3**: a path can leave an area and come back.
  This happens "whenever a router considers the same route from
  multiple areas":
  a. virtual links;
  b. an alternate ABR (RFC 3509) not connected to the backbone;
  c. an ASBR that is also an ABR, announced into several areas;
  d. an external prefix from several ASBRs, or with several forwarding
     addresses, in different areas.

  "Loop-free alternates should not be used in an area where one of the
  above issues affects that area."
- **RFC 5286 section 6.3.1**: with a forwarding address, "the
  alternate next-hops SHOULD be computed by selecting among the
  alternate paths to the forwarding link(s) instead of among alternate
  paths to the ASBR."
- **RFC 3509 section 2.2**: a router attached to several areas sets the
  B bit only once it is an ABR. On Cisco's reading, that means the
  backbone is one of its actively attached areas. An ABR with no active
  backbone connection looks at every attached area's summaries.

## What exists

Read at ospfv2 `d44be5c`, 2026-12-07.

- **Inter-area routes** (`Spf::Calculation#inter_area`, RFC 2328
  16.2). A route keeps the area whose summaries gave it (`Route#area`)
  and its best ABR (`Route#advr`). Equal-cost ABRs add their next hops.
  An ABR with a backbone neighbor reads backbone summaries only (RFC
  3509).
- **External routes** (`#external`, 16.4). The next hops are those of
  the route to the ASBR, or of the route to the forwarding address
  (`Route#forwarding`). `Route#advr` is the ASBR. A type 5 route has
  `area: nil`. The route to the ASBR or the address is not kept on the
  route.
- **Prefix-SIDs across areas.** An ABR gives each type 3 it originates
  the SID of its route (RFC 8665 section 7.2,
  `Instance#inter_area_sids`), with NP set. Its own prefixes keep their
  own flags, so an ABR's loopback keeps N, and it has a Node-SID in
  each of its areas. An external's SID is read from the type 11s
  (`SrLabels#route_sid`).
- **FRR** 10.7.1 protects neither inter-area nor external routes
  (`ti-lfa.md`, measured).

## The rule

### 1. The exits

A route's exits are the routers in the protected interface's area,
`aid`, where its traffic leaves the part TI-LFA computes:

- **inter-area**: each ABR in `aid` whose type 3 for the prefix SPF
  would read (not MaxAge, metric below LSInfinity, an ABR reached
  intra-area);
- **external, no forwarding address**: the ASBR when it is in `aid`.
  Otherwise each ABR in `aid` with a type 4 for it;
- **external with a forwarding address** (5286 6.3.1): the exits of the
  route to that address. That is the routers that advertise its prefix
  in `aid` when that route is intra-area, and its ABRs when it is
  inter-area.

Each exit has an advertised cost beyond it: the summary's metric, or
the type 4's. For an intra-area ASBR or address, the cost is 0.

### 2. Which exit (open question 1)

**Post-convergence (recommended).** RFC 9855 repairs along the path
after the failure. With two ABRs, the failure can move the best one.
For each exit E, the post-failure tree gives `d_new(E)`. Take the E with
the least `d_new(E) + cost beyond E`, the lowest router ID on a tie.
This is 5286 6.1's SHOULD. `TiLfa` already builds the post-failure tree
for each failure. It would keep the tree, so `Backups` can read the
distances. For an external, the type 1 and type 2 comparisons are
`Spf::Calculation`'s, done on these distances.

The other way is 6.1's simplification: the pre-failure exit only,
`Route#advr` or the forwarding address's route. It is smaller. But with
two ABRs it repairs toward the far one, through P and Q, while the
network converges toward the near one. That can be `too_deep` where the
post-convergence path needs no label at all.

Intra-area routes keep 6.1's simplification, as steps 1 to 6 built
them. Moving them too is its own question (open question 5).

### 3. The labels

The repair is `TiLfa#repair` toward E, so it ends at Q. Q's path to E
avoids the failure; that is what Q-space means. After that, the steps
differ from an intra-area repair:

1. the repair's segments, as steps 1 to 6 encode them;
2. E's Node-SID in Q's SRGB, unless Q is E;
3. the route's Prefix-SID in E's SRGB, if the route has one.

Step 2 is new. An intra-area repair pushes the prefix's SID in Q's
SRGB, and Q forwards it along Q's own best path to the prefix. For an
inter-area or external route, that path can go to another exit, back
through the failure (5286 6.1's case). E's Node-SID pins the exit.

With no Prefix-SID, the packet reaches E as IP, after E's Node-SID is
popped, and E routes it. When E is the post-convergence exit and Q is
E, the stack is the same as an intra-area repair's. `too_deep` and
`no_label` apply to the whole stack. A route's label route takes its
backup, as now (`label_backups`).

### 4. Areas RFC 5286 6.3 rules out

The PLR checks what its own LSDB shows. A route in an area that fails
a check is unprotected, with one reason per case. These reasons are new
values of `unprotected`, an additive change.

| 6.3 | The check, in `aid` | Reason |
| --- | --- | --- |
| a | some router-LSA in `aid` has the V bit (a transit area), or `aid` is the backbone and some router-LSA there has a virtual link | `virtual_link` (the existing value, for the area as for a route) |
| b | we are in the backbone too, and an ABR of `aid` (B bit) has no transit or point-to-point link in its backbone router-LSA | `alternate_abr` |
| c | an external's ASBR has the B bit in `aid`, or our SPF reaches it in more than one area | `asbr_in_areas` |
| d | the prefix has usable AS-external-LSAs whose ASBRs or forwarding addresses we reach in different areas | `external_in_areas` |

What the PLR cannot see, and this note does not claim:

- **b from inside a non-backbone area.** A router in that area and
  another one, without the backbone, sets no B bit (RFC 3509). It
  originates no summaries, so nothing in the LSDB shows it.
- **c and d beyond one hop of areas.** Only the ABRs see in which area
  an ASBR behind them sits.

Open question 2 asks whether to protect in spite of these limits.

`inter_area` and `external` stop being given. A reader that lists the
reasons as keys, as `show.ti_lfa` does, sees one key less. That is not a
field removed.

## Tests

Each RFC case gets an entry, and each entry its expected answer, as
steps 4a and 4b did.

- **The catalog.** `Fault::TI_LFA_AREAS`, in `fault/ti_lfa.rb`. Each
  entry gives areas, routers, links, summaries, externals, the PLR, the
  route, and the expected exit, segments and labels, or the reason:
  - one ABR;
  - two ABRs, where the failure moves the exit;
  - two ABRs, where it does not;
  - an ASBR in the area;
  - an ASBR behind a type 4;
  - a forwarding address;
  - a route with no Prefix-SID, which ends at E as IP;
  - `too_deep` from E's extra label;
  - one entry for each of 6.3's a to d, each giving its reason.
- **Unit tests.** Each entry runs as Core instances on the fake clock
  over a Hub, ABRs included, and the PLR's `show.ti_lfa` is held to it.
  Each check is broken once, and its entry must fail.
- **The simulator's route entries.** `ti_lfa_inter_area` and
  `ti_lfa_external` (4b) keep their topologies, with a new expectation.
  The only path is through the protected link, so they become `no_path`.
- **The namespace lab, the two-area lab sr-ospf.md left open.**
  `TiLfaLab` gains an area per link, so ABRs are real ospfd routers.
  The catalog runs there, as 5a's did. FRR is a bystander and an ABR.
  Its answers as the PLR are recorded, as 5b's were. One inter-area
  entry is also sent as packets at the PLR, as 5c's were.
- **The lab `ospf-tilfa`.** Open question 3.

## Pull requests

- **7a.** The exits, the choice, the labels, the 6.3 checks, the
  catalog and its unit tests, `show.ti_lfa`'s new reasons, the README
  and ospf-cli forms.

  As built:
  - `TiLfa#post` keeps one post-convergence tree per failure.
    `TiLfa::Backups#exit_backup` reads each exit's distance in it, then
    repairs toward the exit it picks. A Backup has `exit`. `show.routes`
    gives it as `exit`, and ospf-cli's `show ospf backup spf` says
    "exit".
  - `Fault::TI_LFA_AREAS` (`fault/ti_lfa_areas.rb`), eleven entries.
    There is no separate entry for a route with no Prefix-SID: the
    three external entries have none, so each ends at E as IP.
    `test/unit/core/ti_lfa_areas_test.rb` builds each entry on a
    CoreLab and holds the PLR's backup to it. Each rule was broken
    alone and failed its own entries:
    - the pre-failure exit only;
    - no Node-SID for E;
    - the forwarding address ignored;
    - each of the four 6.3 checks;
    - type 4 exits;
    - the N flag below.
  - **A fix it needed.** An ABR propagated its own loopback into its
    other areas without the N flag. So it had no Node-SID there, and a
    repair toward it was `no_sid`. RFC 7684 section 2.1: "The flag is
    preserved when the OSPFv2 Extended Prefix Opaque LSA is propagated
    between areas." `Area#sr_specs` now keeps N on our own loopback.
  - **Not fixed:** ospfd still drops N on other routers' prefixes it
    propagates. Keeping it there would make `SrLabels#node_sid` take
    another router's loopback as the ABR's Node-SID. That function
    would have to tell an advertiser's own prefix first.
  - CoreLab's routers do not forward IP. So in
    `ti_lfa_ia_virtual_link`, the endpoints of the virtual link are
    neighbors in area 1.
  - `ti_lfa_inter_area` and `ti_lfa_external`, the simulator's entries
    (4b), are now `no_path`: the protected link is the PLR's only link.
- **7b.** The namespace lab in two areas, with FRR, and the packets at
  the PLR.

  As built:
  - `test/support/ti_lfa_area_lab.rb`, `TiLfaAreaLab`: `TiLfaLab` with
    an area per link, on `Fault::TI_LFA_AREAS`. A stub is a dummy
    interface. Externals, their forwarding address and the virtual link
    are the core runner's. FRR may be any system with no externals.
  - `test/integration/frr_ti_lfa_areas_test.rb`. The core at every
    system is held to each entry, as the unit tests hold it. FRR is
    the PLR in every entry, and the ABR B in `ti_lfa_ia_one_abr` and
    `ti_lfa_ext_type4`; its answers are recorded on 10.5.1, from CI.
    As the PLR it has no backup on any entry: its TI-LFA runs on each
    area's own SPF table, which its inter-area and external routes
    never reach. As the ABR it gives no Node-SID in area 1, so the
    core's repair toward it is `no_sid`.
  - `kernel_ti_lfa_test.rb` sends the packets to `ti_lfa_ia_one_abr`'s
    route too. During the repair an IP packet reaches C with B's
    Node-SID, then D's label in B's SRGB, TTL 63. The Prefix-SID packet
    is dropped, the gap 5c found: a label route has no backup.
  - Measured on ospflab, 2026-12-08: the core's half, 11 tests in
    161 s; the packets, 2 tests in 31 s. Leaving out E's Node-SID
    failed both.
- **7c.** `ospf-tilfa` gains a second area, and its gate cases. Below,
  "7c: a second area in ospf-tilfa".

  As built:
  - The shape and the rows are as designed. The gate has 78 checks,
    up from 68.
  - `ti_lfa_repairs.rb` prints a route that is not intra-area with its
    path type, `inter`, `ext1` or `ext2`, and its exit last:
    `10.255.0.10 inter via f1 ...: ..., node r3@r4, node t1@r3; exit r3`.
  - The capture's filter is `icmp or mpls`. In a BPF filter, `mpls`
    moves the offsets of what follows into the MPLS payload, so `mpls or
    icmp` never matched the external's plain IP packets. The first runs
    failed on it; by hand, r3 sent them to s1 as IP.
  - r3 gets the external's packets as IP: r4 pops r3's Node-SID (PHP).
    t1's arrive with 23010 alone, and leave with 30010.
  - From the review on #120: the capture waits, at most 10 s, for
    tcpdump to say it is listening, and keeps its stderr; and during
    `stale_lsa`, r1 must still hold t1's type 5 while r3's type 4 is
    gone or at MaxAge, so the external goes for the ASBR's sake.
  - Measured on ospflab, 2026-12-08, on `ospfv2:latest` (`6386ba2`),
    every bound held: 78 of 78 checks. The kernel alone lost 0 of 800;
    BFD 65.

## 7c: a second area in ospf-tilfa

The owner asked for 7c on 2026-12-08. The lab today is one area. This
is the smallest change that gives r1, the lab's PLR, an inter-area and
an external route to protect, and leaves every row the gate checks now
as it is.

### The shape

r3's link to s1, 10.0.39.0/30, moves to area 0.0.0.1, and so does the
simulator (`simulator.area` in `s1/sim.yml`). r3 becomes the only ABR.
Area 1 is a normal area, not stub or NSSA: a stub area takes no type 5,
and an NSSA's ASBR sends type 7, so neither gives the type 4 case.
t1 sits in area 1, behind s1, and becomes an ASBR with one external,
172.16.10.0/24, type 2, no forwarding address.

```
           area 0                       |   area 0.0.0.1
  r1 ---- N ---- r2 ---- r3 (ABR) ------+---- s1 -- t1 (ASBR)
  |       |      |       |              |             172.16.10.0/24
  f1 ---- r6 --- r5 ---- r4             |
```

Everything else stays: r1's eth1 has `node-protection`, f1 is the
bystander, N is broadcast with BFD.

### What r1 should hold

Protecting node r2, from r1, the exit E is r3 in both cases: it is the
only ABR, and the only router in area 0 that reaches t1. Q is r4, which
is not E, so E's Node-SID follows the repair (the rule, 3).

| To | Kind | Segments |
| --- | --- | --- |
| t1, 10.255.0.10 | inter-area, Prefix-SID 10 | Adj f1-r6, Adj r6-r5, Adj r5-r4, 24003, 23010 |
| 172.16.10.0/24 | external, ASBR t1 behind a type 4 from r3 | Adj f1-r6, Adj r6-r5, Adj r5-r4, 24003 |

- t1's last label changes from 24010 (t1's SID in r4's SRGB, an
  intra-area repair through Q) to 23010 (in E's SRGB). That is the
  check that the inter-area rule ran, not the intra-area one.
- The external has no Prefix-SID, so it ends at r3 as IP, the case
  7a's three external entries cover.
- The exit is in `show.routes`' `exit`. The gate checks it is r3.
- r1's six other rows do not change: their routes stay in area 0.
- **r6, the second PLR.** r6 protects its link to N, and t1 and the
  external sit behind N from r6. Its backups go by f1, a neighbor in
  P and Q, which is not E, so r3's Node-SID follows:

  | At r6, to | Segments |
  | --- | --- |
  | t1 | 16003 (r3's SID in f1's SRGB), 23010 |
  | 172.16.10.0/24 | 16003 |

  Today r6's t1 backup is 16010, and the gate does not check it. Its
  other rows, r1 to r5 and f1, do not change. These two rows run the
  inter-area rule at a second PLR, with FRR as Q.

### The gate

`test/lab/ti_lfa_test.sh`:

- r3's `show.overview` says `abr: true`.
- r1 and r6 have t1 and the external as inter-area and external
  routes, each with the backup above, exit r3.
- **The type 4 the external depends on.** r1's database holds a type 4
  from r3 for ASBR 10.255.0.10, and a type 5 from 10.255.0.10 for
  172.16.10.0/24 with forwarding address 0.0.0.0 (RFC 2328 16.4: with
  no forwarding address, the route goes to the ASBR, here found
  through the type 4).
- The cases that name t1 today: the t1 row and the `stale_lsa` one
  take the new segments. `srgb_change` and `flap` look only at r3,
  which reaches t1 inside area 1, so they keep their answers.
- **`stale_lsa` covers the external too.** While it runs, r3 drops t1,
  so it withdraws the type 4, and r1 loses the external route and its
  backup with its route to t1. Stopped, r1 has both again, each with
  the backup above. That runs the ASBR's resolution the row is for.
- `ti_lfa_repairs.rb` prints routes beyond the loopbacks: the
  external too, and `exit` when a backup has one.

**What leaves r3 during the repair.** The failover flow ends at r3,
and 7b's packet test looks only at the repair's first hop. So no case
yet sees r3 act on the labels 7c adds: swap t1's Prefix-SID toward s1,
or hand the external back to IP. One case does, during the existing
failover with ospfd stopped at r1 (the kernel alone, so the backup is
what forwards):

- r1 sends a few pings from its loopback to t1, 10.255.0.10, and a
  few to 172.16.10.1.
- tcpdump on r3's eth3, the link to s1, captures what leaves.
- Toward t1: MPLS, label 30010, t1's index in s1's SRGB.
- Toward the external: plain IPv4, to 172.16.10.1.
- r1's eth1 stays down and its ospfd stopped until the capture ends.
  Once either comes back, plain forwarding would reach r3 too, and the
  case would no longer show the backup forwarding.
- It runs before `srgb_change`, or after that is stopped: 30010
  holds only while s1's SRGB starts at 30000.

t1 stays simulated: s1 answers nothing, so the case counts packets
captured, not replies. A capture can drop packets on a loaded host
(ABOUT.md, "Failover"), so it asks for at least one of each, not all.
`kernel_ti_lfa_test.rb` (7b) still holds the stack at the first hop.

### ABOUT.md and routescope

- ABOUT.md gains the area, the rows and a line on the exit. The
  diagram and comments at the top of `ospf-tilfa.clab.yml`, and the
  comments in `s1/sim.yml` and `r3/ospfd.conf`, change with it.
- Its "simulator's behaviours" section has a paragraph pasted into
  the middle of a code span. 7c fixes it while it is there.
- routescope runs its copy of the lab, made by `routescope-labs
  install`. The build checks routescope's lab tests for anything that
  pins ospf-tilfa's single area, and says so in the pull request.

### Not chosen

- **Two ABRs, r3 and r4, with r3-r4 in area 1.** It would test the
  exit that moves with the failure. But r3 would leave area 0's ring:
  r1's repairs to r3, t1 and the failover flow would all change. The
  namespace lab holds that case (`ti_lfa_ia_exit_moves`).
- **FRR as an ABR.** The namespace lab recorded it (7b): it gives no
  Node-SID in the other area.
- **A virtual link.** Same: the namespace lab has the entry.

## Open questions for the owner

Each has a recommended answer.

1. **Which exit.** The post-convergence exit (5286 6.1's SHOULD), or the
   pre-failure one (its MAY)? *Recommended: post-convergence.* RFC
   9855's repair is the post-convergence path. With two ABRs, the
   pre-failure exit can give a deep repair where none is needed.
2. **Limits of 6.3.** Protect an area that passes the checks the PLR
   can make, even though b and c to d are partly invisible from it? Or
   protect only on an ABR attached to the backbone, which sees more?
   *Recommended: protect, and document the limits.* The checks rule out
   what the LSDB shows. An internal router never sees an alternate ABR
   in any design. The other choice would leave internal routers, the
   common PLR, with nothing.
3. **The container lab.** Does `ospf-tilfa` gain a second area (7c), or
   does the namespace lab carry step 7? *Recommended: the namespace lab
   in 7b, and 7c later if routescope wants an inter-area view.*
4. **One knob to turn step 7 off?** Junos's `post-convergence-lfa` has
   no such leaf. *Recommended: no knob.*
5. **Intra-area multi-homed prefixes.** Do they move to the
   post-convergence exit in the same step? *Recommended: no.* They work
   today, and that would be its own change, with its own catalog
   entries.
6. **7c's shape.** One ABR, r3, with the link to s1 in area 1, as
   above? Or two ABRs? *Recommended: one ABR.* It keeps the gate's
   other rows and its failover as they are.
7. **7c's external.** Should t1 also carry an external, the type 4
   case? *Recommended: yes.* One line in `sim.yml` and one row.
