#!/bin/bash
# Baseline store/read benchmark against the running testbed.
#   research/bench.sh                      # default sizes, 3 runs each
#   RUNS=5 research/bench.sh 1k 1m 10m      # custom sizes (bytes, or k/m/g suffixes) and run count
#   EPOCHS=2 ...                           # storage epochs per stored blob (default 2)
# Writes research/out/bench-<timestamp>.csv (one row per run) and prints a summary.
# Default sizes: 1 KiB, 64 KiB, 1 MiB, 10 MiB and the committee's max blob size (if <= 64 MiB).
# Sizes above the max (1,834,952 B at 10 shards) are reported as "too large".
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
RUNS=${RUNS:-3}
EPOCHS=${EPOCHS:-2}
SIZES=()
for a in "$@"; do   # accept 1048576, 1k, 64KiB, 10mb, [10M] ... (binary units: 1k = 1024)
  v=$(echo "$a" | tr -d '[]' | tr '[:lower:]' '[:upper:]' | sed -E 's/I?B$//')
  n=$(numfmt --from=iec "$v" 2>/dev/null) || { echo "bad size '$a' (use bytes or e.g. 1k, 64k, 10m)"; exit 1; }
  SIZES+=("$n")
done
if [ ${#SIZES[@]} -eq 0 ]; then
  max=$(wal info 2>/dev/null | grep -oE 'Maximum blob size: .*\(([0-9,]+) B\)' | grep -oE '\([0-9,]+' | tr -d '(,')
  SIZES=(1024 65536 1048576 10485760)
  [ -n "$max" ] && [ "$max" -le 67108864 ] && [ "$max" -ne 10485760 ] && SIZES+=("$max")
fi
TS=$(date +%Y%m%d-%H%M%S)
CSV="$OUT/bench-$TS.csv"
LOGDIR="$OUT/bench-$TS"; mkdir -p "$LOGDIR"

echo "size_bytes,run,encoded_bytes,expansion,blob_id,store_wall_ms,read_wall_ms,status_ms,register_ms,upload_cert_ms,certify_ms,store_total_ms,read_internal_ms,roundtrip" > "$CSV"

# Converts the client's Debug-formatted durations (e.g. 3.70s, 681.3ms, 20.5µs) to ms.
parse_stages() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys
store, read = open(sys.argv[1], errors="replace").read(), open(sys.argv[2], errors="replace").read()
def ms(s):
    m = re.match(r"([\d.]+)(ns|µs|us|ms|s)$", s)
    if not m: return ""
    v, u = float(m.group(1)), m.group(2)
    return "%.2f" % (v * {"ns": 1e-6, "µs": 1e-3, "us": 1e-3, "ms": 1, "s": 1000}[u])
def grab(text, pat):
    m = re.search(pat + r".*?(?:duration|elapsed)=(\S+)", text)
    return ms(m.group(1)) if m else ""
print(",".join([
    grab(store, "retrieved blob statuses"),
    grab(store, "finished registering blobs"),
    grab(store, r"obtained \d+ blob certificate"),
    grab(store, "finished certifying and extending blobs on Sui"),
    grab(store, r"finished storing blobs \(1/1\)"),
    grab(read, "finished reading blob"),
]))
PY
}

for sz in "${SIZES[@]}"; do
  f="$LOGDIR/blob-$sz.bin"
  head -c "$sz" /dev/urandom > "$f"
  dry=$(wal store "$f" --epochs 1 --dry-run --json 2>/dev/null)
  enc=$(echo "$dry" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["encodedSize"])' 2>/dev/null)
  if [ -z "$enc" ]; then
    echo "$sz B: too large to encode with this committee (dry-run failed)"
    echo "$sz,0,,,too_large,,,,,,,,," >> "$CSV"
    continue
  fi
  exp=$(python3 -I -c "print('%.3f' % ($enc/$sz))")
  for run in $(seq 1 "$RUNS"); do
    # fresh random content each run so every store is a new blob (no registration reuse)
    head -c "$sz" /dev/urandom > "$f"
    sl="$LOGDIR/store-$sz-$run.log"; rl="$LOGDIR/read-$sz-$run.log"
    t0=$(date +%s%N)
    RUST_LOG=info "$W" --config "$C" store "$f" --epochs "$EPOCHS" > "$sl" 2>&1
    t1=$(date +%s%N)
    bid=$(nocolor < "$sl" | grep -oE 'Blob ID: \S+' | head -1 | cut -d' ' -f3)
    if [ -z "$bid" ]; then echo "$sz run $run: store FAILED (see $sl)"; echo "$sz,$run,$enc,$exp,store_failed,,,,,,,,," >> "$CSV"; continue; fi
    t2=$(date +%s%N)
    RUST_LOG=info "$W" --config "$C" read "$bid" --out "$f.out" > "$rl" 2>&1
    t3=$(date +%s%N)
    cmp -s "$f" "$f.out" && rt=OK || rt=MISMATCH
    stages=$(parse_stages <(nocolor < "$sl") <(nocolor < "$rl"))
    sw=$(( (t1 - t0) / 1000000 )); rw=$(( (t3 - t2) / 1000000 ))
    echo "$sz,$run,$enc,$exp,$bid,$sw,$rw,$stages,$rt" >> "$CSV"
    echo "$sz B run $run: encoded=$enc (${exp}x) store=${sw}ms read=${rw}ms roundtrip=$rt"
  done
done

echo; echo "CSV: $CSV"
python3 -I - "$CSV" <<'PY'
import csv, statistics, sys
rows = [r for r in csv.DictReader(open(sys.argv[1])) if r["roundtrip"] in ("OK", "MISMATCH")]
by = {}
for r in rows: by.setdefault(int(r["size_bytes"]), []).append(r)
cols = ["store_wall_ms", "read_wall_ms", "register_ms", "upload_cert_ms", "certify_ms", "read_internal_ms"]
print("%-9s %-10s %-6s" % ("size", "encoded", "x") + "".join("%16s" % c.replace("_ms", "") for c in cols) + "  (median ms, n)")
for sz, rs in sorted(by.items()):
    med = lambda c: statistics.median(float(r[c]) for r in rs if r[c])
    print("%-9d %-10s %-6s" % (sz, rs[0]["encoded_bytes"], rs[0]["expansion"])
          + "".join("%16.1f" % med(c) for c in cols) + "  n=%d %s" % (len(rs), "ALL_OK" if all(r["roundtrip"] == "OK" for r in rs) else "MISMATCH!"))
PY
