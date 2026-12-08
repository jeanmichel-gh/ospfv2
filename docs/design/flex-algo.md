# Flexible algorithm in ospfd

Status: approved by the owner, 2026-12-01, with the recommended answer
to each of the ten questions. They are in "Decisions", at the end. No
question stays open. Not built yet.

This is P9 in routescope's `docs/protocol-coverage.md`, in OSPF:
"Application-specific link attributes, then the Flexible Algorithm
Definition, its SIDs and an SPF per algorithm, and TI-LFA per
algorithm. ... In OSPF it comes after P7, whose Router Information and
extended link LSAs it needs." P7, SR in OSPF, was built on 2026-11-28
(`docs/design/sr-ospf.md`, #68 to #80). Its last section, "P9 and this
spec", lists what it left ready for this one.

It follows isis's `docs/design/flex-algo.md`, approved on 2026-11-25
and built in isisd (isis #136 to #148, then #159 to #165). Where OSPF
allows, its decisions are kept, and each is named here as isis's. Where
OSPF's RFCs differ, the difference is said.

The RFCs were read from rfc-editor.org on 2026-12-01: 9350, 9492, 7684,
7770, 8665, 7308, 7471, 9855, 4203; 3630 and 5250 from routescope's
`specs/rfc/`. Every section cited below was read there.

## The problem

ospfd computes one shortest path tree per area on the OSPF metric. SR
runs on algorithm 0 only: `instance.rb` sends SR-Algorithm `[0]`, and
`SrLabels` reads only algorithm 0 Prefix-SIDs. An operator cannot ask
for a path on lowest delay, or one that avoids some links, and still use
plain Prefix-SIDs.

We want ospfd to:

- advertise link attributes for flex-algo, as RFC 9492 asks;
- advertise and select Flexible Algorithm Definitions (FADs), as RFC
  9350 asks;
- take part in an algorithm, with Prefix-SIDs for it;
- compute a tree and a label table per algorithm, and install the
  labels in the kernel;
- read the Flexible Algorithm Prefix Metric (FAPM), and keep room for
  its use between areas;
- be tested without a released OSPF router that runs flex-algo, since
  none is on ospflab ("Measured", below).

## The terms, in short

A reminder, not a definition. From RFC 9350 sections 3 to 5 and RFC
9492 section 5.

- **Flex-Algorithm**: a number from 128 to 255 (9350 section 4).
- **FAD**: a calculation type, a metric type and constraints (section
  3). In OSPFv2, TLV 16 of the Router Information (RI) LSA (section
  5.2).
- **Winning FAD**: the highest priority, then the highest Router ID
  (section 5.3).
- **Participation**: for SR, a router takes part in algorithm K when it
  lists K in its SR-Algorithm TLV (section 11.1).
- **Color**: one bit of an Admin Group (AG) or Extended Admin Group
  (EAG). Group 0 is the least significant bit (RFC 3630 section 2.5.9;
  RFC 7308 section 2.2).
- **ASLA**: Application-Specific Link Attributes. In OSPFv2, sub-TLV 10
  of the Extended Link TLV, with bit masks naming the applications that
  use its values (RFC 9492 section 5). Flex-algo is bit 3, the X bit
  (9350 section 12).
- **FAPM**: the Flexible Algorithm Prefix Metric, sub-TLV 3 of the
  Extended Prefix TLV (9350 section 9).
- **EIA-ASBR LSA** and **FAAM**: an ABR's per-algorithm metric to an
  ASBR in another area (9350 section 10).

## What the RFCs ask, in OSPFv2

### RFC 9492, link attributes per application

- **The ASLA sub-TLV** (section 5): type 10 under the OSPFv2 Extended
  Link TLV (RFC 7684 section 3.1). A SABM length octet, a UDABM length
  octet, two reserved octets, the two masks, then link attribute
  sub-TLVs. Bits are sent from bit 0, the most significant bit of the
  first octet: R 0x80, S 0x40, F 0x20, and flex-algo's X 0x10.
- **Mask lengths** (section 5): "The value MUST be 0, 4, or 8." Any
  other: "the ASLA sub-TLV MUST be ignored by the receiver". This is
  stricter than IS-IS, which takes 0 to 8.
- **No L flag.** OSPF's ASLA has none. RFC 9350 section 12 says
  flex-algo "MUST use" ASLA "unless, in the case of IS-IS, the L-flag is
  set". RFC 9492 section 12.1: new applications "MUST NOT make use of
  RSVP-TE LSA advertisements". So in OSPF, flex-algo never reads RFC
  3630's TE LSAs. isisd's legacy branch has no OSPF counterpart.
- **The sub-TLVs flex-algo uses**, under the Extended Link TLV's
  registry, in the formats of the RFCs that first defined them (sections
  6.1 to 6.4):

  | Type | Attribute | Format from |
  | --- | --- | --- |
  | 11 | SRLG, a list of 4-octet values | RFC 4203 1.3 |
  | 12 | Unidirectional Link Delay, A bit, 24-bit µs | RFC 7471 4.1 |
  | 13 | Min/Max Unidirectional Link Delay, A bit, two 24-bit µs | RFC 7471 4.2 |
  | 19 | Administrative Group, 4 octets | RFC 3630 2.5.9 |
  | 20 | Extended Administrative Group, multiples of 4 octets | RFC 7308 2.1 |
  | 22 | TE Metric, 4 octets | RFC 3630 2.5.5 |

- **These attributes go in ASLA only** (section 5): the listed
  attributes "MUST use the ASLA sub-TLV if advertised in the OSPFv2
  Extended Link TLV". One sent directly under the Extended Link TLV
  breaks that.
- **The same attribute twice** for one application (section 5): "the
  application SHOULD use the first instance".
- **Zero-length masks** (section 5): their values "MUST be used ...
  when no link attribute advertisements with a non-zero-length
  Application Identifier Bit Mask and a matching Application Identifier
  Bit set are present. Otherwise, such link attribute advertisements
  MUST NOT be used."
- **AG and EAG** (RFC 7308 section 2.3.1): with both, the AG gives
  groups 0 to 31 and the EAG 32 and up; a mismatch "SHOULD" be
  reported.
- The SRLG is a sub-TLV of the link here, not a TLV of its own as IS-IS
  TLV 238 is. So OSPF needs no link identifiers to match an SRLG to a
  link: the Extended Link TLV already names the link.

### RFC 9350, the FAD

- **The FAD TLV** (section 5.2): type 16, top-level in the RI LSA.
  Algorithm, metric type, calculation type, priority, then sub-TLVs.
  Metric type 0 is the IGP metric; 1 the minimum unidirectional link
  delay (RFC 7471 section 4.2); 2 the TE metric (RFC 3630 section
  2.5.5). Types 1 and 2 are read from ASLA.
- **Several FADs for one algorithm from one router** (section 5.2):
  "the receiver MUST use the first occurrence of the TLV in the RI
  LSA". Across RI LSAs of different scopes, the area-scoped one. Of the
  same scope, the smallest Instance ID. OSPF has no split FADs: the IS-IS
  rules for FADs spread over sub-TLVs (section 6) do not apply.
- **Scope** (section 5.2): "For the purpose of OSPF FAD TLV
  advertisement, area-scoped flooding is REQUIRED. The AS flooding scope
  SHOULD NOT be used unless local configuration policy on the
  originating router indicates domain-wide flooding." Section 15.1: a FAD
  in an AS-scoped RI LSA is still selected "for each individual area".
  OSPF has no S bit and no Level 1 copy: AS scope plays both parts.
- **Selection** (section 5.3): an algorithm outside 128 to 255 "MUST be
  ignored". Highest priority, then highest Router ID. "A router that is
  not configured to participate ... MUST ignore" the FADs for that
  algorithm. Receivers "MUST consider a received FAD advertisement
  regardless of the Flex-Algorithm participation of that FAD
  advertisement's originator."
- **Unsupported FAD** (section 5.3): no valid FAD, or a winning FAD with
  a calculation type, metric type, constraint, flag or sub-TLV the
  router does not support: it "MUST stop participating", "MUST NOT
  announce participation" and "MUST remove any forwarding state".
- **Sub-TLVs** (section 7): 1 Exclude Admin Group, 2 Include-Any, 3
  Include-All, 4 Flags (bit 0 is M), 5 Exclude SRLG. Each "MUST NOT
  appear more than once"; if it does, "the OSPF FAD TLV MUST be ignored
  by the receiver". All five, SRLG included: OSPF has no union of SRLG
  lists. Each length "MUST be a multiple of 4 octets". Flags: an unknown
  bit stops participation; "Implementations MUST check all advertised
  flag bits" (7.4).

### RFC 9350, prefixes and ASBRs

- **The FAPM** (section 9): type 3 under the OSPFv2 Extended Prefix TLV,
  length 8: algorithm, flags (E, bit 0: a type 2 external metric),
  reserved, a 4-octet metric. The first for an algorithm counts. There is
  no MAX_PATH_METRIC rule here; that rule is IS-IS's (section 8).
- **The EIA-ASBR LSA** (section 10.1): opaque type 11, LS type 10, area
  scope, sent by an ABR only for an ASBR it sends a type 4 for. One
  EIA-ASBR TLV (type 1, the ASBR's Router ID, sub-TLVs); a second is
  ignored. No TLV, or no sub-TLV: "the OSPFv2 EIA-ASBR LSA MUST be
  ignored". Of several for one ASBR, the lowest Opaque ID.
- **The FAAM** (section 10.2): sub-TLV 1 of the EIA-ASBR TLV, length 8:
  algorithm, 3 reserved octets, a 4-octet metric. Used only when the
  winning FAD has M.
- **Between areas** (section 13.1): with M, the FAPM is the metric of an
  inter-area or external prefix, and a prefix without one is
  unreachable in that algorithm; an ASBR in another area is reached by
  the FAAM. Without M, the base metrics, and that is "NOT RECOMMENDED".
  A path metric past 32 bits is 0xFFFFFFFF. "The FAPM MUST NOT be
  advertised with ... OSPFv2 intra-area ... routes. If the FAPM is
  advertised for these route-types, it MUST be ignored". An NSSA
  translator "MUST include the OSPF FAPM sub-TLVs" of the type 7 in the
  type 5 it makes.

### RFC 9350, the calculation and forwarding

- **Pruning nodes** (section 13): SR "MUST" prune every node that does
  not advertise participation.
- **Pruning links**, in order: an excluded color; an excluded SRLG; no
  include-any color; not every include-all color; a metric the FAD needs
  that the link does not advertise ("A metric of value 0 MUST NOT be
  assumed").
- **The two-way check** is the base one: "The result of the existing
  Flex-Algorithm-agnostic, two-way connectivity check is used".
- **Last resort** (section 15.3): a delay of 2^24 - 1 makes a link one
  of last resort. For the TE metric, "(2^24 - 1) in IS-IS and (2^32 - 1)
  in OSPF". Removing the attribute makes the link unusable.
- **Forwarding** (section 14.1): the path is installed "using the MPLS
  label that corresponds to the Prefix-SID that was advertised for that
  Flex-algorithm"; with no such SID, no entry. With no path, traffic
  "MUST be dropped". LFA paths keep the algorithm's constraints, use only
  its Prefix-SIDs, and no Adj-SID of a pruned link.

### RFC 8665, SIDs per algorithm

- SR-Algorithm (section 3.1): "If the SR-Algorithm TLV is advertised,
  Algorithm 0 MUST be included." Area scope is required.
- A Prefix-SID for an algorithm its router did not list in SR-Algorithm
  "MUST" be ignored (section 5). ospfd has this rule already,
  `prefix_sid_algorithm`.
- Several Prefix-SIDs for one prefix, topology and algorithm: "all of
  them MUST be ignored" (section 5). That is not isis's answer (isis
  decision 7: use the first, as RFC 8402 names no action). OSPF's RFC
  names one, and ospfd already follows it (`prefix_sid_multiple`).

### RFC 9855 section 8, TI-LFA per algorithm

TI-LFA for a flex-algo "MAY" be supported. If it is, the P-space, the
Q-space and the post-convergence path "SHOULD" come from the
algorithm's constrained SPF, and the repair list "SHOULD only use
Node-SIDs/Adj-SIDs bound to the Flexible Algorithm and/or unprotected
Adj-SIDs of the regular SPF".

### Not in this document

- RFC 9843's bandwidth metric and constraints, as in isis. ospfd stops
  taking part in a FAD that uses them (section 5.3).
- OSPFv3 (types 26 and 33 of section 9 and 10.2). ospfd is OSPFv2.
- Flex-algo for SRv6 (section 14.2): SRv6 in OSPF needs OSPFv3.

## What exists

Read at ospfv2 `3ce6194`, 2026-12-01.

- **The RI LSA** is `core/router_information.rb`, on `core/tlv.rb`'s
  registry. TLV 16 is kept as `Tlv::Unknown` today; a unit test holds
  that (`router_information_test.rb`, `test_an_unknown_tlv_is_kept`).
  `Instance#router_information(area)` reads the area's type 10 RI LSAs
  only, not type 11s.
- **SR-Algorithm is sent as `[0]`** (`instance.rb:388`) and read as a
  list. `SrLabels` reads algorithm 0 Prefix-SIDs only
  (`sr_labels.rb:123, 149`), and `prefix_sid_algorithm` drops a SID for
  an algorithm its router does not list.
- **The extended LSAs** are `core/extended.rb`. Sub-TLVs are a registry,
  so the FAPM (3) and ASLA (10) are kept as `Unknown`.
  `Instance#extended_links(area)` keys a link by [link type, link ID,
  link data], as RFC 7684 section 3.1 matches it to the router-LSA.
- **Extended link LSAs are sent only for Adj-SIDs**: one per link with a
  full neighbor, while SR is on and the interface has no
  `no-adjacency-sid` (sr-ospf.md, PR 4). A link with attributes and no
  Adj-SID has none today.
- **One tree per area.** `Spf::Calculation#intra_area` runs RFC 2328
  section 16.1. `each_transit_link` yields each link of the router-LSA
  with its metric, and checks the way back with `links_back?`, on the
  unpruned LSAs. A network vertex's links to its routers cost 0. Path
  costs stop at `LS_INFINITY`, 0xFFFFFF. `Spf.run` is a pure function:
  LSAs in, a table out.
- **Labels** are `core/sr_labels.rb`, built after each SPF run.
  `show.labels` rows have no `algorithm`.
- **No TI-LFA**, of any kind. sr-ospf.md step 6 left it to a spec of its
  own, not written yet.
- **Validation** (`core/validation.rb`) has groups `rfc2328`, `opaque`,
  `sr` and `labels`. **`OSPFv2::Fault`** (`fault.rb`) has eleven
  entries. The simulator serves them at `POST /api/fault`.
- **The simulator** reuses the core's TLV classes for SR (sr-ospf.md,
  step 5), and sends an RI, extended prefix and extended link LSAs per
  simulated router from its topology file.
- **Configuration** changes go through `config.load` and `config.commit`.
  ospfd has no `policy.*` methods; isisd changes a FAD with
  `policy.flex_algo` and a link with `link.attributes`, since its
  configuration is a file. routescope already commits set lines to
  ospfd (`drivers.rb`, `config.commit`).
- **No fault matrix** and no `test/interop` yet (protocol-conventions,
  "The work", item 3). FRR tests are `test/integration/frr_*_test.rb`.

## Measured: who runs flex-algo in OSPF

On ospflab, 2026-12-01.

### FRR 10.7.1

`quay.io/frrouting/frr:10.7.1`, `ospfd version 10.7.1_git`, alone in a
container, with ospfd turned on in `/etc/frr/daemons`:

- `strings /usr/lib/frr/ospfd | grep -ci flex.algo` gives 0. The same
  on isisd gives 117.
- Under `router ospf`, after `capability opaque`, `router-info area` and
  `segment-routing on`, which it takes:
  - `flex-algo 128`: `% Unknown command`;
  - `segment-routing prefix 10.0.0.1/32 index 1 algorithm 128`:
    `% Unknown command`. `segment-routing prefix 10.0.0.1/32 ?` offers
    `index` only.
- `show ip ospf flex-algo`: `% Unknown command`.
- `strings` finds no ASLA, application-specific or affinity text in
  ospfd.

sr-ospf.md measured the same for 10.2.1, the version ospfv2's labs pin.
routescope's notes say the same of 10.2.1 and 10.7.1. So **no FRR
release on ospflab runs flex-algo in OSPF.**

### Nokia SR Linux 26.3.1

`ghcr.io/nokia/srlinux:26.3.1`, the image the `ospf-srl` lab runs. Its
YANG models, in `/opt/srlinux/models`, read without starting it:

- Flex-algo is there for IS-IS: `srl_nokia-flexible-algorithms.yang`,
  `-isis.yang` and `-segment-routing.yang`, and the features
  `flex-algo-common`, `flex-algo-te-metric` and `isis-flex-algo`. The
  `-isis` module augments `protocols/isis/instance/segment-routing`.
  No module augments OSPF.
- `srl_nokia-ospf.yang` has no `segment-routing` statement at all. Its
  types name the RI LSA's SR-Algorithm TLV (`ri-sr-algorithm`), for the
  LSDB state; no file under `ospf` names flex-algo, ASLA or admin
  groups.

So SR Linux 26.3.1 runs neither SR nor flex-algo in OSPF.

### BIRD

`ospfv2-bird:latest`, BIRD 2.0.12, has no SR at all, so no flex-algo.

## How it is tested without a peer

isisd had FRR for interop, and still built its checks on its simulator
and its fault catalog first. ospfd has no released peer. So:

1. **ospfd against ospfd.** The core runs two or more instances on the
   fake clock over `Hub`, as every core test does. Each sends FADs,
   ASLA and Prefix-SIDs per algorithm, and each reads the others'. The
   main lab is ospfd routers only.
2. **The simulator as a second sender.** The simulator builds its LSAs
   from a topology file, through the core's TLV classes, so a codec bug
   is shared: the octets are checked against hex worked out from the
   RFCs, by hand, in the codec tests. The simulator gives topologies
   ospfd cannot make alone: a FAD that takes over, a router that stops
   taking part, a delay that rises.
3. **The fault catalog.** Every validation rule has an entry, sent by
   the simulator's `/api/fault`. ospfd's answer to each is asserted.
4. **isis's topology cases.** The topologies of isis's
   `Fault::FLEX_ALGO_TOPOLOGIES` have the paths the RFC expects, and
   FRR's isisd agreed with isisd on the IGP-metric ones (isis step 7b).
   ospfd runs the same cases, as OSPF topologies, and must give the
   same paths. That is the closest thing to interop: one design, checked
   against FRR in IS-IS, held to the same answers in OSPF.
5. **FRR as a bystander.** FRR cannot take part, but it is a router in
   the area. Tested against FRR in network namespaces, as the SR tests
   are: FRR floods ospfd's RI LSAs with TLV 16 and its extended link
   LSAs with ASLA unchanged, byte for byte; FRR ignores the algorithm
   128 Prefix-SIDs without a finding that breaks its SR; ospfd prunes
   FRR from 128, since FRR lists only 0. In the lab, an FRR router sits
   on one path and every algorithm routes around it.
6. **The kernel.** Label routes per algorithm, installed and withdrawn,
   in a network namespace, as sr-ospf.md's PR 6 did.

**Should the simulator advertise FADs?** Yes. It is the only way to
have a FAD that ospfd did not send, from a router ospfd does not run,
and the only way to run isis's behaviours (`fad_takeover`,
`participation_flap`, `delay_change`) in OSPF. Step 6 below.

When a released router runs OSPF flex-algo (a later FRR, or another
image the owner adds), it joins as interop, as the owner's rule asks.

## The design

### Wire format

New classes, each built four ways, with `encode`, `parse`, `to_hash`,
`to_s` and `to_shex`, on `core/tlv.rb`:

| Where | Type | Class | RFC |
| --- | --- | --- | --- |
| Extended Link TLV | 10 | `ExtendedLink::Asla`: the masks, then link attribute sub-TLVs from its own registry | 9492 5 |
| ASLA | 11 | `Srlg` | 4203 1.3 |
| ASLA | 12 | `LinkDelay`, A bit | 7471 4.1 |
| ASLA | 13 | `MinMaxLinkDelay`, A bit | 7471 4.2 |
| ASLA | 19 | `AdminGroup` | 3630 2.5.9 |
| ASLA | 20 | `ExtendedAdminGroup` | 7308 2.1 |
| ASLA | 22 | `TeMetric`, 4 octets | 3630 2.5.5 |
| RI LSA | 16 | `RouterInformation::Fad`, sub-TLVs 1 to 5 from their own registry | 9350 5.2, 7 |
| Extended Prefix TLV | 3 | `ExtendedPrefix::Fapm`, with E | 9350 9 |
| opaque type 11 | | `EiaAsbr`, its TLV 1 and the FAAM sub-TLV 1 | 9350 10.1, 10.2 |

- The link attribute classes are registered under `Asla`'s registry,
  and also under the Extended Link TLV's with the same numbers: one sent
  there is decoded, then found by validation (`link_attribute_outside_asla`).
- An unknown sub-TLV anywhere is kept as `Unknown` and sent back.
- A wrong length is kept. Building never validates.
- Groups past 31 are numbered by 32-bit word: group 32 is the low bit
  of the second word. isis found that FRR numbers so (isis step 1), and
  RFC 7308 section 2.2 says the fifth byte's least significant bit is
  32.
- `OpaqueDetail` gives each in `show.database`'s `detail`, with
  registry names: `asla`, `srlg`, `link-delay`, `min-max-link-delay`,
  `admin-group`, `extended-admin-group`, `te-metric`, `flex-algo-definition`,
  `fapm`, `eia-asbr`, `faam`. The dissector gives each field the same
  `key` (sr-ospf.md answer 7's rule).
- `EiaAsbr` comes with the M flag (step 9), not before: nothing reads
  it until then. Until that step it is kept as an unknown opaque type.

### Configuration

Junos style, as the rest of ospfd. The leaves are below. Junos
has flex-algorithm statements, but its documentation could not be read
on 2026-12-01: juniper.net's routing-options pages redirect to
networkingdocs.hpe.com, which answered 404. As sr-ospf.md did for
`source-packet-routing`, the leaves are checked against Juniper's pages
before the schema is written: Junos's leaves where its pages confirm
them, ospfd's own where Junos has none (decision 3).

```
set protocols ospf admin-groups red 1
set protocols ospf admin-groups blue 2
set protocols ospf flex-algorithm 128 definition metric-type delay
set protocols ospf flex-algorithm 128 definition priority 200
set protocols ospf flex-algorithm 128 definition admin-group exclude red
set protocols ospf flex-algorithm 129 definition admin-group include-any blue
set protocols ospf flex-algorithm 129 definition admin-group include-all blue
set protocols ospf flex-algorithm 129 definition srlg exclude 10
set protocols ospf flex-algorithm 130 no-participate
set protocols ospf source-packet-routing node-segment ipv4-index 1
set protocols ospf source-packet-routing node-segment flex-algorithm 128 ipv4-index 101
set protocols ospf area 0.0.0.0 interface eth1 admin-group red
set protocols ospf area 0.0.0.0 interface eth1 delay-metric 5000
set protocols ospf area 0.0.0.0 interface eth1 te-metric 100
set protocols ospf area 0.0.0.0 interface eth1 srlg 10
```

- **`flex-algorithm N`**, 128 to 255: this router is configured for N.
  It needs `source-packet-routing`, since SR is the only data plane.
- **`definition`**: present, ospfd sends a FAD for N; absent, it takes
  part only. Leaves: `metric-type igp|delay|te` (default `igp`),
  `priority` 0 to 255 (default 128, isisd's), `admin-group exclude`,
  `include-any`, `include-all` (names from `admin-groups`), `srlg exclude`
  (numbers). Calculation type 0 always. No M flag leaf until step 9.
- **`no-participate`**: configured for N, not taking part (isis's
  `participate: false`, below). The FAD is still sent when `definition`
  is there.
- **`admin-groups NAME BIT`**: names for colors, 0 to 1023, the range
  isisd took from FRR 10.7.1's `affinity-map`.
- **`node-segment flex-algorithm N ipv4-index I`**: the router ID's /32
  carries index I for N, with the algorithm 0 Node-SID's flags.
- **Interface attributes**: `admin-group` (names), `delay-metric` in µs
  (24 bits, sent as min and max, both the same, and as the average, as
  isisd sends), `te-metric` (32 bits), `srlg` (numbers). On any
  interface in an area, passive excepted.
- **The commit refuses**: N outside 128 to 255; a name not in
  `admin-groups`; `node-segment flex-algorithm N` for an N not
  configured; an index used twice across algorithms; any of this without
  `source-packet-routing`. `config/model.rb` checks it, as it checks the
  SRGB.

**Read for step 4, 2026-12-06.** The owner chose Junos's hierarchy, as
far as its pages could be read: the definition under `routing-options
flex-algorithm N definition`, with Junos's `metric-type igp-metric |
delay-metric | te-metric`, `priority` and `admin-groups exclude |
include-any | include-all`; participation under `protocols ospf
source-packet-routing flex-algorithm N`, with `no-participate` and
`node-segment ipv4-index I`. `definition srlg exclude N` is ospfd's own.
So the statements are, as built:

```
set routing-options flex-algorithm 128 definition metric-type delay-metric
set routing-options flex-algorithm 128 definition priority 200
set routing-options flex-algorithm 128 definition admin-groups exclude red
set routing-options flex-algorithm 129 definition admin-groups include-any blue
set routing-options flex-algorithm 129 definition admin-groups include-all blue
set routing-options flex-algorithm 129 definition srlg exclude 10
set protocols ospf source-packet-routing flex-algorithm 128 node-segment ipv4-index 101
set protocols ospf source-packet-routing flex-algorithm 129
set protocols ospf source-packet-routing flex-algorithm 130 no-participate
```

Built in step 4, where it differs from the list above:

- An algorithm is configured for OSPF by `source-packet-routing
  flex-algorithm N`. A `routing-options flex-algorithm N` with no OSPF
  entry is a warning, not an error: OSPF does not send it.
- `priority` defaults to 0, Junos's default, not isisd's 128.
- The commit refuses an index past the SRGB, an index given to two
  algorithms, and an admin group name not under `protocols ospf
  admin-groups`.

A commit can change all of it while ospfd runs, so no `policy.*` method
is needed (decision 4). isisd needed `policy.flex_algo` and
`link.attributes` because its configuration is a file.

**Read for step 2, 2026-12-04.** juniper.net redirects to
networkingdocs.hpe.com. Two pages answered: `admin-groups` is under
`[edit protocols mpls]`, values 0 to 31, and an interface's
`admin-group` is under `protocols mpls interface`. The OSPF pages for
`te-metric`, `delay-metric`, `flex-algorithm` and
`application-specific-link-attributes` answered 404. So, by decision 3,
the step 2 leaves are ospfd's own: `protocols ospf admin-groups`, since
ospfd has no MPLS tree, with isisd's 0 to 1023; and the interface leaves
as above. The configuration gained a kind of statement for it, a name
and its value, many (`admin-groups red 1`).

Built in step 2: a passive interface's attributes are not sent, with a
warning, rather than refused. The link attributes ride on
`source-packet-routing`, as the Adj-SIDs do, since both go in the
extended link LSA.

### Origination

- **Link attributes.** Each interface with an attribute gets one ASLA
  sub-TLV in the extended link LSA of each of its router-LSA links: SABM
  of 4 octets with X alone, UDABM length 0. Affinity goes as an EAG, as
  isisd sends it. No AG, no zero-length mask, and no RFC 3630 TE LSA
  (RFC 9492 section 12.1; isis decision 4, "ASLA only").
- **Extended link LSAs** are sent for a link with attributes even with
  no Adj-SID (`no-adjacency-sid`): one LSA per link, as now, carrying
  the Adj-SIDs, the ASLA, or both. On a transit link, the attributes go
  on the router's link to the network, the one the router-LSA has.
- **FAD.** One FAD TLV per `definition`, in ospfd's RI LSA in each area,
  after SR-Algorithm. Area scope only (decision 6).
- **Participation.** SR-Algorithm lists 0, then, in each area, each N
  that is configured, not `no-participate`, and whose winning FAD in
  that area ospfd supports. An N stops being listed when its winner
  becomes unsupported or goes, and comes back when fixed. The RI LSA is
  originated again on each change. Participation can differ per area,
  since the FAD is chosen per area (section 15.1).
- **Prefix-SIDs.** The Node-SID's extended prefix LSA gains a Prefix-SID
  per `node-segment flex-algorithm` entry, only in areas where ospfd
  takes part in N (RFC 8665 section 5: a SID for an algorithm not in
  SR-Algorithm is ignored by receivers).
- **No FAPM is sent** until the M flag (step 9). Inter-area SIDs
  (sr-ospf.md, 7.2) stay algorithm 0's.

### Selection

`Core::FlexAlgo`, one per area, recomputed after each SPF run and when
an RI LSA changes:

1. **Collect the FADs** of the area: from each router's area-scoped RI
   LSAs, and from AS-scoped ones (type 11) whose originator is reachable
   (RFC 5250 section 5, as sr-ospf.md reads type 11s). Per router and
   algorithm, section 5.2's order: area scope first, then the smallest
   Opaque ID, then the first TLV in the LSA.
2. **For each configured N** that takes part, the winner: highest
   priority, then highest Router ID. ospfd's own FAD comes from its
   configuration, so it takes part from its first RI LSA (isisd, step 4).
3. **Supported or not**: calculation type 0; metric type 0, 1 or 2; no
   flag set; sub-TLVs 1 to 5. Anything else, or no FAD at all: not
   supported, with the reason, and ospfd stops taking part.

A FAD from a router that does not take part is still a candidate
(section 5.3). A router not configured for N ignores every FAD for N:
`show.flex_algo` lists only configured algorithms.

Built in step 4: selection runs before the label table, after each SPF
run and each change to the opaque LSAs, and on each commit. A winner
ospfd cannot use is the finding `fad_unsupported`, in a group of its own,
`selection`, with no catalog entry: it is about this router's support,
not about the LSA. It goes in the row's `findings`. FADs a finding
ignores under the receive policy are not candidates.

### Participation while ospfd runs

isis built this after its lab (#159) for routescope's teaching lab. Here
it is part of the first version: `no-participate`, committed while
ospfd runs, does what isis's `participate: false` does:

- SR-Algorithm drops N, and the RI LSA goes out again;
- N's Prefix-SIDs are withdrawn;
- N's label routes are removed from the kernel;
- received FADs for N are ignored: no winner;
- ospfd's own FAD for N is still sent when `definition` is there.

Taking `no-participate` away brings it all back. The `flex_algo` event
says each change, with the reason. Adding or removing a
`flex-algorithm` is a commit too; isisd needed a restart for that.

### Link attributes, read

`Core::LinkAttributes` reads one router's extended link LSAs in an
area, for the X bit, by RFC 9492 section 5:

1. ASLA sub-TLVs with a mask length other than 0, 4 or 8 are ignored.
2. For each attribute, the first ASLA sub-TLV whose SABM has X.
3. Else the first with both masks of length 0.
4. Else none. RFC 3630 TE LSAs are never read for flex-algo.

With an AG and an EAG, the AG gives groups 0 to 31 and the EAG the rest
(RFC 7308 section 2.3.1). Attributes sent outside ASLA are not used.

A link is matched to the router-LSA by [link type, link ID, link data]
(RFC 7684 section 3.1). Parallel links stay apart, since their link
data differ.

### Calculation

An algorithm's tree comes from the same `Spf::Calculation`, given an
**algorithm**: the number, the winning FAD, and the readers above.
`intra_area` changes in three places:

- **The node filter.** A router is a vertex only if its SR-Algorithm,
  read as `router_information` reads it, lists N; ospfd always is one. A
  network-LSA is kept: a transit network is a link, not a router.
- **The link filter**, in `each_transit_link`, on each router-LSA link
  of type 1, 2 or 4: section 13's five rules in order, on the
  attributes `LinkAttributes` gives that link. A virtual link (type 4)
  has no extended link LSA, so with any constraint or a metric other
  than IGP it is pruned; with IGP and no constraint, it is kept. A
  network vertex's links to its routers have no attributes and cost 0:
  they are not pruned, as isisd does not prune a pseudonode's links.
- **The metric**: the router-LSA metric for type 0; the ASLA's min delay
  for 1; its TE metric for 2. A delay of 2^24 - 1 or a TE metric of
  2^32 - 1 is used, as a last resort (section 15.3). Path costs are kept
  as Ruby integers and clamped at 0xFFFFFFFF (section 13.1), not at
  `LS_INFINITY`, which is the IGP's.

`links_back?` stays on the router-LSAs, unpruned: the base two-way
check (section 13). Next hops are computed as today.

Each pruned link is kept with its rule, `[router, link, rule]`, for a
test to see the order and for `show.flex_algo`'s `pruned`.

**What is routed.** Only intra-area prefixes: stub links and transit
networks in the tree. For each, the route only feeds the label table.
**No IP route comes from an algorithm**: IP stays on algorithm 0, as in
isisd. Inter-area and external prefixes wait for the M flag (step 9).
Until then ospfd stops taking part in a FAD with M set, as isisd did,
so no traffic is sent toward an ABR that cannot carry it (section 13.1,
"NOT RECOMMENDED" without M).

A property for the tests, isisd's: a FAD with metric type 0 and no
constraints, every router taking part, gives the same next hops as
algorithm 0, on 300 random topologies.

Built in step 5, where it adds to the above:

- `Spf.flex(router_id:, area:, algorithm:)` runs `intra_area` on one
  area with an `Spf::Algorithm`. It gives the routes, the pruned links
  and the vertices reached. `Spf.run` and `Spf.links` are unchanged
  without an algorithm.
- A network's links to its routers also drop a router that does not
  take part.
- A pruned virtual link's rule is `virtual_link`. A router that does not
  take part is not in `pruned`: it is a node, not a link.
- A prefix's metric adds the stub link's metric to the path, as RFC
  2328 16.1 does. RFC 9350 sets no other for an intra-area prefix, and
  forbids a FAPM on one (section 13.1).
- The catalog test reads the topologies as ospfd reads an area, through
  `FlexAlgo`, `RouterInformation` and `LinkAttributes`, without a
  running router. The label table is tested on four running routers
  over `Fib::Memory`.

### Labels and forwarding

`SrLabels` gains `algorithm:`. For N:

- It reads the Prefix-SIDs for N, from routers that list N.
- The in-label is the index in our SRGB; the out-label in the next
  hop's SRGB, as for algorithm 0. PHP, NP and E, and explicit null are
  unchanged: the next hop's flags on its own SID for N decide.
- A prefix unreachable in N, or with no SID for N, gets no label route,
  so a packet with that label is dropped (section 14.1).
- No Adj-SID entries: they are algorithm 0's.

Algorithm 0's table is built first, then each N in order. An index
already used by a table built before is `prefix_sid_duplicate`, and the
first table keeps it (isisd, step 5). Built in step 5: a duplicate
inside one algorithm's table leaves both out, as for algorithm 0. An
algorithm's out-labels go on its label routes only, never on an IP
route. TI-LFA backs up algorithm 0's label routes only, until step 10:
RFC 9350 section 14.1 wants an algorithm's backups under its
constraints. The FIB manager installs every
table through the same netlink code, with ospfd's protocol id. The host
checks (`net.mpls.platform_labels`, `net.mpls.conf.IF.input`) are
unchanged.

### TI-LFA per algorithm: waits

ospfd has no TI-LFA, nor any LFA. RFC 9855 section 8 makes TI-LFA per
algorithm a "MAY". So this spec builds none, and the TI-LFA spec for
ospfd, when it is written, covers algorithm 0 and every algorithm
together, as isisd's step 6 shows how. This spec keeps room for it:

- the calculation per algorithm is the same `Spf::Calculation`, so a
  TI-LFA graph per algorithm can be built from it, as isisd's
  `Graph.from_database` reads through `Calculation`;
- a link's pruning is kept per algorithm, for section 14.1's "MUST NOT
  use an Adjacency SID that belongs to a link that has been pruned";
- ospfd's Adj-SIDs keep B clear, so they stay "unprotected Adj-SIDs of
  the regular SPF" for a later repair list.

The owner chose that TI-LFA per algorithm waits for that spec
(decision 7).

### API and CLI

Additive, each in `api.info`:

- **`show.flex_algo`**, one object:

  ```json
  {
    "algorithms": [
      {
        "area": "0.0.0.0",
        "algorithm": 128,
        "configured": true,
        "participating": true,
        "reason": null,
        "winner": {
          "router_id": "10.255.0.4", "self": false, "scope": "area",
          "priority": 200, "metric_type": "delay", "calc_type": 0,
          "exclude_any": [1], "include_any": [], "include_all": [],
          "exclude_srlg": [], "flags": []
        },
        "candidates": [{ "router_id": "10.255.0.4", "priority": 200 }, { "router_id": "10.255.0.1", "priority": 128 }],
        "routes": [{ "prefix": "10.255.0.4/32", "metric": 4000, "next_hops": [{ "interface": "eth3", "address": "10.0.13.3" }] }],
        "pruned": [{ "router_id": "10.255.0.2", "link_type": "p2p", "link_id": "10.255.0.4", "link_data": "10.0.24.2", "rule": "exclude_any" }],
        "findings": []
      }
    ]
  }
  ```

  One row per area and configured algorithm, as isisd's per level, with
  `area` in place of `level`. `reason` is `no FAD`, `unsupported
  definition: ...`, `M flag`, or `not configured to participate`;
  without participation, no `winner` or `candidates` (isis's P2).
  Built in step 4: that is for `not configured to participate`; with no
  FAD there is no winner and `candidates` is empty, and with an
  unsupported one the winner and candidates are given, to show why.
  `routes` and `pruned` come with the calculation, step 5. Built in
  step 5: each route also gives its `index`, and `label`, nil when no
  label route was made; `pruned` gives the router's link as the
  router-LSA has it. `show.segment_routing`'s `algorithm_sids` is not
  built yet.
  `candidates` lists the winner first. `pruned` answers routescope's
  question I5 for ospfd: the links, and the rule, so routescope need not
  compute them. Colors are bit positions, as isisd gives them.
- **`show.labels`**: each row gains `algorithm`, 0 on Adj-SIDs.
- **`show.segment_routing`**: each node gains `algorithm_sids`,
  `{ "128": { "prefix":, "index":, "label": } }`, the label we take it
  in; this answers routescope's question I2 for ospfd. `algorithms`
  lists N once a router takes part.
- **`show.topology`**: each link gains `affinity`, `delay` (`{min, max,
  average}` in µs), `te_metric` and `srlg`, as `LinkAttributes` reads
  them, and `link_findings`. Each node gains `algorithms`.
- **`show.database` `detail`**: the new TLVs ("Wire format").
- **Event kind `flex_algo`**, info: a change of winner, of
  participation, or of support, with `area`, `algorithm`, `winner` and
  `reason`. Into `Events::KINDS` and the README table. No route event:
  routescope re-reads labels on `spf`, as for SR.
- **Event `sr_finding`** carries the new findings, unchanged in shape.
- **ospf-cli**: `show ospf flex-algorithm` (Junos form) and `show ip
  ospf flex-algo` (IOS form), and the algorithm column in `show mpls
  label` / `show mpls forwarding-table`. As in sr-ospf.md, their tables
  are ospfd's own, not checked line by line against vendor output.

## Built to the conventions

routescope's `docs/design/protocol-conventions.md`, as P7 did.

### 1. The codec

The classes above, four ways in, five out, in the round-trip catalog.
Hex for each is worked out from the RFCs' figures by hand, since no
released router sends them.

### 2. Validation on receive

New rules in `core/validation.rb`, in a new group, `flex_algo`. Each is
a finding with its clause and an action per policy:

| Finding | Clause | `:rfc` action |
| --- | --- | --- |
| `fad_algorithm_range` | 9350 5.3, outside 128 to 255 | ignore the FAD |
| `fad_twice` | 9350 5.2, two FADs for one algorithm from one router | use the first |
| `fad_subtlv_twice` | 9350 7.1 to 7.5, a sub-TLV twice in one FAD | ignore the FAD |
| `fad_length` | 9350 7.1 to 7.5, a length not a multiple of 4 | ignore the FAD and report |
| `fad_unsupported` | 9350 5.3, 7.4 | stop taking part |
| `fapm_algorithm_range` | 9350 9 | ignore the FAPM |
| `fapm_twice` | 9350 9, one algorithm twice | use the first |
| `fapm_intra_area` | 9350 13.1, "MUST NOT be advertised" on intra-area | ignore the FAPM |
| `asla_mask_length` | 9492 5, a length other than 0, 4 or 8 | ignore the sub-TLV |
| `asla_attribute_twice` | 9492 5, one attribute twice for one application | use the first |
| `link_attribute_outside_asla` | 9492 5, an ASLA attribute directly under the Extended Link TLV | ignore it |
| `admin_group_mismatch` | 7308 2.3.1, "SHOULD report" | AG for 0 to 31, report |

With the M flag (step 9): `eia_asbr_tlv_twice` (10.1.1, use the first),
`eia_asbr_empty` (10.1.1, ignore the LSA), `faam_twice` (10.2, use the
first).

- `fad_length` follows isis decision 6: the RFC says "MUST" of the
  sender only, so under `:rfc` and `:strict` the FAD is ignored and
  reported; under `:lenient` it is used.
- `fapm_intra_area` is a finding here. isis decided a FAPM on an
  intra-level prefix was not one, since no clause forbade it; section
  13.1 does forbid it ("MUST NOT be advertised with ... OSPFv2
  intra-area ... routes"), for OSPF and IS-IS alike. The OSPF case reads
  the route type in the Extended Prefix TLV.
- Under `:strict`, each "use the first" becomes "ignore the router's
  FADs" or "ignore the LSA", as the SR rules do today.
- `prefix_sid_multiple` and `prefix_sid_algorithm` already cover the
  per-algorithm Prefix-SID cases (RFC 8665 section 5).

**Built in step 3, 2026-12-06.**

- **Strict `fad_twice`.** Under `:strict`, `fad_twice` is `:ignore_fads`:
  every FAD in that router's LSA.
- **`fad_unsupported` moved to step 4.** It turns on what ospfd
  supports, and on the winning FAD alone, so selection finds it.
  Validation reads one LSA at a time and cannot.
- **A FAD shorter than its four fixed octets** is `tlv_overrun`, as a
  SID/Label Range shorter than its four is.
- **A FAPM not 8 octets long** is not read and makes no finding: RFC
  9350 gives no rule for it.

### 3. The fault catalog

`OSPFv2::Fault` gains:

- **Codec entries**, one per finding above, built with the same
  helpers.
- **Topology entries**, `Fault::FLEX_ALGO_TOPOLOGIES`: isis's cases but
  its TI-LFA one, fourteen, as OSPF topologies, point-to-point links and one transit
  network: `fa_exclude_any`, `fa_include_any`, `fa_include_all`,
  `fa_exclude_srlg`, `fa_delay`, `fa_te_metric`, `fa_link_no_metric`,
  `fa_last_resort`, `fa_node_not_participating`, `fa_one_way`,
  `fa_priority`, `fa_router_id_tie`, `fa_no_fad`, `fa_partition`, and
  one OSPF adds: `fa_transit_network` (the attributes on a router's link
  to a network). isis's `fa_ti_lfa_constraint` waits for TI-LFA.
- **Behaviours** for the simulator: `fad_takeover`,
  `participation_flap`, `delay_change`, as isis4r-sim's.

A test holds the catalog and `validation.rb` to each other, as today.

### 4. The injector

The simulator's topology file gains isisd's keys, in its own YAML
style: a top `admin_groups`; per router `flex_algo` (a list, each with
`algorithm`, `priority`, `metric_type`, the constraints) and
`algorithm_sids`; per link `affinity`, `delay`, `te_metric`, `srlg`. A
simulated router lists every algorithm of its `flex_algo` in
SR-Algorithm, whatever FAD wins, since a simulator sends what it is told
(isis 7a). `/api/fault` serves the new entries; `POST /api/behave` runs
the behaviours and `/api/behave/stop` ends one early. `GET /api/info`
lists the routes.

### 5 to 7. API, configuration, CLI

Above.

### 8. Time

Selection and participation run on the event loop after SPF, on the SPF
scheduler (RFC 8405). A FAD change waits for the same delay. Tests run
on `Clock::Fake`.

As built in step 5, they ran on every label computation instead, from
the live LSDB: an opaque LSA or an adjacency change moved N's routes at
once. Measured 2026-12-08: with SPF held 30 s, BFD Down moved N's route
in 0.25 s. Fixed then: only an SPF run selects the FADs and computes
the trees, and a Router Information or extended link LSA, or a commit
that changes the algorithms, asks for one while an algorithm is
configured. A label computation between runs keeps the last trees, as
it keeps the last route table. TI-LFA per algorithm needs it
(`docs/design/ti-lfa-flex-algo.md`): its repairs last until SPF moves
the routes.

### 9. Logs and capture

The `flex_algo` event, at info. `ospfv2 capture` names the new TLVs,
each with its `key`.

## Labs

The owner's rule: our own Ruby code first, other daemons for interop.

### `ospf-flexalgo`

In `routescope/labs/ospf-flexalgo/`. Every router but f1 runs ospfd; f1
is FRR 10.2.1, the version ospfv2's labs pin, which cannot take part.
Three paths from r1 to r4, so three algorithms give three paths:

```
         f1  (top: OSPF cost 10 + 10, delay 20 ms each)   FRR
       /    \
     r1 - r5 - r4 -- s1 (ospfv2 simulator)
       \    /
         r3  (bottom: cost 20 + 20, delay 2 ms each, red)

  middle, r1-r5-r4: cost 15 + 15, delay 5 ms each
```

- One area, 0.0.0.0. SRGBs differ, as in `ospf-sr`, so a label from the
  wrong block shows.
- **Algorithm 0**: the top, cost 20, through FRR. FRR swaps ospfd's
  labels, as in `ospf-sr-frr`.
- **Algorithm 128**, delay, no constraint: the bottom, 4 ms. f1 lists
  only 0, so 128 prunes it.
- **Algorithm 129**, IGP, exclude red: the bottom is red and f1 is
  pruned, so the middle, through r5, cost 30.
- r4 sends both FADs; s1 can send a FAD that takes over, and run the
  behaviours and the codec faults against r4.
- f1 floods every new TLV unchanged: each ospfd router reads the others'
  FADs and ASLA across it.

Scenarios: the labels per algorithm on r1; r5 commits `no-participate`
and 129 is dropped, since the top and the bottom are both pruned for it
(section 14.1, no path); `fad_takeover` from s1, with a definition that
moves 129; a delay change on the bottom (`delay_change`) that sends 128
to the middle. The numbers above
are a design; the lab's `ABOUT.md` gives the measured ones.

Its gate is `test/lab/flexalgo_test.sh`, and CI gains a job like `sr`'s,
with the MPLS modules loaded.

## For routescope

routescope's views exist for isis4r (routescope
`docs/design/flex-algo-views.md`). An OSPF row needs little more,
because ospfd gives the same fields with `area` in place of `level`.
What routescope's spec for OSPF would cover:

- **The algorithm column.** `mpls_labels` gains `algorithm` from
  ospfd's `show.labels`, as from isisd's. `sr_nodes` gains
  `algorithm_sids` from `show.segment_routing`: ospfd gives them from
  its first version.
- **The `flex_algo` table.** One row per area and algorithm: the column
  `level` becomes `area` for an OSPF row, or the table takes both,
  optional. The fields map one to one with isisd's, plus `scope` (area
  or AS) on the winner.
- **A path per algorithm on the map.** The label walk reads the kernel,
  so it works as is. The picker reads each ospfd node's algorithms. The
  pruned links come from `show.flex_algo`'s `pruned`, not computed.
- **Link attributes** on `ospf_neighbors`: `affinity`, `delay`,
  `te_metric`, `srlg`, from `show.topology`'s own node.
- **Hidden until configured**: `api.info` lists `show.flex_algo` and its
  answer names an algorithm. An FRR OSPF node never shows the table.
- **Scenarios**: `flex_algo` takes `area`; a change is an ospfd commit
  of set lines, which routescope already sends; the simulator's
  behaviours become `sim:` steps for ospfv2-sim.
- **Live updates**: the `flex_algo` event.

routescope's vocabulary copy here (`test/support/routescope_vocabulary.rb`)
is refreshed when routescope reads the new fields.

## Tests

- **Unit, codec**: every class four ways against hand-worked hex; an
  unknown sub-TLV kept; groups past 31.
- **Unit, reading**: `LinkAttributes` (X, zero-length, first wins, AG
  and EAG, outside ASLA); FAD collection by scope, Opaque ID and order;
  each finding under `:rfc`, `:strict` and `:lenient`.
- **Unit, core on the fake clock**: two and three ospfd over `Hub` take
  part, select the same winner, stop on an unsupported FAD and withdraw
  N, prune a router that does not list N; `no-participate` committed and
  taken away.
- **Unit, calculation**: the fifteen topology cases; the property on 300
  random topologies; the rules' order through `pruned`; last resort;
  0xFFFFFFFF.
- **Unit, labels and FIB**: the label table per algorithm over
  `Fib::Memory`; a label withdrawn when its prefix is cut off in N.
- **Integration**: ospfd beside the simulator's grid with FADs
  (`core_interop_test.rb`'s shape, no root).
- **FRR, in namespaces** (`OSPFV2_FRR=1`): FRR as a bystander, as
  "How it is tested" says.
- **Kernel**: label routes per algorithm in a namespace, as root.
- **Lab**: `test/lab/flexalgo_test.sh`.

## Pull requests

One topic each, in ospfv2, in this order:

1. **Link attributes, codec.** ASLA and its six sub-TLVs, the detail,
   the dissector's keys, the catalog entries.
2. **Link attributes, origination and reading.** The interface leaves
   and `admin-groups`, ASLA in extended link LSAs, extended link LSAs
   without Adj-SIDs, `LinkAttributes`, `show.topology`, the ASLA
   findings.
3. **FAD and FAPM, codec.** RI TLV 16 and its sub-TLVs, the FAPM, the
   detail, the FAD and FAPM findings and fault entries.
4. **Selection and participation.** `flex-algorithm`, its `definition`
   and `no-participate`, `node-segment flex-algorithm`, `FlexAlgo`,
   SR-Algorithm and Prefix-SIDs per algorithm, `show.flex_algo` without
   routes, the `flex_algo` event, ospf-cli.
5. **The calculation and labels.** The node and link filters, the label
   table per algorithm, the kernel, `routes` and `pruned`, the topology
   cases and the property.
6. **The simulator.** The topology keys, FADs and ASLA from simulated
   routers, the behaviours, `/api/fault`'s new entries.
7. **FRR as a bystander**, in namespaces, and the catalog's entries
   against FRR, written down (decision 8).
8. **The lab** `ospf-flexalgo`, `test/lab/flexalgo_test.sh`, CI.

Then routescope's spec for OSPF rows, and its pull requests.

Later, each after the lab:

9. **The M flag between areas**: FAPMs sent by ABRs and read, the
   EIA-ASBR LSA and the FAAM, inter-area and external prefixes per
   algorithm, the NSSA translator's FAPMs (section 13.1). A two-area lab.
10. **TI-LFA per algorithm**, inside ospfd's TI-LFA spec.

## Out of scope

- TI-LFA, in ospfd's own spec (above).
- The M flag and inter-area flex-algo, until step 9.
- AS-scoped FAD origination (decision 6).
- RFC 9843's bandwidth metric and constraints.
- Measured delay: the delay is configured.
- Steering IP traffic into an algorithm (BGP color, SR policy).
- RFC 3630 TE LSAs, sent or read, and RSVP-TE.
- Multi-topology, and OSPFv3.

## Decisions

The owner's answers, 2026-12-01: the recommended answer to each of the
draft's ten questions.

1. **Interop with no released peer.** FRR 10.2.1 and 10.7.1, and SR
   Linux 26.3.1, have no OSPF flex-algo (measured above). ospfd is
   tested against ospfd, the simulator, the fault catalog, isis's
   topology cases, and FRR as a bystander. A released peer joins when
   one runs OSPF flex-algo.
2. **The simulator sends FADs**, in step 6, with isis4r-sim's three
   behaviours.
3. **Configuration leaves.** Junos's leaves where Juniper's pages
   confirm them, read in PRs 2 and 4, as sr-ospf.md did; ospfd's own,
   under `protocols ospf`, where Junos has none, documented so.
4. **No `policy.flex_algo` or `link.attributes`.** A commit changes the
   definitions and the link attributes while ospfd runs. The
   configuration is the one way, as for everything else in ospfd.
5. **The M flag later.** Flex-algo stays inside one area until step 9,
   and until then ospfd stops taking part in a FAD with M set, as isisd
   did (isis decision 2).
6. **AS-scoped FADs are read, not sent.** ospfd reads FADs in AS-scoped
   RI LSAs from a reachable originator, and sends its own in area-scoped
   ones only. Section 5.2 makes AS scope a "SHOULD NOT" without local
   policy.
7. **TI-LFA per algorithm waits** for ospfd's TI-LFA spec, which covers
   every algorithm. Flex-algo is built without it. RFC 9855 section 8
   makes it a "MAY".
8. **No fault matrix document yet.** PR 7 records FRR's answers in its
   test and in this spec. The generated `docs/fault-matrix.md` stays
   protocol-conventions' item, with the SR entries.
9. **The lab's FRR node**, f1, sits on algorithm 0's path, pruned from
   both flex-algorithms, on FRR 10.2.1, the labs' pin.
10. **Per-algorithm SIDs on the router ID's /32 only**, as algorithm 0
    today. Per-prefix SIDs come later, for every algorithm at once.
