#!/bin/bash
# Store one blob with debug logging and print an annotated timeline of the RS2 write path.
#   research/write-path.sh [SIZE_BYTES]           # default 1 MiB
# For node-side lines too, (re)start the nodes with debug logging first:
#   research/stop-all.sh && RUST_LOG='info,walrus_service::node=debug' research/testbed-up.sh -e
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
SZ=${1:-1048576}
TS=$(date +%Y%m%d-%H%M%S)
f="$OUT/wp-$TS.bin"; log="$OUT/wp-$TS.store.log"
head -c "$SZ" /dev/urandom > "$f"
RUST_LOG=walrus_sdk=debug,walrus_core::encoding=debug,info "$W" --config "$C" store "$f" --epochs 2 2>&1 | nocolor > "$log"
grep -E '^(Success|Error)|Blob ID:|Encoded size' "$log"
sleep 2   # let the nodes log the BlobCertified event
python3 -I "$REPO/research/annotate_write_path.py" "$log" "$WD"/dryrun-node-*.log
echo; echo "raw client log: $log"
B=$(grep -oE 'Blob ID: \S+' "$log" | cut -d' ' -f3)
[ -n "$B" ] && echo "sliver placement:  research/sliver-map.sh $B"
