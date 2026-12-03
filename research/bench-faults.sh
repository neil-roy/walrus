#!/bin/bash
# Fault tolerance on the running testbed: how many shards can be down before reads, stores and
# pruning stop working.
#   research/bench-faults.sh                    # 1 MiB blob
#   SIZE=64k TIMEOUT=60 VARIANT=ks OUTDIR=dir research/bench-faults.sh
#
# 1. Store a blob with every node up (for ks it is pruned automatically).
# 2. Stop nodes one at a time, highest index first. After each stop, with `up` shards still up:
#      - read the blob from step 1 (unpruned needs n-2f primaries, pruned needs n-f secondaries)
#      - store a new blob (needs n-f shards); for ks, also note whether it got pruned (needs all n)
#    Each operation gets TIMEOUT seconds (a store below quorum retries forever otherwise).
# 3. Restart every stopped node (keeping its data) and wait until all are Active again.
# CSV: OUTDIR/faults.csv.
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
SIZE=$(parse_size "${SIZE:-1m}"); TIMEOUT=${TIMEOUT:-60}; EPOCHS=${EPOCHS:-2}
VARIANT=$(detect_variant)
OUTDIR=${OUTDIR:-$OUT/faults-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR/logs"
CSV="$OUTDIR/faults.csv"
n=$(n_shards); [ -n "$n" ] || { echo "testbed not reachable"; exit 1; }
f=$(( (n - 1) / 3 ))
flags=$(store_flags "$VARIANT")
mapfile -t members < <(committee)
echo "variant=$VARIANT n=$n f=$f (reads need $((n - 2 * f)) primaries or $((n - f)) secondaries; stores need $((n - f)))"

store_blob() {  # store_blob <file> <log>; prints the blob ID or nothing
  # shellcheck disable=SC2086
  RUST_LOG=info timeout "$TIMEOUT" "$W" --config "$C" store "$1" --epochs "$EPOCHS" $flags > "$2" 2>&1
  nocolor < "$2" | grep -oE 'Blob ID: \S+' | head -1 | cut -d' ' -f3
}
pruned_state() {  # pruned_state <store log>: confirmed/n and pruned nodes, or "-" if no prune ran
  nocolor < "$1" | grep -oE 'confirmed_shards=[0-9]+ n_shards=[0-9]+ n_nodes_pruned=[0-9]+' \
    | sed -E 's|confirmed_shards=([0-9]+) n_shards=([0-9]+) n_nodes_pruned=([0-9]+)|\1/\2 shards; \3 nodes pruned|' \
    | head -1 | grep . || echo "-"
}

base="$OUTDIR/logs/base.bin"; head -c "$SIZE" /dev/urandom > "$base"
B=$(store_blob "$base" "$OUTDIR/logs/store-base.log")
[ -n "$B" ] || { echo "initial store failed: $OUTDIR/logs/store-base.log"; exit 1; }
echo "stored $B ($(pruned_state "$OUTDIR/logs/store-base.log"))"

echo "variant,n_shards,f,nodes_down,shards_up,read_ok,read_ms,read_fallback,store_ok,store_ms,prune_result" > "$CSV"
stopped=()
for (( i = ${#members[@]}; i >= 1; i-- )); do
  down_shards=0
  for m in "${stopped[@]}"; do down_shards=$(( down_shards + ${m##* } )); done
  up=$(( n - down_shards ))
  k=${#stopped[@]}
  rl="$OUTDIR/logs/read-down$k.log"
  t0=$(now_ms); RUST_LOG=info timeout "$TIMEOUT" "$W" --config "$C" read "$B" --out "$base.out" > "$rl" 2>&1; t1=$(now_ms)
  cmp -s "$base" "$base.out" && rok=1 || rok=0; rm -f "$base.out"
  fb=$(grep -c 'retrying the read with secondary slivers' "$rl")
  nf="$OUTDIR/logs/new-down$k.bin"; head -c "$SIZE" /dev/urandom > "$nf"
  t2=$(now_ms); nb=$(store_blob "$nf" "$OUTDIR/logs/store-down$k.log"); t3=$(now_ms)
  [ -n "$nb" ] && sok=1 || sok=0
  pr=$(pruned_state "$OUTDIR/logs/store-down$k.log")
  echo "$VARIANT,$n,$f,$k,$up,$rok,$((t1 - t0)),$fb,$sok,$((t3 - t2)),$pr" >> "$CSV"
  echo "$k node(s) down, $up/$n shards up: read=$([ $rok = 1 ] && echo OK || echo FAIL) ($((t1 - t0)) ms)  store=$([ $sok = 1 ] && echo OK || echo FAIL) ($((t3 - t2)) ms)  prune: $pr"
  [ "$i" -le 1 ] && break        # keep at least one node running
  [ $rok = 0 ] && [ $sok = 0 ] && break   # nothing works any more
  next=${members[$((i - 1))]}
  read -r idx _ _ shards <<< "$next"
  "$REPO/research/node.sh" stop "$idx" > /dev/null
  stopped+=("$idx $shards")
done

echo "restarting stopped nodes..."
for m in "${stopped[@]}"; do "$REPO/research/node.sh" start "${m%% *}" > /dev/null; done
for _ in $(seq 1 60); do
  act=$(wal health --committee 2>/dev/null | grep -oE 'Active: [0-9]+' | grep -oE '[0-9]+')
  [ "${act:-0}" = "${#members[@]}" ] && break; sleep 5
done
echo "Active nodes: ${act:-?}/${#members[@]}"
echo "CSV: $CSV"
