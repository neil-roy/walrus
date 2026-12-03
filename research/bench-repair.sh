#!/bin/bash
# Sliver recovery on the running testbed: how fast (and whether) a node gets back slivers it lost.
#   research/bench-repair.sh                    # MODE=wipe, the highest-numbered node, 1 MiB blobs
#   MODE=missed NODE=2 SIZE=64k TIMEOUT=300 VARIANT=ks OUTDIR=dir research/bench-repair.sh
#
# Blobs: upstream / ks-off store one blob ("normal"). ks stores two: "pruned" (automatic pruning) and
# "unpruned" (--prune=false), so both cases are measured on the same testbed.
# MODE=wipe    store the blobs with every node up, then stop NODE and restart it with an empty database
#              (CLEANUP=1). The node has to re-sync and recover every sliver it owned.
#              RISK: the localnet prunes old checkpoints; if the wiped node cannot catch up on events, it
#              recovers nothing and the run ends at TIMEOUT (shown as an empty recovery time).
# MODE=missed  stop NODE first, store the blobs while it is down (it misses its slivers; for ks the blob
#              can't be pruned because not all n shards confirm), restart it with its data kept.
# Then every 2 s, ask NODE for the status of the primary and secondary sliver of each pair it owns.
# A pruned blob can't be fully repaired: recovering a secondary sliver needs the other nodes' primaries,
# which they deleted. Expect its secondaries to stay missing.
# CSVs: OUTDIR/repair.csv (one row per blob), OUTDIR/repair-timeline.csv (every poll).
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
MODE=${MODE:-wipe}; SIZE=$(parse_size "${SIZE:-1m}"); TIMEOUT=${TIMEOUT:-300}; EPOCHS=${EPOCHS:-2}
VARIANT=$(detect_variant)
OUTDIR=${OUTDIR:-$OUT/repair-$(date +%Y%m%d-%H%M%S)}; mkdir -p "$OUTDIR/logs"
case "$MODE" in wipe|missed) ;; *) echo "MODE must be wipe or missed"; exit 1 ;; esac
n=$(n_shards); [ -n "$n" ] || { echo "testbed not reachable"; exit 1; }
mapfile -t members < <(committee)
last=${members[$((${#members[@]} - 1))]}
NODE=${NODE:-${last%% *}}
addr=""; for m in "${members[@]}"; do read -r num _ a _ <<< "$m"; [ "$num" = "$NODE" ] && addr=$a; done
[ -n "$addr" ] || { echo "dryrun-node-$NODE is not in the committee"; exit 1; }
echo "variant=$VARIANT mode=$MODE node=dryrun-node-$NODE ($addr) n=$n size=$SIZE timeout=${TIMEOUT}s"

status_of() {  # status_of <blob> <pair> <primary|secondary>: stored / nonexistent / notowned / down
  local r; r=$(curl -sk --max-time 5 "https://$addr/v1/blobs/$1/slivers/$2/$3/status")
  if [ -z "$r" ]; then echo down
  elif echo "$r" | grep -q 'is not assigned'; then echo notowned
  else echo "$r" | grep -oE '"data":"[a-zA-Z]+"' | cut -d'"' -f4 | tr '[:upper:]' '[:lower:]' | grep . || echo other
  fi
}
# Pairs NODE owns for a blob (status 'notowned' for the others). Needs NODE up.
owned_pairs() { for p in $(seq 0 $((n - 1))); do [ "$(status_of "$1" "$p" primary)" != notowned ] && echo "$p"; done; }

store_labeled() {  # store_labeled <label> <extra flags>; appends "label blob_id prune_info" to $OUTDIR/blobs
  local f="$OUTDIR/logs/$1.bin" log="$OUTDIR/logs/store-$1.log"
  head -c "$SIZE" /dev/urandom > "$f"
  # shellcheck disable=SC2086
  RUST_LOG=info timeout 180 "$W" --config "$C" store "$f" --epochs "$EPOCHS" $2 > "$log" 2>&1
  local b; b=$(nocolor < "$log" | grep -oE 'Blob ID: \S+' | head -1 | cut -d' ' -f3)
  local pr; pr=$(nocolor < "$log" | grep -oE 'confirmed_shards=[0-9]+ n_shards=[0-9]+ n_nodes_pruned=[0-9]+' | head -1 | tr ' ' ';')
  [ -n "$b" ] && echo "$1 $b ${pr:--}" >> "$OUTDIR/blobs" && echo "stored $1: $b (${pr:-not pruned})" \
    || echo "store of $1 FAILED: $log"
}
store_all() {
  : > "$OUTDIR/blobs"
  if [ "$VARIANT" = ks ]; then store_labeled pruned ""; store_labeled unpruned "--prune=false"
  else store_labeled normal "$(store_flags "$VARIANT")"; fi
}

# Pairs NODE owns for each blob (the pair -> shard mapping depends on the blob ID).
declare -A pairs
find_pairs() { while read -r label b _; do pairs[$label]=$(owned_pairs "$b" | tr '\n' ' '); done < "$OUTDIR/blobs"; }
wait_up() { for _ in $(seq 1 60); do [ "$(status_of "$1" 0 primary)" != down ] && return; sleep 2; done; }

if [ "$MODE" = wipe ]; then
  store_all
  [ -s "$OUTDIR/blobs" ] || { echo "no blob stored"; exit 1; }
  sleep 5   # let the nodes finish persisting
  find_pairs
  "$REPO/research/node.sh" stop "$NODE" > /dev/null
  CLEANUP=1 "$REPO/research/node.sh" start "$NODE" > /dev/null
  echo "dryrun-node-$NODE restarted with an empty database"
else
  "$REPO/research/node.sh" stop "$NODE" > /dev/null
  echo "dryrun-node-$NODE stopped"
  store_all
  [ -s "$OUTDIR/blobs" ] || { echo "no blob stored"; exit 1; }
  "$REPO/research/node.sh" start "$NODE" > /dev/null
  echo "dryrun-node-$NODE restarted with its data"
  read -r _ b0 _ < "$OUTDIR/blobs"; wait_up "$b0"
  find_pairs
fi
for l in "${!pairs[@]}"; do echo "  $l: node owns pairs ${pairs[$l]}"; done

echo "t_s,label,blob_id,primary_stored,secondary_stored,pairs" > "$OUTDIR/repair-timeline.csv"
declare -A p_done s_done last_p last_s
t0=$(now_ms)
while :; do
  t=$(( ($(now_ms) - t0) / 1000 )); all=1
  while read -r label b _; do
    ps=0; ss=0; np=$(wc -w <<< "${pairs[$label]}")
    for p in ${pairs[$label]}; do
      [ "$(status_of "$b" "$p" primary)" = stored ] && ps=$((ps + 1))
      [ "$(status_of "$b" "$p" secondary)" = stored ] && ss=$((ss + 1))
    done
    last_p[$label]=$ps; last_s[$label]=$ss
    echo "$t,$label,$b,$ps,$ss,$np" >> "$OUTDIR/repair-timeline.csv"
    [ "$ps" = "$np" ] && [ -z "${p_done[$label]:-}" ] && p_done[$label]=$t
    [ "$ss" = "$np" ] && [ -z "${s_done[$label]:-}" ] && s_done[$label]=$t
    { [ -z "${p_done[$label]:-}" ] || [ -z "${s_done[$label]:-}" ]; } && all=0
  done < "$OUTDIR/blobs"
  printf '\r%4ss: ' "$t"; for l in "${!last_p[@]}"; do n_l=$(wc -w <<< "${pairs[$l]}"); printf '%s P %s/%s S %s/%s   ' "$l" "${last_p[$l]}" "$n_l" "${last_s[$l]}" "$n_l"; done
  [ $all = 1 ] && break
  [ "$t" -ge "$TIMEOUT" ] && { echo; echo "timeout after ${TIMEOUT}s"; break; }
  sleep 2
done
echo

echo "variant,mode,node,label,blob_id,prune_at_store,pairs,primary_recovered_s,secondary_recovered_s,final_primary,final_secondary" > "$OUTDIR/repair.csv"
while read -r label b pr; do
  echo "$VARIANT,$MODE,$NODE,$label,$b,$pr,$(wc -w <<< "${pairs[$label]}"),${p_done[$label]:-},${s_done[$label]:-},${last_p[$label]},${last_s[$label]}" >> "$OUTDIR/repair.csv"
done < "$OUTDIR/blobs"
column -s, -t < "$OUTDIR/repair.csv"
echo "CSVs in $OUTDIR"
