#!/bin/bash
# Storage cost per blob, in theory and in practice, on the running testbed.
#   research/bench-storage.sh                   # sizes 1k 64k 1m max, one blob each
#   COPIES=3 research/bench-storage.sh 1m       # several blobs per size (disk numbers get less noisy)
#   SETTLE=120 ...                              # seconds to wait before the second disk snapshot
#   VARIANT=ks OUTDIR=dir ...
#
# Theory (no testbed state involved): from the client's dry-run encoded size E for n shards,
#   symbol size S = (E - n*(64n+32)) / (n*(k_p+k_s)),  k_p = n-2f, k_s = n-f, f = (n-1)/3
#   primary sliver = k_s*S, secondary sliver = k_p*S, metadata = 64n+32 bytes (stored once per node)
#   full RS2 = n*(k_s+k_p)*S + nodes*metadata;   KS (primaries pruned) = n*k_p*S + nodes*metadata
# Practice: research/storage.sh fetches every primary/secondary sliver and the metadata of each blob
#   from every node and sums the bytes actually served (after pruning, for ks).
# Disk: per-node RocksDB size before storing, right after, and SETTLE seconds later. RocksDB frees
#   deleted data only when it compacts, so pruned bytes may still be on disk for a while.
# CSVs: OUTDIR/storage-theory.csv, storage-blobs.csv, storage-disk.csv.
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
COPIES=${COPIES:-1}; EPOCHS=${EPOCHS:-2}; SETTLE=${SETTLE:-60}
VARIANT=$(detect_variant)
OUTDIR=${OUTDIR:-$OUT/storage-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR/logs"
[ $# -gt 0 ] || set -- 1k 64k 1m max
n=$(n_shards); [ -n "$n" ] || { echo "testbed not reachable"; exit 1; }
nodes=$(n_nodes)
flags=$(store_flags "$VARIANT")
echo "variant=$VARIANT n_shards=$n nodes=$nodes copies=$COPIES sizes=$*"

disk_snapshot() {  # disk_snapshot <label>
  for d in "$WD"/dryrun-node-*[0-9]/; do
    [ -d "$d" ] && echo "$VARIANT,$1,$(basename "$d"),$(du -sb "$d" | cut -f1)"
  done >> "$OUTDIR/storage-disk.csv"
}
echo "variant,when,node,disk_bytes" > "$OUTDIR/storage-disk.csv"
disk_snapshot before

echo "variant,n_shards,nodes,size_bytes,encoded_bytes,symbol_size,primary_sliver,secondary_sliver,metadata,full_bytes,ks_bytes,ks_saving_pct" > "$OUTDIR/storage-theory.csv"
declare -a blobs=()
for s in "$@"; do
  sz=$(parse_size "$s"); [ -n "$sz" ] || { echo "bad size '$s'"; continue; }
  f="$OUTDIR/logs/blob-$sz.bin"; head -c "$sz" /dev/urandom > "$f"
  enc=$(wal store "$f" --epochs 1 --dry-run --json 2>/dev/null \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["encodedSize"])' 2>/dev/null)
  [ -n "$enc" ] || { echo "$sz B: too large for this committee"; continue; }
  python3 -I - "$VARIANT" "$n" "$nodes" "$sz" "$enc" >> "$OUTDIR/storage-theory.csv" <<'PY'
import sys
variant, n, nodes, size, enc = sys.argv[1], *map(int, sys.argv[2:])
f = (n - 1) // 3; kp, ks = n - 2 * f, n - f; meta = 64 * n + 32
S, rest = divmod(enc - n * meta, n * (kp + ks))
assert rest == 0, f"encoded size {enc} does not fit the formula (remainder {rest})"
full = n * (kp + ks) * S + nodes * meta; pruned = n * kp * S + nodes * meta
print(f"{variant},{n},{nodes},{size},{enc},{S},{ks*S},{kp*S},{meta},{full},{pruned},{100*(1-pruned/full):.2f}")
PY
  for c in $(seq 1 "$COPIES"); do
    head -c "$sz" /dev/urandom > "$f"
    log="$OUTDIR/logs/store-$sz-$c.log"
    # shellcheck disable=SC2086
    RUST_LOG=info "$W" --config "$C" store "$f" --epochs "$EPOCHS" $flags > "$log" 2>&1
    bid=$(nocolor < "$log" | grep -oE 'Blob ID: \S+' | head -1 | cut -d' ' -f3)
    [ -n "$bid" ] && blobs+=("$sz:$bid") && echo "stored $sz B copy $c: $bid" || echo "store FAILED: $log"
  done
done
disk_snapshot after_store

echo "variant,size_bytes,blob_id,node,pairs,primary_bytes,secondary_bytes,metadata_bytes,total_bytes" > "$OUTDIR/storage-blobs.csv"
for entry in "${blobs[@]}"; do
  sz=${entry%%:*}; bid=${entry#*:}
  out=$("$REPO/research/storage.sh" "$bid" 2>&1)
  csv=$(echo "$out" | grep -oE 'CSV: \S+' | cut -d' ' -f2)
  [ -f "$csv" ] || { echo "storage.sh failed for $bid"; continue; }
  tail -n +2 "$csv" | while IFS=, read -r node _ pairs pb sb mb tot; do
    echo "$VARIANT,$sz,$bid,$node,$pairs,$pb,$sb,$mb,$tot"
  done >> "$OUTDIR/storage-blobs.csv"
  rm -f "$csv"
done

echo "waiting ${SETTLE}s before the second disk snapshot..."; sleep "$SETTLE"
disk_snapshot after_settle

python3 -I - "$OUTDIR" <<'PY'
import csv, sys, collections
d = sys.argv[1]
theory = {int(r["size_bytes"]): r for r in csv.DictReader(open(f"{d}/storage-theory.csv"))}
per = collections.defaultdict(lambda: collections.Counter())
for r in csv.DictReader(open(f"{d}/storage-blobs.csv")):
    k = (int(r["size_bytes"]), r["blob_id"])
    for c in ("primary_bytes", "secondary_bytes", "metadata_bytes", "total_bytes"): per[k][c] += int(r[c])
print(f"{'size':>9} {'theory full':>12} {'theory KS':>11} {'saving':>7} | {'measured':>10} {'primary':>10} {'secondary':>10}")
for (size, bid), c in sorted(per.items()):
    t = theory.get(size, {})
    print(f"{size:>9} {t.get('full_bytes',''):>12} {t.get('ks_bytes',''):>11} {t.get('ks_saving_pct',''):>6}% | "
          f"{c['total_bytes']:>10} {c['primary_bytes']:>10} {c['secondary_bytes']:>10}")
disk = collections.defaultdict(int)
for r in csv.DictReader(open(f"{d}/storage-disk.csv")): disk[r["when"]] += int(r["disk_bytes"])
print("disk (all nodes): " + ", ".join(f"{k} {v:,} B" for k, v in disk.items()))
PY
echo "CSVs in $OUTDIR"
