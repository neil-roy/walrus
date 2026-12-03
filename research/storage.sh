#!/bin/bash
# Per-node storage accounting for the running testbed. Writes a CSV per run to research/out/.
#
#   research/storage.sh                    # node snapshot: shards, disk usage, bytes received/served
#   research/storage.sh BLOB_ID [BLOB_ID]  # exact bytes each node holds for these blobs
#   SIZE=1048576 research/storage.sh BLOB_ID   # also print expansion vs the unencoded size
#
# Snapshot columns (counters come from each node's Prometheus endpoint and reset when the node restarts):
#   shards        shards the node owns (one shard-N/primary-slivers column family each)
#   disk_bytes    du of working_dir/dryrun-node-N/ (RocksDB: WAL + SST + logs; includes events/metadata,
#                 and writes sit in the WAL/memtables until RocksDB flushes, so it is coarse)
#   put_sliver    number and total body bytes of sliver PUTs accepted (HTTP 201) = uploads from clients
#   put_meta      same for metadata PUTs
#   served        response bytes for sliver GETs + recovery-symbol GETs (reads and peer recovery)
# Blob mode GETs every primary/secondary sliver and the metadata from every node; bytes are as served
# (BCS-encoded: about 6-7 bytes of framing per sliver on top of the raw sliver length).
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
TS=$(date +%Y%m%d-%H%M%S)
TMP=$(mktemp -d "$OUT/.storage-XXXXXX")
trap 'rm -rf "$TMP"' EXIT

cfgs=( $(ls "$WD"/dryrun-node-*[0-9].yaml 2>/dev/null | sort -V) )
[ ${#cfgs[@]} -gt 0 ] || { echo "no node configs in $WD"; exit 1; }
yaml() { grep -E "^$2:" "$1" | awk '{print $2}'; }

metric_sum() {  # metric_sum <metrics file> <metric name> <route regex> <method> [status]
  grep -E "^$2\{" "$1" | grep -E "http_request_method=\"$4\"" | grep -E "http_route=\"$3\"" \
    | { [ -n "${5:-}" ] && grep -E "http_response_status_code=\"$5\"" || cat; } \
    | awk '{s += $NF} END {printf "%d", s}'
}

if [ $# -eq 0 ]; then
  CSV="$OUT/storage-$TS.csv"
  echo "node,shards,disk_bytes,put_sliver_n,put_sliver_bytes,put_meta_n,put_meta_bytes,served_bytes" > "$CSV"
  for cfg in "${cfgs[@]}"; do
    name=$(basename "$cfg" .yaml)
    m="$TMP/$name.metrics"
    curl -s --max-time 5 "http://$(yaml "$cfg" metrics_address)/metrics" > "$m"
    if [ ! -s "$m" ]; then echo "$name,down,,,,,," >> "$CSV"; continue; fi
    shards=$(grep -oE 'cf_name="shard-[0-9]+/primary-slivers"' "$m" | sort -u | wc -l)
    disk=$(du -sb "$WD/$name" 2>/dev/null | cut -f1)
    sl='/v1/blobs/\{blob_id\}/slivers/\{sliver_pair_index\}/\{sliver_type\}'
    md='/v1/blobs/\{blob_id\}/metadata'
    psn=$(metric_sum "$m" http_server_request_body_size_bytes_count "$sl" PUT 201)
    psb=$(metric_sum "$m" http_server_request_body_size_bytes_sum "$sl" PUT 201)
    pmn=$(metric_sum "$m" http_server_request_body_size_bytes_count "$md" PUT 201)
    pmb=$(metric_sum "$m" http_server_request_body_size_bytes_sum "$md" PUT 201)
    srv=$(( $(metric_sum "$m" http_server_response_body_size_bytes_sum "$sl" GET 200) \
          + $(metric_sum "$m" http_server_response_body_size_bytes_sum '/v1/blobs/\{blob_id\}/recoverySymbols' GET 200) ))
    echo "$name,$shards,$disk,$psn,$psb,$pmn,$pmb,$srv" >> "$CSV"
  done
else
  CSV="$OUT/storage-blobs-$TS.csv"
  n=$(wal info 2>/dev/null | grep -oE 'Number of shards: [0-9]+' | grep -oE '[0-9]+')
  [ -n "$n" ] || { echo "cannot read the shard count (is the testbed up?)"; exit 1; }
  echo "node,blobs,pairs,primary_bytes,secondary_bytes,metadata_bytes,total_bytes" > "$CSV"
  for cfg in "${cfgs[@]}"; do
    (
      name=$(basename "$cfg" .yaml); addr=$(yaml "$cfg" rest_api_address)
      pairs=0; pb=0; sb=0; mb=0
      for B in "$@"; do
        r=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code} %{size_download}' "https://$addr/v1/blobs/$B/metadata")
        [ "${r%% *}" = 200 ] && mb=$(( mb + ${r##* } ))
        for p in $(seq 0 $((n - 1))); do
          # 400 = shard not owned by this node, or (KS pruning) the primary sliver was pruned, so the
          # secondary is checked independently of the primary.
          rp=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code} %{size_download}' "https://$addr/v1/blobs/$B/slivers/$p/primary")
          rs=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code} %{size_download}' "https://$addr/v1/blobs/$B/slivers/$p/secondary")
          [ "${rp%% *}" = 200 ] || [ "${rs%% *}" = 200 ] || continue
          pairs=$(( pairs + 1 ))
          [ "${rp%% *}" = 200 ] && pb=$(( pb + ${rp##* } ))
          [ "${rs%% *}" = 200 ] && sb=$(( sb + ${rs##* } ))
        done
      done
      echo "$name,$#,$pairs,$pb,$sb,$mb,$(( pb + sb + mb ))" > "$TMP/$name.row"
    ) &
  done
  wait
  cat $(ls "$TMP"/*.row | sort -V) >> "$CSV"
fi

python3 -I - "$CSV" "${SIZE:-}" "$#" <<'PY'
import csv, sys
path, size, nblobs = sys.argv[1], sys.argv[2], int(sys.argv[3])
rows = list(csv.DictReader(open(path)))
cols = list(rows[0].keys())
num = lambda v: int(v) if v.isdigit() else None
tot = {c: sum(num(r[c]) or 0 for r in rows) for c in cols[1:]}
w = [max(len(c), 12) for c in cols]
print("  ".join(c.rjust(x) for c, x in zip(cols, w)))
for r in rows + [dict(tot, node="TOTAL", **({"blobs": rows[0].get("blobs", "")} if "blobs" in cols else {}))]:
    print("  ".join((f"{num(str(r[c])):,}" if num(str(r[c])) is not None else str(r[c])).rjust(x) for c, x in zip(cols, w)))
if "total_bytes" in cols and size:
    unenc = int(size) * nblobs
    print(f"\nstored / unencoded = {tot['total_bytes']:,} / {unenc:,} = {tot['total_bytes'] / unenc:.3f}x")
print(f"\nCSV: {path}")
PY
