---
title: ospfd TI-LFA, tested with FRR
tags: [ospf, sr, mpls]
role: interop
---
# ospfd TI-LFA, tested with FRR

ospfv2's lab for testing TI-LFA (RFC 9855) on real routers. Six ospfd routers and one FRR router in a ring, with a chord from r2 to r5. The link from r1 to r2 is a broadcast network, N, with r6 on it too. The simulator, s1, is behind r3, in a second area: r3 is its border router, and t1, behind s1, an ASBR. Its gate checks; it does not teach. isis's `isis4r-tilfa` is the model.

```
                                          |   area 0.0.0.1
  r1 ---------- N ---------- r2 ---- r3 --+- s1 -- t1 (simulated, ASBR)
  |             |            |   10  |   10         172.16.10.0/24
10|             |          10|     10|
  |             |            |       |
  f1 --- 30 --- r6 -- 1000 - r5 ---- r4
                               1000

  r1  21000   r2  22000   r3  23000   r4  24000   SRGB start; Node-SID
  r5  25000   r6  26000   f1  16000 (FRR)         index N on 10.255.0.N
  t1  30000, index 10, simulated by s1 (10.255.0.9, no SID)
```

- Every link is in area 0 but r3's to s1, 10.0.39.0/30, in area 0.0.0.1, a normal area. r3 is the only area border router. t1 is an ASBR with one external, 172.16.10.0/24, type 2, no forwarding address: r1 reaches t1 through r3's type 4 (RFC 2328 16.4).
- N is 10.0.126.0/24, a bridge in its own container, sw. r1, r2 and r6 are on it, each at metric 10. r2 is the DR and r1 the BDR.
- Every SRGB is 1000 labels. Each router has an SRLB of its own, 15000 + 100 N, 100 labels: f1's is 15700, s1's 15900. A label from the wrong block shows.
- The links r5-r6 and r4-r5 are at 1000, and f1-r6 at 30. They keep P and Q apart: with r2 down, r1's repair to r3 is three Adj-SIDs, the first f1's (RFC 9855 5.4).
- r1's eth1, to N, has `post-convergence-lfa node-protection`. r1's eth2, to f1, and r6's eth1, to N, have `post-convergence-lfa`.
- f1 is FRR 10.2.1 with SR and without TI-LFA: a bystander. It sends two Adj-SIDs per adjacency, one with B set and one with B clear (RFC 8665 6.1), and forwards r1's repairs on the one with B clear. FRR as the PLR is not in the lab: its repairs do not forward, and it crashes on a broadcast link (`docs/design/ti-lfa.md`, "FRR 10.7.1, measured").
- BFD runs on N, at 300 ms times 3, the floor of bfdd4r.

## The repairs

`test/lab/ti_lfa_test.sh` reads each backup's labels as the routers along it forward them. A label one of them has as an Adj-SID is that Adj-SID; a label in its SRGB is a Node-SID. Adj-SID labels come in the order adjacencies come up, so the gate never names them by number.

At r1, from `show.routes`:

| To | Protects | Case | Via | Segments |
| --- | --- | --- | --- | --- |
| r3 | node r2 | P f1, Q r4, apart (5.4) | f1 | Adj f1-r6, Adj r6-r5, Adj r5-r4, r3's SID in r4's SRGB (24003) |
| t1, inter-area | node r2 | as r3, exit r3 | f1 | the same, then t1's SID in r3's SRGB (23010) |
| 172.16.10.0/24, external | node r2 | as r3, exit r3 | f1 | the same as r3's, then IP from r3 |
| r4 | node r2 | Q is r4 | f1 | Adj f1-r6, Adj r6-r5, Adj r5-r4 |
| r5 | node r2 | Q is r5 | f1 | Adj f1-r6, Adj r6-r5 |
| r2 | link N, fallback | P f1, Q r6, adjacent (5.3) | f1 | Adj f1-r6, 26002 |
| r6 | link N, fallback | P f1, Q r6, adjacent | f1 | Adj f1-r6 |
| f1 | link eth2 | P r6, Q f1, adjacent | r6 | Adj r6-f1 |

At r6, link protection on N: every loopback behind N goes by f1, a neighbor in P and Q (5.1), with its SID in f1's SRGB (16001 to 16005); f1's own loopback with no label. t1 and its external go to their exit, r3: r3's SID in f1's SRGB (16003), then t1's in r3's (23010), or nothing more for the external.

- Node protection cannot protect the neighbor itself, so r2 takes the link's backup, marked `fallback`. So does r6, r1's other neighbor across N.
- The link's backup avoids all of N, as RFC 5286 3.3 has it: r1 does not go across N to r6, though r6 is on it.
- The ring gives no PQ node (5.2) at r1 or r6. The namespace tests have it (`ti_lfa_pq_node`).
- s1's own router has no SID, so the routes to it carry none.
- **The exit.** An inter-area or external route is repaired toward its exit, E, in the area, here r3, and `show.routes` gives it as `exit` (`docs/design/ti-lfa-inter-area.md`). When Q is not E, E's Node-SID follows the repair. Then comes the route's Prefix-SID in E's SRGB, if it has one: t1's last label is 23010, in r3's block, where an intra-area repair would end on 24010, in Q's.
- **What leaves r3.** In the failover with ospfd stopped, while eth1 is still down, r1 pings t1 and 172.16.10.1, and the gate captures on r3's link to s1: t1's packets leave with 30010, t1's index in s1's SRGB, and the external's as plain IP.

## Failover

A flow from r1's loopback to r3's, one packet every 10 ms, counted at r3. r1's port on sw is taken down, so r1's eth1 loses carrier.

Packets are counted by r3's kernel (`Icmp: InEchos` in `/proc/net/snmp`): on a loaded host a capture drops some. Measured on ospflab, 2026-12-07, ospfd at ospfv2 `eb836ee`, FRR 10.2.1, the host at a load near 8 on 6 CPUs. Losses are of 800:

| Failure | ospfd | TI-LFA | Lost |
| --- | --- | --- | --- |
| carrier | stopped (SIGSTOP) | on | 0, 1, 0 |
| carrier | stopped | off | 622 |
| carrier | running, SPF back-off quiet | on | 4, 3, 4, 5 |
| carrier | running, SPF back-off quiet | off | 5, 10 |
| carrier | running, just after N came back | on | 428, 437 |
| carrier | running, just after N came back | off | 441, 443 |
| port out of the bridge, carrier kept | running | on | 72, 81, 75 |

- **The kernel alone.** With ospfd stopped, the kernel takes the backup through f1 when the carrier goes, and nothing is lost. Without it, nothing gets through until ospfd runs again.
- **ospfd running, on a quiet network.** ospfd hears the carrier go at once (`daemon/link_watch.rb`), and its SPF waits 50 ms (RFC 8405's initial delay). It converges on the path through f1 within a few packets, with TI-LFA or without.
- **ospfd running, just after a change: a gap ospfd has.** When N comes back, r1 sends its router-LSA and runs SPF several times. A failure in the next 10 s waits: r1's next router-LSA waits for MinLSInterval (5 s, RFC 2328 12.4), and SPF for the back-off's long delay (5 s, RFC 8405). Meanwhile ospfd has taken eth1 out and run TI-LFA again without it, which withdraws eth1's backups from the kernel. The routes stayed on the dead link, with no backup, for about 4.4 s. Fixed: a route still out of eth1 now keeps its backup until SPF moves it (`docs/design/ti-lfa-held-backups.md`). The rows above were measured before the fix. The gate no longer waits for a quiet back-off before a carrier failure, and checks one just after N came back. BFD with carrier kept was not helped: the kernel keeps the route through eth1, so the flow waited for SPF, 5 s in the long wait (518 lost in CI). Fixed: at BFD Down ospfd takes the repair itself, IP and label routes (`docs/design/ti-lfa-repair-on-detection.md`), and the gate no longer waits for a quiet back-off before that case either.
- **BFD.** With the port out of the bridge, r1 keeps its carrier, and the kernel keeps the dead route. BFD at 300 ms times 3 drops r2 and r6, and ospfd converges. A backup is not used: the kernel takes one only when the carrier goes.

`test/lab/ti_lfa_test.sh` holds the kernel alone to at most 20 lost with TI-LFA and at least 550 without, a failover with ospfd running to at most 100, quiet or just after N came back, and BFD's to at most 200.

## The simulator's behaviours

s1 runs each behaviour of the catalog (`OSPFv2::Fault::BEHAVIOURS`) through its HTTP API, one at a time. r3 reaches t1 through s1.

Measured on ospflab, 2026-12-07:

- `srgb_change` on s1's own router: its SRGB moves to 130000. r3 swaps 23010 to 130010 toward s1, t1's index in s1's block. Stopped, 30010 again. The same on t1 changes nothing at r3: r3 pushes the label in its next hop's block, which is s1's.
- `stale_lsa` on t1: s1 reports t1 gone while t1's LSAs stay. r3 and r1 drop t1, by the two-way check (RFC 2328 16.1). r3 then withdraws its type 4 for t1, and r1 drops t1's external too. Stopped, r3 has t1 again, and r1 both routes and their backups.
- `flap`, once: s1's hellos stop for 5 s. r3 lost its route to t1 after 4.4 s, its dead interval of 4 s, and had it again at 11.6 s.

## What it does not check

- **Labelled packets at the PLR.** The gate sends plain IP. The catalog's packets with a label stack are sent in `test/integration/kernel_ti_lfa_test.rb`, in network namespaces.
- **A label route's backup.** A label route has no backup in the kernel; it switches when ospfd converges (`docs/design/ti-lfa.md`, "The data plane").
- **FRR as the PLR.** Above.
- **The SR faults.** s1 can send them through `/api/fault`; the gate does not, and `test/integration` holds them.

## Running it

```sh
docker build -t ospfv2 --build-context bfd4r=../bfd4r .
docker pull quay.io/frrouting/frr:10.2.1
sudo containerlab deploy -t ospf-tilfa.clab.yml
```

Label routes need the `mpls_router` and `mpls_iptunnel` modules on the host. `test/lab/ti_lfa_test.sh`, from the ospfv2 folder, deploys it, runs the gate, and destroys it.

```sh
docker exec clab-ospf-tilfa-r1 ospf-cli -c 'show ospf backup coverage'
docker exec clab-ospf-tilfa-r1 ip route show 10.255.0.3        # the route, and its backup at metric 120
docker exec clab-ospf-tilfa-f1 vtysh -c 'show ip ospf database segment-routing self-originate json'
```
