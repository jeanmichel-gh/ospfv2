# ospfv2

Simulate an OSPFv2 area behind one LAN or point-to-point interface.

`ospfv2` brings up an OSPF neighbor with a router under test (the DUT) and floods a
synthetic link state database behind it. Use it to load a router with thousands of
LSAs, flap links and watch SPF, or check how a router handles summaries and externals.

It targets Ruby 3.2 and later (CI covers 3.2 to 4.0), uses the standard library and
[bfd4r](https://github.com/jeanmichel-gh/bfd4r), the BFD library ospfd's neighbors use,
and ships as a Docker image. bfd4r is not published yet: clone it beside this
repository, where the `Gemfile` and the image build look for it (`../bfd4r`).

Since 1.0 it has a second mode: `ospfd`, an OSPFv2 router you configure and query with
`ospf-cli` in Junos or IOS terms. It forms adjacencies, floods, authenticates,
computes routes and installs them in the Linux routing table. See
[Router mode](#router-mode-ospfd-and-ospf-cli).

To set it all up on a Mac (an Ubuntu VM under QEMU, Docker, a router lab with FRR),
follow the [user guide](docs/user-guide.md).

## Quick start

```sh
ospfv2 demo --web 8080          # no router, no root: a built-in peer plays the DUT
```

Open http://localhost:8080. You get the adjacency state, the topology graph, every
link with an up/down switch, the LSDB and an event log.

Against a real router:

```sh
ospfv2 init --grid 4x4 > lab.yml     # starter topology, edit interface and router ids
ospfv2 check lab.yml                 # validate, count routers and LSAs
sudo ospfv2 run lab.yml --web 8080   # raw sockets need root or CAP_NET_RAW
```

Without `--web`, `run` opens an interactive console. Type `help` there.

## Topology files

A topology describes the simulated router and the area behind it.

```yaml
simulator:
  router_id: 1.1.1.1
  interface: 192.168.1.123/24   # our address on the segment shared with the DUT
  area: 0.0.0.0
  hello_interval: 10            # must match the DUT; dead_interval defaults to 4x
  network_type: broadcast       # or p2p
  # device: eth1                # bind the raw socket to one interface
  # attach_to: r1c1             # router linked to the simulated router, or none

lsdb:
  link_prefix: 13.0.0.0/30      # router-to-router links are carved from here
  refresh_time: 1800            # re-originate LSAs older than this, in seconds

grid:                           # optional: routers r<row>c<col>, id 0.<row>.0.<col>
  columns: 4
  rows: 4
  metric: 10
  # base_router_id: 10.0.0.0    # then r1c1 is 10.1.0.1

routers:
  - name: edge
    id: 10.0.0.1
    loopback: 10.255.0.1
    networks: [172.16.10.0/24, { prefix: 172.16.20.0/24, metric: 20 }]
    summaries:
      - { prefix: 30.0.0.0/24, count: 25, metric: 10 }     # 25 consecutive /24s
    externals:
      - { prefix: 50.0.0.0/24, count: 100, metric: 20, type: 2, tag: 100 }
    asbr_summaries: [5.5.5.5]

links:
  - { from: r4c4, to: edge, metric: 5 }
  - [r1c1, r2c2, { state: down }]
```

A router with summaries is marked ABR, one with externals ASBR. Links are
point-to-point; each gets a /30 from `link_prefix`. `sim` names the simulated router.
Errors name the exact key, for example `routers[2].externals[0]: unknown key(s) typ`.

See `examples/grid.yml` for a complete file.

The same topology in Ruby:

```ruby
require 'ospfv2/simulator'

topo = OSPFv2::Topology.build do
  simulator router_id: '1.1.1.1', interface: '192.168.1.123/24'
  grid columns: 4, rows: 4, metric: 10
  router 'edge', id: '10.0.0.1' do
    loopback '10.255.0.1'
    externals '50.0.0.0/24', count: 100, metric: 20
  end
  link 'r4c4', 'edge', metric: 5
end

sim = OSPFv2::Simulator.new(topo).start
sim.link_down('r1c1--r1c2')
sim.flap('r2c2--r2c3', count: 5, interval: 10)
```

### Segment routing in the simulator

`segment_routing` turns on SR-MPLS (RFC 8665) for every simulated router, as
isis4r-sim's does:

```yaml
segment_routing:
  srgb: { start: 16000, size: 8000 }   # the defaults
  srlb: { start: 15000, size: 1000 }
  adj_sids: 2                          # optional: each link end a second Adj-SID, B set, first
grid: { columns: 4, rows: 4, sids: 1 } # r1c1 index 1, the next router the next, row by row
routers:
  - { name: edge, id: 10.0.0.1, sid: 100, srgb: { start: 20000, size: 8000 } }
```

Each simulated router, the simulator's own included, then sends a Router Information
LSA with its SRGB and SRLB. A router with a `sid` sends its Node-SID in an extended
prefix LSA, on its first /32 or else on its router ID's /32, which it gets as a stub.
Each link end sends an extended link LSA with an Adj-SID from its router's SRLB; a link
taken down flushes them, and brought up sends them again. The simulator sets the O bit
in its DDs, not in its Hellos, and installs nothing.

`routescope/labs/ospf-sr` is the main lab, four ospfd routers on labels, and
`routescope/labs/ospf-sr-frr` the interop check, two ospfd routers between two FRR
routers. `test/lab/sr_test.sh` runs both and is their gate: the labels each router
holds, its kernel's, a ping across on labels with tcpdump, and a link flap.

## Commands

| Command | What it does |
| --- | --- |
| `run FILE` | Bring up the adjacency. `--web [ADDR:]PORT`, `--console irb\|none`, `--log FILE` |
| `demo [FILE]` | Same, against a built-in peer on an in-memory segment |
| `show FILE` | Print the generated LSDB. `-f junos\|ios\|plain\|json`, `-t TYPE`, `-v` |
| `export FILE` | `-f dot` (Graphviz), `json` or `yaml` |
| `check FILE` | Validate and summarize |
| `init` | Print a starter topology. `--grid CxR`, `--interface ADDR/LEN` |

`run` also takes `-i ADDR/LEN`, `-r ID`, `-a AREA` and `--device DEV` to override
the file, and `--min-ls-interval S` (0 to 5 seconds, default 5) to space two instances
of one LSA. The original flags still work: `ospfv2 -i 192.168.1.10/24 -g 3x3 -S 10 -E 20`.

### Console

```
ospf> state                 neighbor state, DUT, DR, LSA counts
ospf> links "r2"            links with id and state
ospf> down 3                take link 3 down (or down "r1c1--r1c2")
ospf> flap 3, count: 5, interval: 10
ospf> lsdb :ios             the LSDB, Cisco style
ospf> lsa :router, "0.1.0.1"
ospf> refresh               new sequence numbers for every simulated LSA
ospf> aging on
```

Aging is off by default: the simulator's LSAs show the age they were
given, and `aging on` lets it grow. Either way the simulator refreshes
each LSA it originates once it is older than its refresh time (2000 s,
`lsdb.refresh_time` in the topology) on the wall clock, as RFC 2328 12.4
asks, so the routers never see one reach MaxAge.

### Web dashboard and API

The dashboard listens on 127.0.0.1 unless you pass an address. The JSON API behind it:

| Method | Path | |
| --- | --- | --- |
| GET | `/api/state` | neighbor (the adjacency with the DR), neighbors (every router heard, its role and our state with it), counts, graph, links, `changes` (what is not as the topology file says); with SR, a graph node has `srgb` and `sid` |
| GET | `/api/lsdb` | LSA rows, an opaque one with `opaque_type` and `opaque_id`; `?detail=1` decodes them as ospfd's `show.database` does; `/api/lsdb.txt?format=junos\|ios&verbose=1` for text |
| GET | `/api/lsa?type=router&id=0.1.0.1&advr=0.1.0.1` | one LSA, verbose |
| GET | `/api/info` | `daemon`, `version`, `api` and every route served |
| GET | `/api/events?since=N` | events after sequence N; each has `time` (HH:MM:SS), `at` (UTC, ms) and `data` |
| GET | `/api/events/stream?since=N` | the same, one JSON line each as they happen, in ospfd's `events.subscribe` shapes, a keepalive line after 15 quiet seconds; 8 streams at most |
| POST | `/api/links/:id/up\|down\|toggle\|flap\|metric` | flap takes `{"count":3,"interval":5}`, metric `{"metric":20}` |
| POST | `/api/refresh`, `/api/flush`, `/api/aging` | aging takes `{"on":true}` |
| POST | `/api/reset` | puts the area back as its topology file says: links, metrics, withdrawn routes, flushed LSAs, faults, a behaviour, hellos, aging and MinLSInterval, whoever changed them. `/api/state`'s `changes` lists what it will undo. It answers `undone`, that list, and `deferred_ms`, how long MinLSInterval holds the last LSA |
| POST | `/api/lsa/refresh`, `/api/lsa/flush` | one LSA the simulator originates: `{"type":"router","id":"0.1.0.1","advr":"0.1.0.1"}`; an opaque one by type `link_local`, `area` or `domain` and its opaque link state ID: `{"type":"area","id":"4.0.0.0","advr":"0.1.0.1"}` |
| POST | `/api/routes/withdraw`, `/api/routes/advertise` | one of the topology's externals or summaries: `{"router":"edge","prefix":"50.0.0.0/24"}` |
| POST | `/api/min-ls-interval` | `{"seconds":2}`, from 0 to 5 |
| POST | `/api/fault` | floods one LSA of the fault catalog (`OSPFv2::Fault`), from the simulator's router ID or `router`: `{"case":"sid_label_range_zero","router":"10.255.0.7"}`. It answers the finding the entry makes, what the RFC expects, its text and whether it was sent |
| POST | `/api/fault` | with a TI-LFA topology as `case` (`{"case":"ti_lfa_figure_1"}`), floods the whole area of `OSPFv2::Fault::TI_LFA_TOPOLOGIES` behind the simulator, its PLR linked to it at metric 1. It answers the entry: `plr`, `failure`, `destination`, `expect`. The next replaces it |
| POST | `/api/fault/clear` | flushes every fault LSA sent, at MaxAge, and a topology's link |
| POST | `/api/behave` | runs a behaviour of `OSPFv2::Fault::BEHAVIOURS`, by `name` with its parameters: `flap` (`count`, `down`, `up`: the simulator's hellos stopped and sent again), `stale_lsa` (`router`: its neighbors drop their links to it, its own LSAs left as they were), `srgb_change` (`router`, `start`: its SRGB moved). It answers the entry, its parameters and what it changed. One at a time |
| POST | `/api/behave/stop` | ends the behaviour and undoes it |
| GET | `/api/faults` | the catalog, the TI-LFA `topologies`, the `behaviours` and the one running, and the fault LSAs sent and not cleared |

POST requests need an `X-OSPFv2: 1` header. It stops other web pages from driving the
simulator through your browser.

## Router mode: ospfd and ospf-cli

`ospfd` runs OSPFv2 on the host's interfaces. It forms adjacencies
(broadcast with DR/BDR election, point-to-point, passive), keeps the database in sync,
originates router and network LSAs, authenticates packets, and computes the routing
table: intra-area, inter-area and external type 1 and 2 routes, with equal-cost
multipath. SPF runs with the RFC 8405 back-off (50 ms after a quiet spell, slower while
the network keeps changing). The routes go into the Linux routing table over netlink.

ospfd needs CAP_NET_RAW for OSPF packets and CAP_NET_ADMIN for routes (root has both).

```sh
sudo bin/ospfd -f /etc/ospfv2/ospfd.conf      # foreground; -l FILE to log to a file
sudo bin/ospf-cli                             # interactive
sudo bin/ospf-cli -c 'show ospf neighbor'     # one command
```

The management socket is `/run/ospfv2/ospfd.sock` (`-s` on both, or `OSPFV2_SOCKET`).
It is mode 0660: root, plus the group given with `ospfd -g GROUP`.

### Configuring

Configuration works like Junos: `configure`, then `set` and `delete` statements, then
`commit`. Every word can be cut to a unique prefix, Tab completes, and `?` lists what
can come next.

```
ospf> configure
ospf# set routing-options router-id 1.1.1.1
ospf# set protocols ospf area 0 interface eth1 interface-type p2p
ospf# set protocols ospf area 0 interface eth1 authentication md5 1 key "secret"
ospf# set protocols ospf area 0 interface lo passive
ospf# show | compare
ospf# commit
ospf# exit
```

| Statement under `protocols ospf area A interface IF` | Default |
| --- | --- |
| `interface-type broadcast\|p2p` | broadcast |
| `metric 1..65535` | 10 |
| `priority 0..255` | 1 |
| `hello-interval`, `dead-interval`, `retransmit-interval`, `transit-delay` (seconds) | 10, 4 x hello, 5, 1 |
| `mtu 576..65535`, `mtu-ignore` | 1500 |
| `passive` | off: advertise the subnet, no hellos |
| `disable` | off: keep the statements, do not run OSPF |
| `authentication simple-password PW` | none |
| `authentication md5\|hmac-sha-1\|hmac-sha-256\|hmac-sha-384\|hmac-sha-512 ID key SECRET` | none |
| `authentication send-key ID` | highest key id |

Several keys can be configured at once. Every one is accepted, the send key signs.
That is how keys roll over without dropping adjacencies.

`commit check` validates without applying, `compare` shows uncommitted changes,
`rollback N` loads one of the last 9 committed versions, `discard` drops changes.
Commit writes the file given with `-f` (mode 0600, as `set` lines) and keeps the
previous versions next to it as `ospfd.conf.rollback.N`. `kill -HUP` reloads the file.

### Areas and external routes

Interfaces in the backbone and another area make ospfd an area border router: it sets
the B bit and tells each area about the others with summary-LSAs (and about AS
boundary routers with type 4 summaries), as RFC 2328 12.4.3 says. As on most
implementations (RFC 3509), a router in two areas without the backbone is not an
area border router, and one whose backbone has no neighbor uses every area's
summaries.

A stub area takes no external routes; its area border routers send a default route
instead, and with `no-summaries` nothing else (totally stubby):

```
set protocols ospf area 1 stub
set protocols ospf area 2 stub default-metric 10 no-summaries
```

An NSSA (RFC 3101) keeps AS externals out too, but routers inside may bring their own
routes in as type 7 LSAs. The area border router with the highest router id, among
those also on the backbone, translates them into AS externals for the rest of the
network; one that loses the role keeps translating for 40 seconds, so routes do not
flap.

```
set protocols ospf area 3 nssa
set protocols ospf area 4 nssa default-lsa default-metric 10 metric-type 1
set protocols ospf area 5 nssa no-summaries
```

`default-lsa` makes the border router send a type 7 default into the area;
`no-summaries` sends a plain default route and nothing else.

Every router in the area must agree on stub or NSSA, or they will not become
neighbors. Changing it restarts the area's interfaces.

An area with no backbone interface can reach the backbone through a virtual link
across another area, to an area border router of that area:

```
set protocols ospf area 0 virtual-link neighbor-id 2.2.2.2 transit-area 1
```

It comes up when area 1 reaches 2.2.2.2, costs what that path costs, and takes the
interface timers and authentication statements. `show ospf interface` lists it as
`vl-2.2.2.2`. Its packets follow the kernel routing table, so with `routing-options
kernel no-install` only a far end one hop away can be reached. One virtual link per
far end router.

External routes are advertised through an export policy, as on Junos. The host's own
networks (`direct`) and static routes in the kernel (`static`) are the sources.

```
set policy-options policy-statement EXPORT term lan from protocol direct
set policy-options policy-statement EXPORT term lan from route-filter 192.0.2.0/24 exact
set policy-options policy-statement EXPORT term lan then external type 1
set policy-options policy-statement EXPORT term lan then accept
set policy-options policy-statement EXPORT term statics from protocol static
set policy-options policy-statement EXPORT term statics then metric 50
set policy-options policy-statement EXPORT term statics then tag 100
set policy-options policy-statement EXPORT term statics then accept
set protocols ospf export EXPORT
```

Terms are tried in order. `route-filter` takes `exact` (the default), `orlonger`,
`longer` or `upto /N`. `then` sets `metric` (default 20), `external type 1|2`
(default 2) and `tag`, and `accept` or `reject` ends the policy. A route no term
accepts is not exported. New addresses and static routes are picked up within 5
seconds.

### Routes in the kernel

ospfd installs every OSPF route that goes through a gateway. Networks the host sits
on are already connected routes and are left alone. Equal-cost paths go in as one
multipath route.

| Statement under `routing-options kernel` | Default |
| --- | --- |
| `metric 1..4294967295` | 20: the kernel route metric, lower wins between routes to one prefix |
| `protocol 5..255` | 89: the protocol id on our routes (`ip route show proto 89`); ids other daemons use are refused |
| `table ID` | 254, the main table |
| `no-install` | off: compute routes, install none |

Only routes carrying our protocol id are ever read, changed or deleted, so routes from
FRR (188), static routes and DHCP are safe. A new route never overwrites another route
to the same prefix at the same metric: it is refused and reported instead. Changes to
our own routes go in as replace, so a route never disappears while it changes; deletes
go last. If the protocol id or table changes, or install is turned off, routes left
under the old settings (after a crash, say) are removed. A route the kernel refuses is retried
every 5 seconds and shown in `show route protocol ospf`. Every 60 seconds the kernel
is read back and any drift repaired, with a log line per repair.

On a clean stop the routes are withdrawn. After a crash they stay in the kernel; the
restarted ospfd keeps them until OSPF has converged (every interface up and past its
DR election, every adjacency Full, no route change for 10 seconds; 60 seconds at most,
longer while a database exchange is still running), then removes the
ones it no longer has, so traffic it forwards has no gap. Traffic back to the router
still drops while the neighbors rebuild their adjacencies: avoiding that needs graceful
restart, which is not implemented yet.

A metric, authentication or BFD change applies without touching adjacencies. Other changes
to an interface restart it. An interface that does not exist yet, is down or has no
IPv4 address waits, and starts within 5 seconds of appearing.

### BFD

`bfd-liveness-detection` on an interface runs BFD (RFC 5880, 5881) for each neighbor
there, through `bfdd4r`, the BFD daemon from [bfd4r](https://github.com/jeanmichel-gh/bfd4r).
ospfd is its client `ospfd`. The Docker image starts `bfdd4r` beside whatever it runs
(its entrypoint is `with-bfdd4r`); on a host, run `bfdd4r` yourself.

```
set protocols ospf area 0 interface eth1 bfd-liveness-detection minimum-interval 300
set protocols ospf area 0 interface eth1 bfd-liveness-detection multiplier 3
```

| Statement | Default |
| --- | --- |
| `minimum-interval 1..255000` | bfdd4r's, 300 ms: transmit and receive interval, in milliseconds. bfdd4r refuses less than 300 ms |
| `multiplier 1..255` | 3: packets missed before the session goes down |

The statement alone takes bfdd4r's timers. What it does (RFC 5882):

* A neighbor at 2-Way or above gets a session to its interface address. It is let go
  when the neighbor goes Down.
* A session that was Up and goes Down takes the neighbor Down, with the event
  `BFD down` (10.1.2). A session going AdminDown, on either end, does nothing (4.2).
* A neighbor never waits for BFD: OSPFv2 cannot say it runs BFD (4.1).
* If `bfdd4r` is not running, or goes away, the neighbors stay up without BFD, with one
  warning. When it answers again the sessions are asked for again.

`show.neighbors` gives each neighbor's session as `bfd`: `up` or `down`, absent when its
interface runs no BFD. `routescope/labs/ospf-bfd` is the interop check with FRR.

### Segment routing (SR-MPLS)

`source-packet-routing` turns on SR-MPLS (RFC 8665), and opaque with it.

```
set protocols ospf source-packet-routing srgb start-label 16000 index-range 8000
set protocols ospf source-packet-routing srlb start-label 15000 index-range 1000
set protocols ospf source-packet-routing node-segment ipv4-index 1
set protocols ospf area 0 interface lo passive
set protocols ospf area 0 interface eth1 no-adjacency-sid
```

| Statement | Default |
| --- | --- |
| `srgb start-label`, `index-range` | 16000, 8000 labels: the Segment Routing Global Block |
| `srlb start-label`, `index-range` | 15000, 1000 labels: the local block Adj-SIDs come from |
| `node-segment ipv4-index` | none: the Node-SID on the router ID's /32, which a passive interface must hold |
| `no-adjacency-sid` on an interface | Adj-SIDs on: no Adj-SID for the neighbors there |
| `explicit-null` | off: NP and E on our Node-SID, so the hop before us sends label 0 (Junos's) |

`node-segment ipv4-index` is Junos's statement. Juniper's OSPF page has no `srgb`,
`srlb` or `no-adjacency-sid`; they are ospfd's own, as FRR's `global-block` and
`local-block`. A commit is refused when the blocks overlap, pass label 1048575, or the
index is past the SRGB.

ospfd then sends, in each area: its SRGB, SRLB and algorithm 0 in the Router
Information LSA; its Node-SID in an extended prefix LSA (in the loopback's area); and an
Adj-SID for each adjacency in an extended link LSA, a LAN Adj-SID on a broadcast link.
An area border router gives each prefix it summarizes the SID of its route, NP set.

#### Link attributes for flex-algo

An interface may carry link attributes, which flex-algo reads (RFC 9492, RFC 9350
section 12). They need `source-packet-routing`.

```
set protocols ospf admin-groups red 1
set protocols ospf area 0 interface eth1 admin-group red
set protocols ospf area 0 interface eth1 delay-metric 5000
set protocols ospf area 0 interface eth1 te-metric 100
set protocols ospf area 0 interface eth1 srlg 10
```

| Statement | What |
| --- | --- |
| `admin-groups NAME BIT` | a name for an administrative group (a link color), bit 0 to 1023 |
| `admin-group NAME` on an interface | the link's groups, by name; several lines for several |
| `delay-metric` on an interface | the link delay in microseconds, 1 to 16777215 |
| `te-metric` on an interface | the TE metric, 1 to 4294967295 |
| `srlg N` on an interface | the link's shared risk link groups; several lines for several |

These are ospfd's own statements. Junos names admin groups under `protocols mpls`,
bits 0 to 31, and ospfd has no MPLS tree. A commit is refused for a group name not
under `admin-groups`, or for any of these without `source-packet-routing`. On a passive
interface they are not sent, with a warning.

ospfd sends them in one ASLA sub-TLV with the X bit, in the extended link LSA of each
link of the interface: the groups as an Extended Admin Group, the delay as the average
and as both min and max. A link with attributes gets an extended link LSA even under
`no-adjacency-sid`. `show.topology` gives what each router sends.

#### Flexible algorithms

ospfd takes part in flexible algorithms 128 to 255 (RFC 9350), and sends their
definitions (FADs). The definition goes under `routing-options`, Junos's place;
participation under `source-packet-routing`.

```
set routing-options flex-algorithm 128 definition metric-type delay-metric
set routing-options flex-algorithm 128 definition priority 200
set routing-options flex-algorithm 128 definition admin-groups exclude red
set protocols ospf source-packet-routing flex-algorithm 128 node-segment ipv4-index 101
set protocols ospf source-packet-routing flex-algorithm 129
```

| Statement | What |
| --- | --- |
| `routing-options flex-algorithm N definition metric-type igp-metric\|delay-metric\|te-metric` | the FAD's metric type; igp by default |
| `... definition priority P` | the FAD's priority, 0 to 255; 0 by default |
| `... definition admin-groups exclude\|include-any\|include-all NAME` | the FAD's admin group rules, names from `protocols ospf admin-groups` |
| `... definition srlg exclude N` | SRLGs to exclude (ospfd's own statement) |
| `source-packet-routing flex-algorithm N` | OSPF is configured for N |
| `source-packet-routing flex-algorithm N node-segment ipv4-index I` | the router ID's Prefix-SID for N |
| `source-packet-routing flex-algorithm N no-participate` | configured for N, not taking part; the FAD is still sent |

In each area ospfd picks the winning FAD (RFC 9350 section 5.3): highest priority, then
highest router ID, from the RI LSAs of the area and the AS-scoped ones of routers SPF
reaches. When the winner uses something ospfd does not support (a calculation type
other than 0, a metric type past 2, a flag such as M, an unknown sub-TLV), or there is
no FAD, ospfd stops taking part in N, with the reason. Taking part, it lists N in
SR-Algorithm and sends N's Prefix-SID. A commit refuses an unknown admin group, an index
past the SRGB, or one index for two algorithms. `show.flex_algo` gives a row per area
and algorithm: `participating`, `reason`, `winner`, `candidates`, `routes`, `pruned` and
`findings`. In ospf-cli: `show ospf flex-algorithm` or `show ip ospf flex-algo`.

Taking part in N, ospfd computes N's tree in each area (RFC 9350 section 13): only
routers that list N, each link pruned by the FAD's rules in order (exclude admin
groups, exclude SRLGs, include-any, include-all, then a missing metric), at the FAD's
metric: the IGP's, the link's min delay, or its TE metric, as `show.topology` reads
them. A delay of 2^24 - 1 or a TE metric of 2^32 - 1 is a last resort; a path is capped
at 0xFFFFFFFF. Each prefix with a Prefix-SID for N and a path in N's tree gets a label
route, N's index in our SRGB, toward the next hop's label for it; with no path, no label
route, so the label is dropped (section 14.1). IP routes stay on algorithm 0, and so do
inter-area and external prefixes until the M flag. An index algorithm 0 already uses is
`prefix_sid_duplicate`. `routes` lists N's prefixes with their index and label; `pruned`
each link left out and the rule. `show.labels` gives each label's `algorithm`, and
`show mpls label` an Algo column. TI-LFA protects N's label routes too, each on N's own
graph: its routers, links and metric, its Node-SIDs, and only the Adj-SIDs of links N keeps
(RFC 9855 section 8, RFC 9350 section 14.1; `docs/design/ti-lfa-flex-algo.md`).

After each SPF run, and when an SR LSA or an adjacency changes, ospfd works out its label
table (RFC 8665, RFC 8660): each route's in-label is its index in our SRGB; toward a
next hop that advertised the SID, pop (or label 0 with NP and E), else the index in that
neighbor's SRGB; each Adj-SID pops. Two prefixes with one index get no label. Only
routers SPF reaches count. `show.labels` gives the table, `show.segment_routing` our
blocks, our Adj-SIDs and each SR router per area, and `show.routes` a route's `sid` and
each next hop's `label`. In ospf-cli: `show ospf segment-routing` and `show mpls label`,
or `show ip ospf segment-routing` and `show mpls forwarding-table`.

With routes going into the kernel, the labels go too, over netlink, with ospfd's
protocol id: a label route per in-label (`ip -M route show proto 89`), and on each IP
route the label its next hop pushes (`encap mpls`). ospfd sets `net.mpls.conf.IF.input`
on its interfaces and checks `net.mpls.platform_labels` against the top of its blocks.
The host loads `mpls_router` and `mpls_iptunnel` and sizes the label table. Without them
ospfd says why, once, keeps sending its SIDs and installs IP routes only. `show.fib`
gives the label routes against the kernel, as it does routes, and `labels_on`.

### TI-LFA

TI-LFA (RFC 9855) works out, before a link fails, the repair each route through it
would take: the post-convergence path, as SR labels. It needs `source-packet-routing`.
The statements are Junos's:

```
set protocols ospf backup-spf-options use-post-convergence-lfa
set protocols ospf backup-spf-options use-source-packet-routing
set protocols ospf backup-spf-options maximum-labels 30
set protocols ospf area 0 interface eth1 post-convergence-lfa
set protocols ospf area 0 interface eth2 post-convergence-lfa node-protection
set protocols ospf spf-options microloop-avoidance post-convergence-path delay 5000
```

| Statement | What |
| --- | --- |
| `post-convergence-lfa` on an interface | link protection for the routes through it |
| `post-convergence-lfa node-protection` | protection against the neighbor, falling back to the link |
| `backup-spf-options use-post-convergence-lfa` | required with it, as on Junos |
| `backup-spf-options use-source-packet-routing` | required with it: the repairs are SR labels |
| `backup-spf-options maximum-labels` | the most labels a backup pushes, 2 to 30, default 30 |
| `spf-options microloop-avoidance post-convergence-path delay` | hold a repair after SPF, 100 to 60000 ms; off when absent (below) |

A commit with `post-convergence-lfa` and without the other two, or without
`source-packet-routing`, is refused by name. `maximum-labels` is ospfd's range: Junos's
is 2 to 5, default 3, which would refuse RFC 9855 Figure 1's four labels; 30 is the
most the kernel pushes. On a broadcast interface the failure is our link to the network,
so the repair avoids the whole segment (RFC 5286 section 3.3).

With `node-protection` the failure is the neighbor the route goes through, on any of its
links to us; on a broadcast interface, the neighbor and our link to the network together.
A route node protection leaves unprotected takes the link's backup where there is one,
marked `fallback`: the neighbor's own prefixes always do. A route over a network through
several of its routers has no one neighbor to avoid, and takes the link's backup too.
`show.ti_lfa` then has a row per neighbor, `mode` `node`.

After each SPF run and label table, each intra-area route whose next hops all leave on a
protected interface gets a backup: a next hop and the labels, top first, as RFC 9855
section 7.1 has them. A route with another next hop is ECMP. A route through a virtual
link is unprotected.

An inter-area or external route is repaired toward its exit in the area: an ABR, the
ASBR, the ABR with a type 4 for it, or the exit of the route to its forwarding address
(RFC 5286 section 6.3.1). The exit is the one the network converges to after the failure.
The labels are the repair's, the exit's Node-SID in Q's SRGB unless Q is the exit, then
the route's Prefix-SID in the exit's SRGB. An area where RFC 5286 section 6.3 says a
path can leave and come back leaves these routes unprotected: `virtual_link` (a virtual
link crosses it), `alternate_abr` (an ABR with no adjacency in the backbone, seen from the
backbone), `asbr_in_areas` (the ASBR is an ABR, or reached in several areas) and
`external_in_areas` (the prefix's ASBRs or forwarding addresses are reached in different
areas). A router sees these cases only as far as its own database shows them; an internal
router does not see an alternate ABR. `docs/design/ti-lfa-inter-area.md` has the rule.

With routes going into the kernel, each backup goes in beside its route, at the kernel
metric plus 100 (120 by default), with ospfd's protocol id: one next hop, its labels in
one `encap mpls`. ospfd sets `net.ipv4.conf.{all,default,IF}.ignore_routes_with_linkdown`
to 1 for each TI-LFA interface, so when a link loses carrier the kernel passes over the
route through it and takes the backup, with no daemon in the way. When it cannot set
them, it says why once, and the backups are computed and shown only. A backup that
pushes labels needs the host to take MPLS too (above). Label routes have no backup in
the kernel: they switch when ospfd converges. A commit is refused with a kernel `metric`
above 4294967195, which leaves no room for the backups.

A link that loses carrier takes its interface down at once (RFC 2328 section 9.2,
InterfaceDown): its neighbors go and SPF runs, so ospfd converges without waiting for
BFD or the dead interval. ospfd hears it from the kernel, a netlink socket in the
`RTNLGRP_LINK` group, and reads `IFF_RUNNING` beside `IFF_UP`; it still reads its
interfaces every 5 seconds as well. Until carrier is back, `show.interfaces` lists the
interface as pending, "no carrier". This is for every interface, with TI-LFA or not.

`show.routes` gives a covered route `backup` (`address`, `interface`, `labels`, `case`,
`protects`, `path`, `p`, `q`, and `exit` for an inter-area or external route), or `{ "ecmp": true }`, or `unprotected` with the reason;
`show.labels` the same on a Prefix-SID's label route, a flexible algorithm's too, its
backup with `algorithm`. A label route of N left with no repair while its route still goes
out the failure is `withdrawn: true`, with no next hop, until N's tree moves it.
`show.ti_lfa` gives per area the trees, the time, each protected interface's counts per
algorithm (`algorithm`, one row each), and `kernel`: whether the backups go
into the kernel. A held backup of N that no longer fits N (another FAD won, a link it uses
is pruned, a label it pushes is gone) is unprotected, `constraints_changed`. `show.fib` gives each backup route as a row with `backup: true`, its
next hop's `labels` a list, top first.

When a TI-LFA interface's neighbor leaves Full while the interface stays up (BFD
Down, the dead interval), or the interface goes, ospfd takes the repair at once, before
SPF (RFC 5286 section 4, RFC 9855 section 1): a route that kept another next hop drops
the failed one, and a route that kept none takes its backup's next hop and labels, its
Prefix-SID's label route too. It lasts until SPF moves the route.
`show.routes` and `show.labels` mark that backup `active: true`, `show.fib` the route's
row `repair: true`, and the `ti_lfa` event says when a repair starts and ends
(`repair`). ospf-cli says "TI-LFA repair until SPF" on the route's line. In ospf-cli: `show ospf backup
coverage` and `show ospf backup spf`, or `show ip ospf fast-reroute prefix-summary` and
`show ip ospf rib`.

**Holding the repair** (`docs/design/ti-lfa-hold.md`). When SPF moves a route off its
repair, a neighbor that has not converged yet can send the traffic back: a micro-loop
(RFC 5286 section 4.1, its Figure 5). With `spf-options microloop-avoidance
post-convergence-path delay`, ospfd keeps such a route on its repair in the kernel, IP
and label route, for the delay. Only after an SPF run whose one change, against the
database the last run read, is one local failure; and only for a route whose new next
hops were not loop-free before the failure (RFC 5286 Inequality 1). A route with no
repair, or whose new primary was loop-free, goes in at once. It is Junos's statement,
its local case only: a local link down, not remote events or link up. The routing table
takes SPF's routes at once; only the kernel waits. Anything else that changes ends the
hold: the routes stay on a repair that is still up, or take a next hop proved safe, or
are withdrawn, until the next SPF run. `show.ti_lfa` gives `hold_delay_ms` and `hold`
(`until`, `remaining_ms`, `routes` per algorithm, `failure`, `state`, and `reason` once
it ended), `show.timers` the `ti_lfa_hold` timer, and the `ti_lfa` event a `repair` with
`held` when it starts and `ended` with a `reason` (`delay`, `change`, `failure` or
`config`) when it ends. `show ospf backup coverage` names it. RFC 8333 section 5.4 holds
the whole update, the RIB and the FIB; ospfd holds only the routes RFC 5286 section 4.1
says loop, and not the routing table.

`routescope/labs/ospf-tilfa` is the lab for TI-LFA: six ospfd routers and FRR in a ring,
a broadcast network, and the simulator. `test/lab/ti_lfa_test.sh` is its gate: the
repairs read back as the routers forward them, the kernel's backups, a flow through a
lost carrier with ospfd stopped and running, BFD, and the simulator's behaviours.

### Opaque LSAs

`opaque` turns on opaque LSAs (RFC 5250). It is ospfd's own statement, as FRR's
`capability opaque`; Junos has none.

```
set protocols ospf opaque
```

With it, ospfd sets the O bit in its DDs (not in Hellos), and holds and floods types 9,
10 and 11, each in its scope: a type 9 on its link, a type 10 in its area, a type 11
through the AS but not into a stub area or NSSA. It sends them only to neighbors that
set O. Without it, every packet is as before, and an opaque LSA is dropped as an
unknown type. Turning it on or off takes every adjacency down, so they form again.

`show.database` gives opaque rows `scope` `link`, `area` or `as`, `opaque_type` and
`opaque_id`; a link row has `interface`. `show.neighbors` gives `opaque`: whether the
neighbor set O in its DDs.

With opaque on, ospfd sends a Router Information LSA (RFC 7770) in each area: type 10,
4.0.0.0, with the capabilities TLV and no bits set. With SR (`docs/design/sr-ospf.md`)
it adds the SR-Algorithm, SID/Label Range and SRLB TLVs. `show.database` with
`detail` decodes an RI LSA's TLVs, and an extended prefix or extended link LSA's
(RFC 7684) with their Prefix-SID, Adj-SID and LAN Adj-SID sub-TLVs; an unknown TLV is
kept as `type` and `hex`. For flex-algo (RFC 9350) it decodes the FAD TLV
(`flex-algo-definition`) with its sub-TLVs, and the FAPM (`fapm`) under an extended
prefix; ospfd neither sends nor uses them yet.

### Show commands

Junos forms print Junos style, IOS forms print IOS style.

| Junos | IOS |
| --- | --- |
| `show ospf neighbor [detail]` | `show ip ospf neighbor [detail]` |
| `show ospf interface [detail]` | `show ip ospf interface [brief]` |
| `show ospf database [router\|network\|netsummary\|asbrsummary\|external] [detail]` | `show ip ospf database [router\|network\|summary\|asbr-summary\|external]` |
| `show ospf overview` | `show ip ospf` |
| `show ospf route [detail]` (computed) | `show ip ospf route` (computed, FRR style) |
| `show route protocol ospf` (in the kernel) | `show ip route ospf` (in the kernel) |
| `show ospf log` (SPF runs) | `show ip ospf statistics` (SPF runs) |
| `show ospf log run N` (one run) | |
| `show ospf events` | `show ip ospf events` |
| `show ospf statistics` (packets) | `show ip ospf traffic` |
| `show ospf timers` | `show ip ospf timers` |
| `show ospf topology area AREA\|external` (the LSDB as nodes) | `show ip ospf topology area AREA\|external` |
| `show ospf backup coverage` (TI-LFA per interface and algorithm) | `show ip ospf fast-reroute prefix-summary` |
| `show ospf backup spf` (each route's backup) | `show ip ospf rib` |
| `show ospf flex-algorithm` (the winning definitions, taking part) | `show ip ospf flex-algo` |
| `clear ospf neighbor [ROUTER-ID]` | `clear ip ospf process` |
| `monitor ospf events [KIND]` (live, Ctrl-C stops) | `monitor ip ospf events` |
| `show configuration` | |

Pipes: `| match REGEX`, `| except REGEX`, `| count`, `| last N`, `| display json`,
`| display set` (configuration). `include` and `exclude` work as on IOS. `monitor`
takes `| match` and `| except`.

### Management API

ospf-cli is one client of ospfd's management API: JSON lines over the Unix socket, one
request and one reply per line.

```
-> {"id": 1, "method": "show.neighbors", "params": {}}
<- {"id": 1, "result": [...]}
```

`api.info` returns ospfd's version, the API version, the methods and the event kinds.
The methods: `show.overview`, `show.neighbors`, `show.interfaces`, `show.database`,
`show.routes`, `show.fib`, `show.labels`, `show.segment_routing`, `show.ti_lfa`, `show.flex_algo`, `show.spf`, `show.topology`,
`show.log`, `show.statistics`, `show.timers`, `show.configuration`, `config.load`, `config.replace`, `config.compare`, `config.changed`,
`config.commit`, `config.discard`, `config.rollback`, `config.history`,
`clear.neighbors`, `events.subscribe` and `events.unsubscribe`. `config.load` adds set
lines to the candidate; `config.replace` makes them the whole candidate, like Junos
`load override` (a console restoring a saved file uses it).

`show.topology` gives one area's LSDB as nodes, links and prefixes, with whether the
last SPF run reached each node: `{"area": "0.0.0.1"}`, or `{"scope": "as"}` for the AS
external LSAs by ASBR. It is what a BGP-LS Producer reads (RFC 9552); a LAN is a node
named `DR:address`. A configured area with no interface up has no nodes. `docs/design/ospf-topology.md` has its fields. Read it again after
a `topology` event for that area or scope.
Each link also gives its attributes for flex-algo, those sent: `affinity` (group
bits), `te_metric`, `delay` (`min`, `max`, `average`, in microseconds) and `srlg`, read
as RFC 9492 section 5 says. A router whose attributes break a rule has
`link_findings`, each with its `name`, `clause` and `detail`.

`events.subscribe` turns the connection into a stream of events, one per line, with a
keepalive line every 15 seconds when nothing happens. Use a second connection for
requests meanwhile; `events.unsubscribe` ends the stream.

```
-> {"id": 2, "method": "events.subscribe", "params": {"kinds": ["neighbor", "spf"], "since": 120}}
<- {"id": 2, "result": {"seq": 131, "replayed": 3, "kinds": ["neighbor", "spf"]}}
<- {"event": {"seq": 128, "time": "2026-10-28T03:18:31.004Z", "level": "info", "kind": "neighbor",
     "interface": "eth0", "message": "neighbor 2.2.2.2@10.99.0.20: loading -> full (loading_done)",
     "data": {"router_id": "2.2.2.2", "address": "10.99.0.20", "from": "loading", "to": "full", "event": "loading_done"}}}
<- {"keepalive": "2026-10-28T03:18:46.010Z", "seq": 131}
```

Both parameters are optional: `kinds` limits the stream, `since` first replays the
events numbered above it, from the last 2000 ospfd keeps. Every event has a number, a
time, a level, a kind, a message and, for most kinds, structured `data`:

| Kind | When | Data |
| --- | --- | --- |
| `neighbor` | A neighbor appears or changes state | `router_id`, `address`, `from`, `to`, `event` |
| `interface` | An interface changes state or is removed | `from`, `to`, `event` |
| `dr` | The DR or BDR changes | `dr`, `bdr` |
| `drop` | A packet is dropped | `what`, `reason`, and `finding` when a rule of `core/validation.rb` says why |
| `spf` | Every SPF run | `duration_ms`, `routes`, `added`, `changed`, `removed`, `reasons`, `prefixes` (the first 50, `+`, `~` or `-` in front) |
| `routes` | An SPF run changed routes | `added`, `changed`, `removed` |
| `spf_skipped` | SPF skipped a bad LSA | `why` |
| `topology` | After each SPF run, once per area and once for the AS; after a change to our own summaries and externals, which run no SPF | `area` or `scope` (`as`), `run` |
| `lsa` | One of our LSAs is flushed, or an LSA reaches MaxAge | `change`, `lsa_type`, `ls_id`, `advr`, `seq` |
| `sr_finding` | An SR finding first appears (`core/validation.rb`) | `finding`, `rfc`, `action` (`ignored` or `no_label`), `area`, `router_id`, `lsa` |
| `ti_lfa` | What a TI-LFA interface protects changes, or TI-LFA turns on or off; or a repair starts or ends, one event per algorithm | `enabled`, `protecting` (per interface and algorithm: `area`, `interface`, `neighbor` or `network`, `mode`, `protected`, `ecmp`, `fallback`, `unprotected`, `held`, `algorithm`); or `repair` (`interface`, `neighbor`, `reason`, `routes`, or `ended` and `routes`; or a hold, `held`, `routes`, `until`, or `ended`, `reason`, `routes`; and `algorithm`) |
| `flex_algo` | A flexible algorithm's winner, participation or reason changes | `area`, `algorithm`, `participating`, `winner`, `reason` |
| `router` | The router starts or stops | `state`, `router_id` |
| `virtual_link` | A virtual link comes up or goes down | `to`, `neighbor_id`, `cost` |
| `bfd` | A BFD session is wanted, let go or changes state; bfdd4r answers or is lost | `peer`, `from`, `to` (`wanted`, `released`, or a BFD state), `diag`; or `bfdd4r` (`connected`, `lost`); or `peer`, `error` |
| `commit` | A commit | `comment`, `changes`, `statements` (the first 50, secrets hidden), `saved` |
| `log` | Anything else | none |

A reader too slow to keep up loses the oldest events rather than holding up the router;
it then gets an `overflow` event with the number lost.

## Docker

```sh
docker build -t ospfv2 --build-context bfd4r=../bfd4r .
docker run --rm -p 8080:8080 ospfv2                    # the demo
docker run --rm --network host --cap-add NET_RAW \
  -v $PWD/lab.yml:/work/lab.yml ospfv2 run lab.yml --web 0.0.0.0:8080
```

### Capturing and dissecting packets

`ospfv2 capture` runs tcpdump on an interface (or reads a pcap file with `-r FILE`, `-r -` for
stdin) and prints each OSPF packet dissected, one JSON line per packet: every field with its
byte offset, length and bit mask, every byte in a field, checksums verified. A console uses it
to decode packets at the byte level. The TLVs of the RI, extended prefix and extended link
LSAs are nested fields; each SR TLV, link attribute and flex-algo TLV has a `key`
(`prefix-sid`, `adj-sid`, `sid-label-range`, `asla`, `te-metric`, `flex-algo-definition`,
`fapm` and the like) that a filter can search. Next to a router of the lab:

    docker run --rm --network container:ospfv2-frr-1 --cap-add NET_RAW --cap-add NET_ADMIN \
      ospfv2 capture -c 5

`docker-compose.yml` has these setups:

* `docker compose up ospfv2` runs `./lab.yml` on the host network against a real router.
* `docker compose --profile frr up -d sim frr` puts FRRouting ospfd in the DUT seat. Then
  `docker compose exec frr vtysh -c "show ip ospf database"`.
* `docker compose up -d ospfd` adds ospfd as a third router on the bridge, once the
  simulator is Full. Then `docker compose exec ospfd ospf-cli`.

The bridge lab reads its configurations from a lab folder, one folder per node
(`sim/`, `frr/`, `ospfd/`, `bird/`) plus `lab.yml`, mounted read-write so saved
configurations land back in it. `LAB` selects the folder; without it, the lab in
`routescope/labs/ospf-lab` is used. routescope's `routescope-labs install ospfv2/ospf-lab`
copies it into `~/labs/ospfv2/ospf-lab` and makes it a git repository. `ospfv2 lab new
DIR` still does the same for one release, with commits signed `lab <lab@configs>`.

The simulator containers drop every capability except `NET_RAW`. ospfd keeps Docker's
defaults plus `NET_RAW` and `NET_ADMIN`, to write its configuration and install routes.

## How it behaves

* The simulated router has priority 0. On a broadcast segment the DUT must be the DR.
  Updates and acks go to AllDRouters (224.0.0.6), as RFC 2328 13.3 asks of a DROther.
* Until the adjacency is Full, the simulated router advertises the segment as a stub.
  Once Full it advertises a transit link to the DR, or a point-to-point link to the DUT
  on a p2p network. Without that link back, the DUT would hold the LSAs but install no
  routes.
* Hellos with a different hello interval, dead interval, netmask or area are dropped
  and logged, the way a router would. So are packets with a bad checksum.
* Taking a link down removes the point-to-point entries from both router LSAs, keeps
  the stubs, bumps the sequence numbers and floods the new instances.
* Two instances of one LSA are at least MinLSInterval apart, 5 s (RFC 2328 12.4). A
  change inside it is held, and the LSA goes out once when it runs out, with what it
  holds then. So a link flapped faster than 5 s sends one new instance with the same
  links, and the router under test sees no flap. `--min-ls-interval`, or
  `POST /api/min-ls-interval`, sets it from 0 to 5; 0 sends every change at once.
* Flushing one LSA, or withdrawing an external or summary, is premature aging (RFC 2328
  14.1): MaxAge, the same sequence number. Only LSAs the simulator originates can be
  flushed, and not its own router LSA, which ties the area to the router under test.
  An LSA advertised again inside MinLSInterval of its flush stays flushed until that runs
  out, then goes out, whether the router acked the flush meanwhile or not.

Supported: router, network, summary, ASBR summary, AS external and TE opaque LSAs;
hello, DD, LS request, LS update and LS ack packets; null authentication.
Not supported: MD5 or HMAC authentication, DR election by the simulator, NSSA, more
than one interface per process, and the simulator as DR or BDR: it is a DROther at
priority 0, adjacent to the DR and the BDR (RFC 2328 10.4) and at 2-Way with the
others. RFC 2328 and RFC 4915 (multi-topology metrics).

## Development

```sh
bundle install
bundle exec rake test               # unit and integration tests
bundle exec rake test:integration   # two simulators syncing over an in-memory segment
docker build --target test --build-context bfd4r=../bfd4r .        # the same tests inside the image
test/lab/lab_test.sh                # the compose router lab end to end (Docker, a few minutes)
```

CI runs the unit tests on Ruby 3.2 to 4.0, the FRR interop tests in network
namespaces, the image build, and `test/lab/lab_test.sh`.

The FRR interop tests need root and `OSPFV2_FRR=1`. On Ubuntu 26.04, AppArmor confines
FRR's ospfd to its default paths and the tests use their own; unload the profile until
the next reboot first:

```sh
sudo apparmor_parser -R /etc/apparmor.d/ospfd
```

`REVIEW.md` describes the code base, what changed in the 2026 refresh and what is
worth rewriting next.

## License

BSD 2-Clause, see `LICENSE.txt`. Copyright Jean-Michel Esnault.
