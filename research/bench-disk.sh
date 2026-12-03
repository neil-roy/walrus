#!/bin/bash
# On-disk footprint of pruned vs unpruned blobs on the running ks testbed (needs the fork's `--prune`).
#   research/bench-disk.sh                      # 3 blobs of 64 MiB each way
#   COUNT=5 SIZE=16m OUTDIR=dir research/bench-disk.sh
#
# Why: sliver column families have 256 MiB write buffers, so new slivers sit in the write-ahead log
# (*.log) and memtables for a long time and `du` counts every byte written, pruned or not. RocksDB only
# writes data files (*.sst, and *.blob for values >= 1 MiB) when a memtable is flushed; a primary that
# was written and pruned before the flush never reaches a data file. Primaries flushed before pruning
# are only reclaimed later, by compaction + blob-file garbage collection.
# Steps (restarting all nodes makes RocksDB replay the log and flush it into data files):
#   restart -> base -> store COUNT pruned blobs -> snapshot -> restart -> snapshot
#   -> store COUNT blobs with --prune=false -> snapshot -> restart -> snapshot
# CSV: OUTDIR/disk.csv (bytes per file type, summed over all nodes, at each step).
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
COUNT=${COUNT:-3}; SIZE=$(parse_size "${SIZE:-64m}"); EPOCHS=${EPOCHS:-2}
OUTDIR=${OUTDIR:-$OUT/disk-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR/logs"
[ "$(detect_variant)" = ks ] || { echo "needs the ks testbed (research/use-variant.sh ks)"; exit 1; }
nodes=$(n_nodes)
echo "step,wal_log,sst,blob_files,other,total" > "$OUTDIR/disk.csv"
snapshot() {
  find "$WD"/dryrun-node-*[0-9]/ -type f -printf '%s %f\n' 2>/dev/null | awk -v step="$1" '
    { if ($2 ~ /^[0-9]+\.log$/) w += $1; else if ($2 ~ /\.sst$/) s += $1; else if ($2 ~ /\.blob$/) b += $1; else o += $1 }
    END { printf "%s,%d,%d,%d,%d,%d\n", step, w, s, b, o, w + s + b + o }' >> "$OUTDIR/disk.csv"
  tail -1 "$OUTDIR/disk.csv"
}
store_n() {  # store_n <label> <flags>
  for i in $(seq 1 "$COUNT"); do
    f="$OUTDIR/logs/$1-$i.bin"; head -c "$SIZE" /dev/urandom > "$f"
    # shellcheck disable=SC2086
    "$W" --config "$C" store "$f" --epochs "$EPOCHS" $2 > "$OUTDIR/logs/$1-$i.log" 2>&1 \
      && echo "stored $1 $i" || echo "store $1 $i FAILED"
    rm -f "$f"
  done
}
wait_active() {
  for _ in $(seq 1 90); do
    act=$(wal health --committee 2>/dev/null | grep -oE 'Active: [0-9]+' | grep -oE '[0-9]+')
    [ "${act:-0}" = "$nodes" ] && return; sleep 5
  done
}
restart_all() {
  echo "restarting all nodes..."
  for i in $(seq 0 $((nodes - 1))); do "$REPO/research/node.sh" stop "$i" > /dev/null; done
  for i in $(seq 0 $((nodes - 1))); do "$REPO/research/node.sh" start "$i" > /dev/null; done
  wait_active; sleep 10
}
restart_all; snapshot base
store_n pruned ""; sleep 5; snapshot pruned_unflushed
restart_all; snapshot pruned_flushed
store_n unpruned "--prune=false"; sleep 5; snapshot unpruned_unflushed
restart_all; snapshot unpruned_flushed
python3 -I - "$OUTDIR/disk.csv" "$COUNT" "$SIZE" <<'PY'
import csv, sys
rows = {r["step"]: {k: int(v) for k, v in r.items() if k != "step"} for r in csv.DictReader(open(sys.argv[1]))}
count, size = int(sys.argv[2]), int(sys.argv[3])
d = lambda a, b: rows[b]["total"] - rows[a]["total"]
print(f"\n{count} blobs x {size:,} B = {count * size:,} B unencoded per phase")
print(f"{'':28}{'before flush':>16}{'after flush':>16}")
print(f"{'pruned blobs (ks)':28}{d('base', 'pruned_unflushed'):>16,}{d('base', 'pruned_flushed'):>16,}")
print(f"{'unpruned blobs (--prune=false)':28}{d('pruned_flushed', 'unpruned_unflushed'):>16,}{d('pruned_flushed', 'unpruned_flushed'):>16,}")
PY
echo "CSV: $OUTDIR/disk.csv"
