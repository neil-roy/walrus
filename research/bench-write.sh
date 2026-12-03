#!/bin/bash
# Write path, pruning and read timings on the running testbed.
#   research/bench-write.sh                     # sizes 1k 64k 1m max, 3 runs each
#   RUNS=5 research/bench-write.sh 1k 1m 10m    # custom sizes (bytes or k/m/g suffixes, or `max`)
#   EPOCHS=2 VARIANT=ks OUTDIR=dir ...          # storage epochs, variant label, output folder
#
# Per run: store a fresh random blob, then read it back and compare. Columns (milliseconds):
#   status_ms        checking the blob's status on chain
#   register_ms      registering the blob on Sui
#   upload_cert_ms   uploading slivers until n-f shards confirmed (the certificate)
#   certify_ms       certifying the blob on Sui
#   to_certified_ms  from the start of `store` until the certify transaction finished = time to
#                    confirmation (the blob is officially stored)
#   store_total_ms   the client's own "finished storing blobs" time (includes the tail uploads)
#   prune_ms         ks only: automatic pruning after the store (all-n confirmations + prune requests)
#   to_pruned_ms     ks only: from the start of `store` until every node answered the prune request
#   pruned_nodes     ks only: nodes that deleted their primaries / nodes asked; prune_shards: confirmed/n
#   read_wall_ms     wall time of `walrus read`; read_fallback=1 if it had to retry with secondaries
# Raw logs: OUTDIR/logs/. CSV: OUTDIR/write.csv.
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
RUNS=${RUNS:-3}; EPOCHS=${EPOCHS:-2}
VARIANT=$(detect_variant)
OUTDIR=${OUTDIR:-$OUT/write-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR/logs"
CSV="$OUTDIR/write.csv"
[ $# -gt 0 ] || set -- 1k 64k 1m max
n=$(n_shards); [ -n "$n" ] || { echo "testbed not reachable"; exit 1; }
flags=$(store_flags "$VARIANT")
echo "variant=$VARIANT n_shards=$n runs=$RUNS sizes=$* store flags='${flags}'"

echo "variant,n_shards,size_bytes,run,encoded_bytes,blob_id,store_wall_ms,status_ms,register_ms,upload_cert_ms,certify_ms,to_certified_ms,store_total_ms,prune_ms,to_pruned_ms,prune_shards,pruned_nodes,read_wall_ms,read_fallback,roundtrip" > "$CSV"

# Prints the stage columns, from status_ms to read_fallback, from a store log and a read log.
parse_logs() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys
from datetime import datetime
strip = lambda t: re.sub(r"\x1b\[[0-9;]*m", "", t)
store, read = strip(open(sys.argv[1], errors="replace").read()), strip(open(sys.argv[2], errors="replace").read())
def ms(s):
    m = re.match(r"([\d.]+)(ns|µs|us|ms|s)$", s)
    if not m: return ""
    return "%.1f" % (float(m.group(1)) * {"ns": 1e-6, "µs": 1e-3, "us": 1e-3, "ms": 1, "s": 1000}[m.group(2)])
def dur(pat):
    m = re.search(pat + r".*?(?:duration|elapsed)=(\S+)", store)
    return ms(m.group(1)) if m else ""
def ts(line):
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+)Z", line)
    return datetime.fromisoformat(m.group(1)[:26]) if m else None
lines = [l for l in store.splitlines() if ts(l)]
t0 = ts(lines[0]) if lines else None
def since_start(pat):
    for l in lines:
        if re.search(pat, l): return "%.1f" % ((ts(l) - t0).total_seconds() * 1000)
    return ""
prune = re.search(r"finished pruning primary slivers after store.*?duration=(\S+).*?confirmed_shards=(\d+) n_shards=(\d+) n_nodes_pruned=(\d+)", store)
asked = re.search(r"sent the full-dissemination certificate to all nodes.*?n_nodes=(\d+)", store)
print(",".join([
    dur("retrieved blob statuses"),
    dur("finished registering blobs"),
    dur(r"obtained \d+ blob certificate"),
    dur("finished certifying and extending blobs on Sui"),
    since_start("finished certifying and extending blobs on Sui"),
    dur(r"finished storing blobs \(\d+/\d+\)"),
    ms(prune.group(1)) if prune else "",
    since_start("finished pruning primary slivers after store"),
    f"{prune.group(2)}/{prune.group(3)}" if prune else "",
    f"{prune.group(4)}/{asked.group(1) if asked else '?'}" if prune else "",
]))
PY
}

for s in "$@"; do
  sz=$(parse_size "$s"); [ -n "$sz" ] || { echo "bad size '$s'"; continue; }
  f="$OUTDIR/logs/blob-$sz.bin"
  head -c "$sz" /dev/urandom > "$f"
  enc=$(wal store "$f" --epochs 1 --dry-run --json 2>/dev/null \
    | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["encodedSize"])' 2>/dev/null)
  if [ -z "$enc" ]; then echo "$sz B: too large for this committee"; continue; fi
  for run in $(seq 1 "$RUNS"); do
    head -c "$sz" /dev/urandom > "$f"   # new content every run: always a new blob
    sl="$OUTDIR/logs/store-$sz-$run.log"; rl="$OUTDIR/logs/read-$sz-$run.log"
    t0=$(now_ms)
    # shellcheck disable=SC2086
    RUST_LOG=info "$W" --config "$C" store "$f" --epochs "$EPOCHS" $flags > "$sl" 2>&1
    t1=$(now_ms)
    bid=$(nocolor < "$sl" | grep -oE 'Blob ID: \S+' | head -1 | cut -d' ' -f3)
    if [ -z "$bid" ]; then
      echo "$sz B run $run: store FAILED (see $sl)"
      echo "$VARIANT,$n,$sz,$run,$enc,store_failed,$((t1 - t0)),,,,,,,,,,,,,FAILED" >> "$CSV"; continue
    fi
    t2=$(now_ms)
    RUST_LOG=info "$W" --config "$C" read "$bid" --out "$f.out" > "$rl" 2>&1
    t3=$(now_ms)
    cmp -s "$f" "$f.out" && rt=OK || rt=MISMATCH
    fb=$(grep -c 'retrying the read with secondary slivers' "$rl")
    stages=$(parse_logs "$sl" "$rl")
    echo "$VARIANT,$n,$sz,$run,$enc,$bid,$((t1 - t0)),$stages,$((t3 - t2)),$fb,$rt" >> "$CSV"
    echo "$sz B run $run: store=$((t1 - t0))ms read=$((t3 - t2))ms fallback=$fb roundtrip=$rt  [$stages]"
  done
done
echo "CSV: $CSV"
