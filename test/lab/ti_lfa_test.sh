#!/usr/bin/env bash
# The TI-LFA lab and its gate (docs/design/ti-lfa.md, "The lab", step 6):
# routescope/labs/ospf-tilfa, six ospfd routers and FRR in a ring, a
# broadcast network, the simulator behind r3.
#
#   repairs: r1's and r6's backups, read back as the routers forward
#     them (test/lab/ti_lfa_repairs.rb), each RFC 9855 section 5 case the
#     ring gives; f1's Adj-SID with B clear; r1's kernel as its show.fib.
#   failover: a flow from r1 to r3 every 10 ms while r1's port on N loses
#     carrier: with r1's ospfd stopped, with TI-LFA and without, so the
#     kernel alone carries it; with ospfd running; then the port out of
#     the bridge, carrier kept, which BFD finds.
#   behaviours: the simulator's srgb_change, stale_lsa and flap, read at
#     r3 and r1.
#   areas (docs/design/ti-lfa-inter-area.md, 7c): s1 and t1 are in area
#     0.0.0.1, r3 its border router; t1 an ASBR. r1 and r6 repair t1 and
#     its external toward r3, the exit; what leaves r3 during the repair
#     is captured on its link to s1.
#
# Needs containerlab, sudo, the mpls_router and mpls_iptunnel modules,
# FRR 10.2.1's image, and bfd4r beside this repository (../bfd4r).
# KEEP_LAB=1 leaves the lab up. IMAGE=ospfv2:mine builds and runs that tag
# instead of ospfv2:latest; SKIP_BUILD=1 uses it as it is. MEASURE=1
# prints each failover's loss without holding it to a bound.
#
#   test/lab/ti_lfa_test.sh        from the ospfv2 folder
set -uo pipefail
# A check greps a pipe without -q: grep -q stops at its match, the writer
# can then fail on the closed pipe, and pipefail fails the check though
# the line was there.
cd "$(dirname "$0")/../.."

BASE="${TI_LFA_TEST_DIR:-$(mktemp -d)}"
IMAGE="${IMAGE:-ospfv2:latest}"
NAME=ospf-tilfa
HERE="$PWD"
PASSED=0
STEP=''
DEPLOYED=''

step() { STEP="$*"; echo; echo "=== $*"; }
ok() { echo "  ok   $*"; PASSED=$((PASSED + 1)); }
fail() {
  echo "  FAIL $*"
  local diag
  diag="$( {
    for n in r1 r2 r6; do
      echo "--- $n"
      api "$n" show.neighbors; api "$n" show.ti_lfa
      docker exec "clab-$NAME-$n" ip route show 10.255.0.3
      docker logs --tail 20 "clab-$NAME-$n"
    done
    echo "--- f1"
    docker exec "clab-$NAME-f1" vtysh -c 'show ip ospf neighbor'
  } 2>&1 )"
  echo "$diag"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error title=TI-LFA lab::failed at ${STEP}: $* (after ${PASSED} passed checks)"
    echo "::error title=TI-LFA lab state::$(echo "$diag" | tail -n 120 | sed 's/%/%25/g' | awk '{printf "%s%%0A", $0}')"
  fi
  exit 1
}
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$what"; else fail "$what"; fi; }
wait_for() {
  local secs="$1" what="$2"; shift 2
  local end=$((SECONDS + secs))
  until "$@" >/dev/null 2>&1; do
    ((SECONDS >= end)) && fail "$what (not within ${secs}s)"
    sleep 1
  done
  ok "$what"
}
cleanup() {
  local rc=$?
  if [ -z "${KEEP_LAB:-}" ] && [ -n "$DEPLOYED" ]; then
    (cd "$BASE/$NAME" && sudo containerlab destroy -t "$NAME.clab.yml" --cleanup >/dev/null 2>&1) || true
  fi
  [ -n "${GITHUB_ACTIONS:-}" ] && ((rc == 0)) && echo "::notice title=TI-LFA lab::${PASSED} checks passed"
  exit $rc
}
trap cleanup EXIT

# One ospfd API call, its answer as JSON.
api() {
  docker exec "clab-$NAME-$1" ruby -rsocket -rjson -e '
    s = UNIXSocket.new("/run/ospfv2/ospfd.sock")
    s.puts JSON.generate(id: 1, method: ARGV[0], params: JSON.parse(ARGV[1]))
    r = JSON.parse(s.gets)
    puts JSON.generate(r["result"] || r)' "$2" "${3:-{\}}"
}
# A commit of set or delete lines on +node+.
commit() {
  local node="$1"; shift
  api "$node" config.load "$(ruby -rjson -e 'puts JSON.generate(lines: ARGV)' "$@")" >/dev/null
  api "$node" config.commit '{}' | grep '"ok":true' >/dev/null
}
# The simulator's HTTP API, from inside s1.
sim() {
  docker exec "clab-$NAME-s1" ruby -rnet/http -e '
    m, path, body = ARGV
    h = Net::HTTP.new("127.0.0.1", 8080)
    r = m == "GET" ? h.get(path) : h.post(path, body || "{}", "Content-Type" => "application/json", "X-OSPFv2" => "1")
    puts r.body' "$@"
}
# ospfd +node+'s neighbors all Full, and +n+ of them.
full() {
  api "$1" show.neighbors | ruby -rjson -e 'n = JSON.parse($stdin.read); exit(n.size == ARGV[0].to_i && n.all? { _1["state"] == "full" } ? 0 : 1)' "$2"
}
frr_full() { [ "$(docker exec "clab-$NAME-f1" vtysh -c 'show ip ospf neighbor' | grep -c Full)" = 2 ]; }
# r1's BFD sessions to r2 and r6 both up.
bfd_up() {
  api r1 show.neighbors | ruby -rjson -e 'b = JSON.parse($stdin.read).filter_map { _1["bfd"] }; exit(b == %w[up up] ? 0 : 1)'
}
# Every router's Adj-SIDs, { router ID => { label => neighbor } }: ospfd's
# label tables, and f1's extended links.
adj_tables() {
  echo -n '{'
  for n in 1 2 3 4 5 6; do
    api "r$n" show.labels | ruby -rjson -e '
      t = JSON.parse($stdin.read).select { _1["kind"] == "adj_sid" }.to_h { [_1["label"], _1["fec"]] }
      print JSON.generate(ARGV[0] => t)[1..-2], ","' "10.255.0.$n"
  done
  docker exec "clab-$NAME-f1" vtysh -c 'show ip ospf database segment-routing self-originate json' | ruby -rjson -e '
    a = { "10.0.17.1" => "10.255.0.1", "10.0.67.1" => "10.255.0.6" }
    l = JSON.parse($stdin.read)["srNodes"][0]["extendedLink"]
    print JSON.generate("10.255.0.7" => l.to_h { [_1["inputLabel"], a.fetch(_1["nexthop"])] })[1..-2]'
  echo '}'
}
# +node+'s backups, one line per loopback (test/lab/ti_lfa_repairs.rb).
repairs() {
  local f="$BASE/tables.json"
  { echo -n '{"routes":'; api "$1" show.routes; echo -n ',"adj":'; adj_tables; echo '}'; } > "$f"
  ruby test/lab/ti_lfa_repairs.rb "$f"
}
repair_is() { [ "$(repairs "$1" | grep "^$2 ")" = "$2 $3" ]; }
# f1's Adj-SID to r6 that r1's repairs push, and the flags f1 gives it:
# B (0x80) must be clear (RFC 8665 6.1; docs/design/ti-lfa.md, question 5).
f1_adj_b_clear() {
  local label flags
  label=$(api r1 show.routes | ruby -rjson -e 'r = JSON.parse($stdin.read)["routes"].find { _1["prefix"] == "10.255.0.3/32" }; puts r.dig("backup", "labels", 0)')
  flags=$(docker exec "clab-$NAME-f1" vtysh -c 'show ip ospf database opaque-area self-originate' |
    awk -v l="$label" '/Flags:/ { f = $2 } /Label:/ && $2 == l { print f }')
  [ -n "$flags" ] && (( (flags & 0x80) == 0 ))
}
# r1's show.fib: every row installed, routes and backups, and +n+ backups.
fib_installed() {
  api r1 show.fib | ruby -rjson -e '
    rows = JSON.parse($stdin.read)["routes"]
    backups = rows.count { _1["metric"] == 120 }
    exit(rows.all? { _1["state"] == "installed" } && backups >= ARGV[0].to_i ? 0 : 1)' "$1"
}
spf_state() { api r1 show.spf | ruby -rjson -e 'puts JSON.parse($stdin.read)["state"]'; }
kernel_has_backup() { [ "$(docker exec "clab-$NAME-r1" ip route show 10.255.0.3 | grep -c 'metric 120')" = 1 ]; }
route_has() { docker exec "clab-$NAME-$1" ip route show "$2" | grep "$3" >/dev/null; }
no_route() { [ -z "$(docker exec "clab-$NAME-$1" ip route show "$2")" ]; }
# +node+'s show.overview says it is an area border router.
is_abr() { api "$1" show.overview | grep '"abr":true' >/dev/null; }
# r1's database holds r3's type 4 for t1 in the backbone, and t1's type 5
# for its external with forwarding address 0.0.0.0 (RFC 2328 16.4 (3)).
type4_and_type5() {
  api r1 show.database '{"detail":true}' | ruby -rjson -e '
    l = JSON.parse($stdin.read)
    t4 = l.any? { _1["type"] == 4 && _1["area"] == "0.0.0.0" && _1["ls_id"] == "10.255.0.10" && _1["advr"] == "10.255.0.3" }
    t5 = l.any? { _1["type"] == 5 && _1["ls_id"] == "172.16.10.0" && _1["advr"] == "10.255.0.10" &&
                  _1.dig("detail", "forwarding") == "0.0.0.0" }
    exit(t4 && t5 ? 0 : 1)'
}
# t1's type 5 still at r1, live, while r3's type 4 for t1 is gone or at
# MaxAge: r1 loses the external because it no longer reaches the ASBR
# (RFC 2328 16.4 (3)), not because the type 5 went.
type5_kept_type4_gone() {
  api r1 show.database | ruby -rjson -e '
    l = JSON.parse($stdin.read)
    t4 = l.any? { _1["type"] == 4 && _1["ls_id"] == "10.255.0.10" && _1["advr"] == "10.255.0.3" && _1["age"] < 3600 }
    t5 = l.any? { _1["type"] == 5 && _1["ls_id"] == "172.16.10.0" && _1["advr"] == "10.255.0.10" && _1["age"] < 3600 }
    exit(!t4 && t5 ? 0 : 1)'
}
# What leaves r3 for s1 while r1's ospfd is stopped and its eth1 down:
# pings from r1's loopback to t1 and to t1's external, captured on r3's
# eth3. Prints tcpdump's lines, or fails with its stderr when it does not
# say it is listening within 10 s: a capture that missed the probes would
# look like a forwarding failure. icmp comes first in the filter: in a
# BPF filter, mpls moves the offsets of what follows into the MPLS
# payload, so "mpls or icmp" never matches a plain IP packet. Only this
# capture is stopped: its PID, timeout's, which passes the signal on to
# tcpdump, is kept in r3 and signalled, so another tcpdump there runs on.
exit_capture() {
  local f="$BASE/exit.txt" e="$BASE/exit.err" p end=$((SECONDS + 10))
  local pidfile="/tmp/ti_lfa_exit_capture.$$.pid"
  : > "$e"
  docker exec "clab-$NAME-r3" sh -c 'echo $$ > "$1"; exec timeout 30 tcpdump -nn -l -i eth3 "icmp or mpls"' _ "$pidfile" \
    > "$f" 2> "$e" &
  p=$!
  until grep 'listening on eth3' "$e" >/dev/null 2>&1; do
    if ((SECONDS >= end)) || ! kill -0 "$p" 2>/dev/null; then
      docker exec "clab-$NAME-r3" sh -c 'kill "$(cat "$1")"' _ "$pidfile" 2>/dev/null
      wait "$p"
      echo "tcpdump on r3's eth3 not listening within 10 s; its stderr:"
      cat "$e"
      return 1
    fi
    sleep 0.2
  done
  sudo nsenter -t "$(pid r1)" -n ping -q -i 0.2 -c 5 -W 1 -I 10.255.0.1 10.255.0.10 >/dev/null 2>&1
  sudo nsenter -t "$(pid r1)" -n ping -q -i 0.2 -c 5 -W 1 -I 10.255.0.1 172.16.10.1 >/dev/null 2>&1
  sleep 0.5
  docker exec "clab-$NAME-r3" sh -c 'kill -INT "$(cat "$1")"; rm -f "$1"' _ "$pidfile"
  wait "$p"
  cat "$f"
  sed 's/^/tcpdump: /' "$e"
}
pid() { docker inspect -f '{{.State.Pid}}' "clab-$NAME-$1"; }
# Echo requests r3 has taken in, from its kernel's counters (Icmp:
# InEchos). A capture drops packets on a loaded host; the counter does not.
echos() { docker exec "clab-$NAME-r3" awk '/^Icmp:/ && h { print $10 } /^Icmp:/ { h = 1 }' /proc/net/snmp; }
# A flow from r1's loopback to r3's, every 10 ms for 8 s, with +down+ run
# 2 s in: how many of its 800 never reached r3.
lost() {
  local down="$1" a b p
  a=$(echos)
  sudo nsenter -t "$(pid r1)" -n ping -q -i 0.01 -c 800 -I 10.255.0.1 10.255.0.3 >/dev/null 2>&1 &
  p=$!
  sleep 2
  eval "$down"
  wait $p
  sleep 0.5
  b=$(echos)
  echo $((800 - (b - a)))
}
# A behaviour started on s1, by its JSON.
behave() { sim POST /api/behave "$1" | grep '"behaviour":' >/dev/null; }
no_behaviour() { [ "$(sim GET /api/faults | ruby -rjson -e 'p JSON.parse($stdin.read)["behaviour"]')" = nil ]; }
# r1's log, in the last 30 s, says it dropped r2 on BFD.
bfd_dropped() { docker logs --since 30s "clab-$NAME-r1" 2>&1 | grep '10.255.0.2@10.0.126.2: full -> down (BFD down)' >/dev/null; }
# Port +port+ of N's bridge back, and r1 as it was.
restore() {
  docker exec "clab-$NAME-sw" ip link set "$1" master br0 2>/dev/null
  docker exec "clab-$NAME-sw" ip link set "$1" up
  wait_for 60 "r1 Full with f1, r2 and r6 again" full r1 3
  wait_for 30 "r1's BFD sessions up again" bfd_up
  wait_for 30 "r1's kernel holds the backup to r3 again" kernel_has_backup
  # No wait for a quiet SPF back-off: a failure in its long wait keeps
  # eth1's backups until SPF moves the routes
  # (docs/design/ti-lfa-held-backups.md).
}
# The loss of one failover, held to at most +max+ unless MEASURE is set.
held() {
  local what="$1" n="$2" max="$3"
  echo "  ...  $what: $n of 800 lost, at 10 ms each"
  if [ -n "${MEASURE:-}" ] || ((n <= max)); then ok "$what: $n lost, at most $max"; else fail "$what: $n lost, more than $max"; fi
}

step "image"
if [ -z "${SKIP_BUILD:-}" ]; then
  test/lab/bases.sh Dockerfile || fail "base images"
  docker build -q -t "$IMAGE" --build-context bfd4r="${BFD4R:-../bfd4r}" . >/dev/null || fail "docker build"
fi
check "ospfv2 image" docker image inspect "$IMAGE"
check "FRR 10.2.1 image" docker image inspect quay.io/frrouting/frr:10.2.1
check "MPLS in the host's kernel" test -e /proc/sys/net/mpls/platform_labels

step "deploy"
mkdir -p "$BASE"
cp -r "routescope/labs/$NAME" "$BASE/"
sed -i "s|image: ospfv2:latest|image: $IMAGE|" "$BASE/$NAME/$NAME.clab.yml"
(cd "$BASE/$NAME" && sudo containerlab deploy -t "$NAME.clab.yml") || fail "containerlab deploy"
DEPLOYED=1
cd "$HERE" || exit 1
wait_for 120 "r1 Full with f1, r2 and r6" full r1 3
wait_for 60 "r2 Full with r1, r6, r3 and r5" full r2 4
wait_for 60 "r3 Full with r2, r4 and s1" full r3 3
wait_for 60 "r4 Full with r3 and r5" full r4 2
wait_for 60 "r5 Full with r4, r6 and r2" full r5 3
wait_for 60 "r6 Full with r1, r2, r5 and f1" full r6 4
wait_for 60 "f1 Full with r1 and r6" frr_full
check "r3 is an area border router, area 0.0.0.1 behind it" is_abr r3
wait_for 30 "r1 holds r3's type 4 for t1 and t1's type 5, forwarding 0.0.0.0" type4_and_type5
wait_for 30 "r1's BFD sessions to r2 and r6 up" bfd_up

step "repairs at r1: eth1 to N with node protection, eth2 to f1"
# RFC 9855 5.4: with r2 down, P is f1 and Q r4, three Adj-SIDs apart, the
# first f1's; then the destination's Node-SID in Q's SRGB (7.1).
wait_for 60 "r3: adj f1-r6, r6-r5, r5-r4, then r3's SID in r4's SRGB (5.4)" \
  repair_is r1 10.255.0.3 "via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4"
# t1 is inter-area: the repair goes to its exit, r3, the only ABR; Q is
# r4, so r3's Node-SID, then t1's Prefix-SID in r3's SRGB, not r4's.
wait_for 30 "t1, inter-area: to r3, the exit, then t1's SID in r3's SRGB" \
  repair_is r1 10.255.0.10 "inter via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4, node t1@r3; exit r3"
# The external has no Prefix-SID: the repair ends at r3, which forwards IP.
wait_for 30 "t1's external, behind r3's type 4: to r3, then IP" \
  repair_is r1 172.16.10.0/24 "ext2 via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4; exit r3"
wait_for 30 "r4, Q itself: no SID after the Adj-SIDs" \
  repair_is r1 10.255.0.4 "via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4"
wait_for 30 "r5: two Adj-SIDs" repair_is r1 10.255.0.5 "via f1 node p_and_q_apart: adj f1-r6, adj r6-r5"
# Node protection cannot protect the neighbor itself: link protection's
# backup instead, avoiding N, not across it to r6 (RFC 5286 3.3).
wait_for 30 "r2, the neighbor: the link's backup, P f1 and Q r6 adjacent (5.3)" \
  repair_is r1 10.255.0.2 "via f1 link fallback p_and_q_adjacent: adj f1-r6, node r2@r6"
wait_for 30 "r6, the neighbor across N: the link's backup" \
  repair_is r1 10.255.0.6 "via f1 link fallback p_and_q_adjacent: adj f1-r6"
wait_for 30 "f1, behind eth2: across N to r6, then r6's Adj-SID to f1 (5.3)" \
  repair_is r1 10.255.0.7 "via r6 link p_and_q_adjacent: adj r6-f1"
check "f1's Adj-SID in r1's repairs has B clear (RFC 8665 6.1)" f1_adj_b_clear

step "repairs at r6: eth1 to N, link protection"
# RFC 9855 5.1: f1 is in P and Q; the destination's SID in f1's SRGB.
for n in 1 2 3 4 5; do
  wait_for 30 "r$n: f1, a neighbor in P and Q, r$n's SID in f1's SRGB (5.1)" \
    repair_is r6 "10.255.0.$n" "via f1 link neighbor: node r$n@f1"
done
wait_for 30 "f1 itself: no label" repair_is r6 10.255.0.7 "via f1 link neighbor:"
# r6, a second PLR: Q is f1, not the exit, so r3's SID in f1's SRGB.
wait_for 30 "t1 from r6: r3's SID in f1's SRGB, then t1's in r3's" \
  repair_is r6 10.255.0.10 "inter via f1 link neighbor: node r3@f1, node t1@r3; exit r3"
wait_for 30 "t1's external from r6: r3's SID in f1's SRGB, then IP" \
  repair_is r6 172.16.10.0/24 "ext2 via f1 link neighbor: node r3@f1; exit r3"

step "the kernel"
wait_for 30 "r1's show.fib: every route and backup installed, 7 backups or more" fib_installed 7
check "r1's kernel: r3's backup at metric 120, four labels through f1" \
  route_has r1 10.255.0.3 "15[0-9]*/15[0-9]*/15[0-9]*/24003 via 10.0.17.2 dev eth2 proto ospfv2 metric 120"
wait_for 30 "r1's loopback reaches r3's" sudo nsenter -t "$(pid r1)" -n ping -c 2 -W 1 -I 10.255.0.1 10.255.0.3

# r1's daemon is stopped (SIGSTOP, from the host, by its container's
# PID: ospfd is PID 1 there) before the carrier goes, so what follows is
# the kernel's alone, as in the first moments of a failure (step 5c).
step "the kernel alone: r1's ospfd stopped, then its port on N loses carrier"
n=$(lost "sudo kill -STOP $(pid r1); docker exec clab-$NAME-sw ip link set eth1 down")
# Still stopped, eth1 still down: only the backups forward. s1's SRGB is
# still 30000 (srgb_change comes later). A capture can drop packets, so
# one of each is enough.
out=$(exit_capture)
ready=$?
sudo kill -CONT "$(pid r1)"
held "on the backup through f1" "$n" "${MAX_KERNEL_LOSS:-20}"
((ready == 0)) || fail "$out"
echo "$out" | sed 's/^/       /'
check "r3 sends t1's packets to s1 with 30010, t1's SID in s1's SRGB" \
  sh -c "echo \"\$1\" | grep 'label 30010.*> 10.255.0.10: ICMP echo request' >/dev/null" _ "$out"
check "r3 sends the external's packets to s1 as IP" \
  sh -c "echo \"\$1\" | grep -v MPLS | grep 'IP 10.255.0.1 > 172.16.10.1: ICMP echo request' >/dev/null" _ "$out"
restore eth1
check "commit: TI-LFA off on r1's eth1" commit r1 "delete protocols ospf area 0.0.0.0 interface eth1 post-convergence-lfa"
wait_for 30 "r1's kernel has no backup to r3" sh -c "! docker exec clab-$NAME-r1 ip route show 10.255.0.3 | grep -q 'metric 120'"
n=$(lost "sudo kill -STOP $(pid r1); docker exec clab-$NAME-sw ip link set eth1 down")
sudo kill -CONT "$(pid r1)"
echo "  ...  without TI-LFA: $n of 800 lost"
if ((n >= 550)); then ok "without TI-LFA, no backup: $n lost, all after the failure"; else fail "without TI-LFA: only $n lost"; fi
docker exec "clab-$NAME-sw" ip link set eth1 up
check "commit: TI-LFA back on r1's eth1" commit r1 "set protocols ospf area 0.0.0.0 interface eth1 post-convergence-lfa node-protection"
restore eth1

# ospfd running: the kernel takes the backup, ospfd hears the carrier go
# (step 2c) and converges, and f1 after it. The loss is the whole of it.
step "failover: r1's port on N loses carrier, ospfd running"
n=$(lost "docker exec clab-$NAME-sw ip link set eth1 down")
held "with TI-LFA" "$n" "${MAX_TI_LFA_LOSS:-100}"
wait_for 30 "r1 converges through f1" route_has r1 10.255.0.3 "16003 via 10.0.17.2"
restore eth1

# Right after N came back, r1's SPF is in the RFC 8405 back-off and its
# router-LSA within MinLSInterval. SPF waits up to the long delay, 5 s;
# eth1's backups stay in the kernel until it moves the routes
# (docs/design/ti-lfa-held-backups.md). Before that fix, 428 to 443 lost.
step "failover: r1's port on N loses carrier just after N came back"
# Said, not held: BFD and the kernel can take long enough to reach quiet.
echo "  ...  r1's SPF back-off: $(spf_state)"
n=$(lost "docker exec clab-$NAME-sw ip link set eth1 down")
held "with TI-LFA, SPF in its back-off" "$n" "${MAX_TI_LFA_LOSS:-100}"
wait_for 30 "r1 converges through f1" route_has r1 10.255.0.3 "16003 via 10.0.17.2"
restore eth1

step "failover: r1's port out of N's bridge, carrier kept, BFD"
# Carrier stays up, so the kernel keeps the route through eth1. At BFD
# Down ospfd takes the repair itself, IP and label routes, without
# waiting for SPF (docs/design/ti-lfa-repair-on-detection.md). So no wait
# for a quiet back-off: right after N came back, SPF is in RFC 8405's
# long wait, which cost 518 of 800 before. The bound is BFD's detection.
echo "  ...  r1's SPF back-off: $(spf_state)"
n=$(lost "docker exec clab-$NAME-sw ip link set eth1 nomaster")
held "BFD at 300 ms times 3, then the repair" "$n" "${MAX_BFD_LOSS:-200}"
check "r1 dropped r2 on BFD, not the dead interval" bfd_dropped
restore eth1

step "behaviours: the simulator's, read at r3 and r1"
check "s1 has no behaviour running" no_behaviour
wait_for 30 "r3 pushes 30010 toward t1, its index in s1's SRGB" route_has r3 10.255.0.10 "30010 via 10.0.39.2"
check "srgb_change: s1's SRGB moved to 130000" behave '{"name":"srgb_change","router":"sim","start":130000}'
wait_for 30 "r3 pushes 130010 toward t1" route_has r3 10.255.0.10 "130010 via 10.0.39.2"
sim POST /api/behave/stop >/dev/null
wait_for 30 "stopped: r3 pushes 30010 again" route_has r3 10.255.0.10 "30010 via 10.0.39.2"
check "stale_lsa: t1's LSAs left as they were, s1 reports t1 gone" behave '{"name":"stale_lsa","router":"t1"}'
wait_for 30 "r3 has no route to t1 (RFC 2328 16.1 (2)(b))" no_route r3 10.255.0.10
wait_for 30 "r1 has no route to t1" no_route r1 10.255.0.10
# r3 no longer reaches the ASBR, so it withdraws its type 4 (RFC 2328
# 12.4.3), and r1 loses the external with it.
wait_for 30 "r1 has no route to t1's external" no_route r1 172.16.10.0/24
wait_for 10 "r1 still has t1's type 5, and r3's type 4 for t1 is gone or at MaxAge" type5_kept_type4_gone
sim POST /api/behave/stop >/dev/null
wait_for 30 "stopped: r3 has t1 again" route_has r3 10.255.0.10 "30010 via 10.0.39.2"
wait_for 30 "stopped: r1 has t1's backup again" repair_is r1 10.255.0.10 "inter via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4, node t1@r3; exit r3"
wait_for 30 "stopped: r1 has the external's backup again" repair_is r1 172.16.10.0/24 "ext2 via f1 node p_and_q_apart: adj f1-r6, adj r6-r5, adj r5-r4, node r3@r4; exit r3"
check "flap: s1's hellos stopped once" behave '{"name":"flap","count":1}'
wait_for 15 "r3 loses t1 at its dead interval" no_route r3 10.255.0.10
wait_for 30 "the hellos back: r3 has t1 again" route_has r3 10.255.0.10 "30010 via 10.0.39.2"
wait_for 30 "r3 Full with s1 again" full r3 3

echo
echo "${PASSED} checks passed"
