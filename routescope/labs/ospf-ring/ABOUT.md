---
title: "OSPF on a ring of point-to-point links: FRR, ospfd and BIRD"
tags: [ospf]
role: main
---
# The router lab on containerlab: a ring

The simulator floods a 5x5 grid to FRR on a LAN. FRR, ospfd and BIRD are joined by a ring of point-to-point links, so a link can fail and traffic take the other way round.

```
       sim 1.1.1.1 (simulated 5x5 grid behind it)
         | eth1  10.99.0.0/24  (broadcast, FRR is the DR)
       frr 2.2.2.2
  eth2 /           \ eth3
 10.0.23.0/30     10.0.24.0/30
  eth1 /           \ eth2
 ospfd 3.3.3.3 --- bird 4.4.4.4
     eth2  10.0.34.0/30  eth1
```

Try: take `frr`'s eth2 down, and ospfd reaches 2.2.2.2 through BIRD. The scenario `ring-failover` does it and measures it: measured on 2026-11-14, ospfd took the route through BIRD, at cost 20, 65 ms after the link went down, and had it back directly, at cost 10, 11 s after the link came up: the adjacency forms again first, and ospfd's SPF back-off (RFC 8405) holds the run that follows for up to 5 s. See ospf-lab's ABOUT.md, "Convergence".

## What it holds

Measured on 2026-11-14 with all four routers up:

- **The simulated area** is ospf-lab's: grid routers `0.R.0.C`, each grid link a /30 in 13.0.0.0/8, `edge` 10.0.0.1 with loopback 10.255.0.1, 42 links.
- **LSAs: 281 on every router.** 31 router and network LSAs (25 grid, edge, sim, FRR, ospfd, BIRD, and FRR's network LSA as DR on the LAN), 50 summaries and 200 externals.
- **Routes: 300 on ospfd and BIRD.** ospf-lab's 294, plus the three ring /30s and the loopbacks 2.2.2.2, 3.3.3.3 and 4.4.4.4. ospfd installs 297: its two ring subnets and its own loopback are connected.
- **Adjacencies:** the simulator Full with FRR, the DR, on the LAN; the three ring links Full, point to point.
- **Timers:** hello 2 s and dead 8 s on every link.

Images: `ospfv2:latest` and `ospfv2-bird:latest`, built in the ospfv2 checkout (`docker build -t ospfv2 --build-context bfd4r=../bfd4r . && docker compose --profile bird build bird`), and FRR (`docker pull quay.io/frrouting/frr:10.2.1`).

Start it from routescope's Labs panel, or in this folder: `sudo containerlab deploy -t ospf-ring.clab.yml`.

## Forwarding

The lab forwards. From any of `frr`, `ospfd` and `bird`, `ping` reaches the other two loopbacks, 2.2.2.2, 3.3.3.3 and 4.4.4.4. A ping with no source leaves from the ring link's address, which OSPF advertises, so the answer comes back. Measured on 2026-12-12: all six pairs answered 17 s after the start. `sim` is the simulator: its grid and edge are LSAs, not routers, and nothing there answers a ping.

## Walkthrough

A teaching walkthrough of the lab, in routescope. Numbers below were measured on 2026-12-09.

### For a viewer

The lab is already running. Everything here is looking: nothing changes the lab. To read a router's tables, click it on the map, press **Inspect**, then **All tables**. **Compare**, **SPF** and **Timers** are in **Lab tools & protocols**, at the top.

1. **The map.** It shows the ring, frr, ospfd and bird, with sim hanging off frr on the LAN. Each box counts its neighbors. In ospfd's OSPF neighbors, ospfd (3.3.3.3) has two in Full: 2.2.2.2 (FRR) and 4.4.4.4 (BIRD). FRR has three: those two, and the simulator 1.1.1.1 on the LAN. The ring links are point to point, so they have no DR. On the LAN, FRR is the DR, since the simulator has priority 0.
2. **The simulated area.** Click the cloud, "simulated area", above sim. It draws a 5x5 grid of routers named 0.R.0.C, and an edge router, 10.0.0.1, behind r5c5: 42 links in all. None of them is a real router. The simulator floods their LSAs to FRR, and FRR floods them round the ring.
3. **The LSDB.** ospfd's LSDB holds 281 LSAs: 30 router LSAs, 1 network LSA (FRR's, as DR on the LAN), 50 summaries and 200 externals. The summaries and externals all come from the edge, 10.0.0.1. Compare puts every router's LSDB side by side. Its Differences tab says "Every router holds the same LSAs."
4. **Routes.** ospfd's OSPF routes has 300 routes. 2.2.2.2/32 is cost 10, next hop 10.0.23.1 on eth1: straight to FRR. 4.4.4.4/32 is cost 10 on eth2. The edge's loopback, 10.255.0.1/32, is cost 115, through FRR and the grid. OSPF FIB has 297: what ospfd put in the kernel. Its own loopback and its two ring subnets are connected, so they are not there.
5. **Costs that differ.** In bird's OSPF routes, 2.2.2.2/32 is cost 10 but 3.3.3.3/32 is cost 20. FRR and BIRD advertise their loopback at metric 0; ospfd advertises its passive loopback at the interface cost, 10. In Compare, LSDB, Router tab, click the router LSA from 3.3.3.3: its stub link 3.3.3.3 has metric 10. The one from 2.2.2.2 has its stub link 2.2.2.2 at metric 0.
6. **A path.** In the map's bar, press **Trace path**, pick ospfd, type 2.2.2.2 and press Show. The path is one hop, ospfd to frr, and back the same way.
7. **SPF runs.** Open SPF, then pick ospfd. Each run has what triggered it, how long it waited, and the SPF and kernel times. ospfd's back-off follows RFC 8405: the first run after a quiet time waits 50 ms; once 500 ms have passed, later runs wait 5 s, until 10 s without a change make it quiet again. The runs from the lab's start show it: the first waited 50 ms, those while the neighbors came up 5000 ms.
8. **Timers.** Timers shows ospfd's timers on a time axis: a hello every 2 s on eth1 and eth2, each neighbor's 8 s inactivity timer, reset by each hello it hears, and the SPF timers.
9. **Events and the timeline.** The Events pane lists what the routers said, newest last: ospfd's neighbors going init, exstart, exchange, full when the lab started, and its SPF runs. The Timeline pane puts the same on a time axis.

The lab is for a ring link that fails. An operator runs that, below; a viewer sees its effect on the map and in the same panes while it runs.

### For an operator

In the Scenarios pane, run `walkthrough` and press Resume at each pause. Each pause says where to look, and gives commands to paste in a node's Shell or CLI. It takes about 70 s, plus the time spent at the pauses. Before each change the run waits 11 s, so ospfd's SPF back-off is quiet again and its first run waits 50 ms.

1. **The lab at rest**, in four pauses: the neighbors; the simulated area and the LSDB; the routes; the SPF runs and timers. As for a viewer, above.
2. **A link in the simulated area fails.** The simulator takes r5c5--edge down: it re-originates two router LSAs without the link, and nothing real goes down. ospfd runs SPF 50 ms later and loses 251 routes, the edge's loopback, summaries and externals; 49 are left. Its LSDB still holds 281 LSAs: the edge's LSAs are there, but the edge cannot be reached. The link comes back, and so do the routes.
3. **A ring link fails.** frr's eth2 goes down, and ospfd's eth1 loses carrier with it. ospfd takes the neighbor down at once, without waiting the 8 s dead interval, and runs SPF 50 ms later. 2.2.2.2/32 moves to cost 20 through BIRD: 161 and 144 ms after the link went down, in two runs. The map's Path from ospfd to 2.2.2.2 now goes through bird, and FRR's traceroute to 3.3.3.3 has two hops.
4. **The ring link comes back.** The interface comes up first, and a run 50 ms later puts 10.0.23.0/30 back. 2.2.2.2 stays at cost 20 until the adjacency is Full, about 2 s later with FRR's next hello. That change comes after the 500 ms learn time, so its run waits 5 s. The route is back at cost 10 7.1 and 7.3 s after the link came up, in two runs.

The scenario checks each of these, so it fails if the lab does not do them.
