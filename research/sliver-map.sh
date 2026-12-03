#!/bin/bash
# Show which node stores which sliver of a blob, by asking every node's REST API directly.
#   research/sliver-map.sh <BLOB_ID>
# Each node answers only for pairs whose shard it owns ("shard X is not assigned" otherwise).
set -u
source "$(dirname "$0")/env.sh"
B=${1:?usage: sliver-map.sh BLOB_ID}
n=$(wal info 2>/dev/null | grep -oE 'Number of shards: [0-9]+' | grep -oE '[0-9]+'); n=${n:-10}
wal health --committee 2>/dev/null | grep -E '^ +[0-9]+ +dryrun' | awk '{print $2, $4}' | while read -r name addr; do
  line="$name ($addr):"
  for p in $(seq 0 $((n - 1))); do
    pr=$(curl -sk --max-time 5 "https://$addr/v1/blobs/$B/slivers/$p/primary/status")
    sr=$(curl -sk --max-time 5 "https://$addr/v1/blobs/$B/slivers/$p/secondary/status")
    shard=$(echo "$pr" | grep -oE 'shard [0-9]+ is not assigned' | grep -oE '[0-9]+')
    [ -n "$shard" ] && continue
    ps=$(echo "$pr" | grep -oE '"data":"[a-zA-Z]+"' | cut -d'"' -f4); ss=$(echo "$sr" | grep -oE '"data":"[a-zA-Z]+"' | cut -d'"' -f4)
    line="$line  pair$p[P:${ps:-?} S:${ss:-?}]"
  done
  echo "$line"
done
