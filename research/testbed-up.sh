#!/bin/bash
# Start the Walrus local testbed against an already-running local Sui chain.
#   research/testbed-up.sh                  # fresh deploy, 4 nodes / 10 shards: new contracts + configs, wipes node DBs
#   research/testbed-up.sh -c 10 -s 100     # fresh deploy with 10 nodes / 100 shards (any -c <= -s)
#   research/testbed-up.sh -d 10m           # shorter Walrus epochs (default 1h)
#   research/testbed-up.sh -e               # reuse working_dir/ configs and node DBs (same Sui chain!)
#   RUST_LOG='info,walrus_service::node=debug' research/testbed-up.sh -e
# Wraps scripts/local-testbed.sh -n localnet (unmodified) and works around its bug where
# `set -e` + `((node_count++))` aborts the script right after starting node 0.
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"
EXISTING=0; extra=()
while getopts "ec:s:d:" o; do
  case $o in
    e) EXISTING=1 ;;
    c|s|d) extra+=( "-$o" "$OPTARG" ) ;;
    *) echo "usage: $0 [-e] [-c nodes] [-s shards] [-d epoch_duration]"; exit 1 ;;
  esac
done
[ $EXISTING = 1 ] && [ ${#extra[@]} -gt 0 ] && { echo "-c/-s/-d only apply to a fresh deploy (they are fixed in the existing config)"; exit 1; }
LOG_LEVEL="${RUST_LOG:-info}"
TB_LOG="$OUT/testbed-$(date +%Y%m%d-%H%M%S).log"

curl -sf --max-time 3 -o /dev/null http://127.0.0.1:9000/health || { echo "Sui RPC on :9000 is not up; run research/sui-up.sh first"; exit 1; }

if [ $EXISTING = 0 ]; then
  # The localnet fullnode prunes aggressively (keeps only ~40 checkpoints). On a chain that has been up
  # for more than a few Sui epochs, the deploy transaction is pruned before the new nodes read their
  # event stream from the start, and they die with "Transaction ... not found". Fresh deploy => fresh chain.
  low=$(curl -s -i --max-time 5 http://127.0.0.1:9000/health | tr -d '\r' | awk -F': ' 'tolower($1)=="x-sui-lowest-available-checkpoint"{print $2}')
  if [ "${low:-0}" -gt 0 ] && [ "${FORCE:-0}" != 1 ]; then
    echo "Sui chain already pruned (lowest available checkpoint $low): a fresh deploy will fail."
    echo "Use research/reset-fresh.sh ${extra[*]} (new chain + deploy), or FORCE=1 to try anyway."; exit 1
  fi
  # local-testbed.sh deletes working_dir/dryrun-node-*.log on a fresh deploy: keep a copy.
  if ls "$WD"/dryrun-node-*.log >/dev/null 2>&1; then
    keep="$OUT/old-node-logs-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$keep"; cp "$WD"/dryrun-node-*.log "$keep"/ && echo "old node logs copied to $keep"
  fi
fi

args=( -n localnet -l "$LOG_LEVEL" "${extra[@]}" ); [ $EXISTING = 1 ] && args+=( -e )
# Stop running nodes gracefully first (local-testbed.sh would SIGHUP them), and so that the
# wait below cannot mistake an old dryrun-node-0 for the new one.
for s in $(tmux ls -F '#S' 2>/dev/null | grep -E '^dryrun-node-[0-9]+$'); do "$REPO/research/node.sh" stop "${s#dryrun-node-}"; done
echo "starting: ./scripts/local-testbed.sh ${args[*]}   (log: $TB_LOG)"
tmux kill-session -t testbed 2>/dev/null
tmux new -d -s testbed "bash -c 'source research/env.sh; ./scripts/local-testbed.sh ${args[*]@Q} > $TB_LOG 2>&1; echo TESTBED_EXIT=\$? >> $TB_LOG'"

# Wait for the script to launch node 0 (build + deploy can take several minutes on a fresh run).
for i in $(seq 1 120); do
  tmux has-session -t dryrun-node-0 2>/dev/null && break
  grep -q TESTBED_EXIT "$TB_LOG" 2>/dev/null && break
  sleep 5
done
sleep 3
if ! tmux has-session -t dryrun-node-0 2>/dev/null; then
  echo "node 0 never started; tail of $TB_LOG:"; tail -20 "$TB_LOG"; exit 1
fi
grep -q TESTBED_EXIT=1 "$TB_LOG" && echo "(local-testbed.sh aborted after node 0, as expected: known node_count bug)"

# Start any node the script did not start, with the same flags it would have used.
n_cfg=$(n_nodes)
CLEANUP=$(( 1 - EXISTING )) RUST_LOG="$LOG_LEVEL" "$REPO/research/node.sh" start $(seq 1 $((n_cfg - 1)))

echo "waiting for all $n_cfg nodes to report Active..."
for i in $(seq 1 $((36 + 6 * n_cfg))); do
  act=$(wal health --committee 2>/dev/null | grep -oE 'Active: [0-9]+' | grep -oE '[0-9]+')
  [ "${act:-0}" = "$n_cfg" ] && break
  sleep 5
done
"$REPO/research/health.sh"
