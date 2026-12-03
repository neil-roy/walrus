#!/bin/bash
# Failure drill on the running testbed.
#   research/failure-drill.sh [NODE]          # default node 3 (2 of 10 shards)
#   BELOW_QUORUM=1 research/failure-drill.sh  # then stop more nodes until fewer than n-f shards remain
#                                             # (4x10: node 2 too -> 6/10 < 7): store cannot certify; read still works
# Always restarts the stopped node(s) at the end, keeping their storage, and checks recovery.
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
N=${1:-3}
TS=$(date +%Y%m%d-%H%M%S); D="$OUT/drill-$TS"; mkdir -p "$D"
say() { echo; echo "### $*"; }
store() {  # store <file> <label> [timeout]
  local t0; t0=$(date +%s%N)
  timeout "${3:-120}" "$W" --config "$C" store "$1" --epochs 2 > "$D/$2.store.log" 2>&1; local rc=$?
  echo "store rc=$rc wall=$(( ($(date +%s%N)-t0)/1000000 ))ms"
  nocolor < "$D/$2.store.log" | grep -E 'Blob ID:|obtained .* certificate|finished storing blobs|Cost' | sed -E 's/^.*(walrus_sdk|walrus_service)[a-z_:]*: //'
  nocolor < "$D/$2.store.log" | grep -cE ' WARN ' | sed 's/^/client WARN lines: /'
}
readback() {  # readback <blob_id> <orig_file>
  local t0; t0=$(date +%s%N)
  "$W" --config "$C" read "$1" --out "$2.out" > /dev/null 2>&1; local rc=$?
  echo "read rc=$rc wall=$(( ($(date +%s%N)-t0)/1000000 ))ms $(cmp -s "$2" "$2.out" && echo ROUNDTRIP_OK || echo ROUNDTRIP_FAILED)"
}

say "0. baseline health"; "$REPO/research/health.sh" | sed -n '/== walrus/,$p'

say "1. stop dryrun-node-$N"; "$REPO/research/node.sh" stop "$N"
wal health --committee 2>/dev/null | grep -E '^ +[0-9]+ +dryrun|Owned shards: [0-9]+$' | sed 's/0x[0-9a-f]\{64\}//'

say "2. store + read with node $N down"
head -c 1048576 /dev/urandom > "$D/a.bin"; store "$D/a.bin" a
A=$(nocolor < "$D/a.store.log" | grep -oE 'Blob ID: \S+' | cut -d' ' -f3)
[ -n "$A" ] && readback "$A" "$D/a.bin"

EXTRA=()
if [ "${BELOW_QUORUM:-0}" = 1 ]; then
  # shards per node from the committee table ("Ready / Owned" column); f = floor((n-1)/3)
  mapfile -t rows < <(wal health --committee 2>/dev/null | grep -E '^ +[0-9]+ +dryrun-node-' | sed 's/0x[0-9a-f]\{64\}//' \
    | awk '{for(i=1;i<=NF;i++) if($i=="/"){print $2, $(i+1); break} }')
  total=$(wal info 2>/dev/null | grep -oE 'Number of shards: [0-9]+' | grep -oE '[0-9]+')
  need=$(( total - (total - 1) / 3 ))
  up=$(( total ))
  for r in "${rows[@]}"; do [ "${r%% *}" = "dryrun-node-$N" ] && up=$(( up - ${r##* } )); done
  for r in $(printf '%s\n' "${rows[@]}" | sort -t- -k3 -nr | tr ' ' ':'); do
    [ "$up" -lt "$need" ] && break
    name=${r%%:*}; sh=${r##*:}; m=${name#dryrun-node-}
    [ "$m" = "$N" ] && continue
    EXTRA+=( "$m" ); up=$(( up - sh ))
  done
  say "3. also stop node(s) ${EXTRA[*]} -> $up of $total shards up, below n-f = $need"
  "$REPO/research/node.sh" stop "${EXTRA[@]}"
  head -c 1048576 /dev/urandom > "$D/b.bin"
  echo "(store is expected to hang in retries; giving it 90s)"; store "$D/b.bin" b 90
  [ -n "$A" ] && { echo "read of the blob certified earlier, with only $up/$total shards up:"; readback "$A" "$D/a.bin"; }
  say "3b. restart node(s) ${EXTRA[*]}"; "$REPO/research/node.sh" start "${EXTRA[@]}"
fi

say "4. restart dryrun-node-$N (storage kept)"; "$REPO/research/node.sh" start "$N"
for _ in $(seq 1 24); do
  [ "$(wal health --committee 2>/dev/null | grep -oE 'Active: [0-9]+' | grep -oE '[0-9]+')" = "$(n_nodes)" ] && break; sleep 5
done
wal health --committee 2>/dev/null | grep -E 'Active: [0-9]+'
if [ "${BELOW_QUORUM:-0}" = 1 ]; then
  say "4b. retry the failed store: the Sui registration is reused (0 FROST)"; store "$D/b.bin" b-retry
fi
if [ -n "$A" ]; then
  say "5. did node $N recover the slivers of blob $A that it missed? (give it ~20s)"
  sleep 20; "$REPO/research/sliver-map.sh" "$A" | grep "dryrun-node-$N "
fi
echo; echo "logs: $D"
