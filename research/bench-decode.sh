#!/bin/bash
# Decode speed, offline (no testbed needed): Criterion micro-benchmark of decoding a blob from the
# minimum number of primary slivers (normal read) vs secondary slivers (read after KS pruning).
#   research/bench-decode.sh                    # 10 and 100 shards, blobs 1KiB 1MiB 32MiB
#   SHARDS="10 1000" SIZES="1MiB|32MiB" research/bench-decode.sh
#   CHECKS="default" OUTDIR=dir ...             # consistency checks: skip, default, strict (regex)
#
# Decoding is the same code in both variants (the fork didn't change it), so this runs only in the fork,
# whose bench file also has the secondary-sliver case (crates/walrus-core/benches/blob_encoding.rs).
# A primary decode needs n-2f slivers of k_s symbols, a secondary decode n-f slivers of k_p symbols.
# Consistency checks: skip = decode only; default = also verify against the metadata (primaries can
# skip re-encoding their systematic slivers); strict = re-encode the blob and compare the blob ID.
# Raw output: OUTDIR/decode-<shards>.log. CSV: OUTDIR/decode.csv. Criterion HTML: target/criterion/.
set -u
source "$(dirname "$0")/env.sh"
cd "$FORK_REPO"
SHARDS=${SHARDS:-"10 100"}; SIZES=${SIZES:-"1KiB|1MiB|32MiB"}; CHECKS=${CHECKS:-"skip|default|strict"}
OUTDIR=${OUTDIR:-$OUT/decode-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR"
FILTER="blob_decoding/decode_(secondary_)?and_verify_($CHECKS)/($SIZES)\$"
echo "shards: $SHARDS  filter: $FILTER"
echo "n_shards,axis,check,size,time_low,time_mid,time_high,unit,throughput_mid,throughput_unit" > "$OUTDIR/decode.csv"
for n in $SHARDS; do
  log="$OUTDIR/decode-$n.log"
  echo "### $n shards (log: $log)"
  WALRUS_BENCH_N_SHARDS=$n nice cargo bench -p walrus-core --bench blob_encoding -- "$FILTER" \
    --warm-up-time 1 --measurement-time 3 > "$log" 2>&1 || { echo "cargo bench failed, see $log"; continue; }
  python3 -I - "$log" "$n" >> "$OUTDIR/decode.csv" <<'PY'
import re, sys
text, n = open(sys.argv[1], errors="replace").read(), sys.argv[2]
# Criterion prints "blob_decoding/<name>/<size>" then "time:   [low mid high]" and "thrpt:  [...]".
pat = re.compile(r"^blob_decoding/decode_(secondary_)?and_verify_(\w+)/(\S+)\s*\n?\s*time:\s+\[(\S+) (\S+) (\S+) (\S+) (\S+) (\S+)\]"
                 r"(?:\s*\n\s*thrpt:\s+\[\S+ \S+ (\S+) (\S+) \S+ \S+\])?", re.M)
for m in pat.finditer(text):
    sec, check, size, lo, u1, mid, u2, hi, u3, thr, tu = m.groups()
    print(f"{n},{'secondary' if sec else 'primary'},{check},{size},{lo},{mid},{hi},{u2},{thr or ''},{tu or ''}")
PY
done
python3 -I - "$OUTDIR/decode.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
to_ms = {"ns": 1e-6, "µs": 1e-3, "us": 1e-3, "ms": 1, "s": 1000}
key = lambda r: (int(r["n_shards"]), r["check"], r["size"])
by = {}
for r in rows: by.setdefault(key(r), {})[r["axis"]] = float(r["time_mid"]) * to_ms.get(r["unit"], float("nan"))
print(f"{'shards':>6} {'check':>8} {'size':>6} {'primary ms':>11} {'secondary ms':>13} {'ratio':>6}")
for (n, c, s), v in sorted(by.items()):
    p, q = v.get("primary"), v.get("secondary")
    print(f"{n:>6} {c:>8} {s:>6} {p if p is not None else float('nan'):>11.3f} {q if q is not None else float('nan'):>13.3f} "
          f"{(q / p if p and q else float('nan')):>6.2f}")
PY
echo "CSV: $OUTDIR/decode.csv"
