#!/bin/bash
# Stop / start / restart a single testbed storage node, KEEPING its storage.
#   research/node.sh stop  3        # graceful Ctrl-C to tmux session dryrun-node-3
#   research/node.sh start 3        # same command local-testbed.sh uses, minus --cleanup-storage
#   research/node.sh restart 3
#   research/node.sh status
# Optional: RUST_LOG=info,walrus_service=debug research/node.sh start 3
#           CLEANUP=1 research/node.sh start 3   # wipe the node's DB first (only after a fresh deploy)
set -u
source "$(dirname "$0")/env.sh"
cd "$REPO"

stop_node() {
  local s="dryrun-node-$1"
  if ! tmux has-session -t "$s" 2>/dev/null; then echo "$s not running"; return 0; fi
  tmux send-keys -t "$s" C-c
  for _ in $(seq 1 30); do tmux has-session -t "$s" 2>/dev/null || { echo "$s stopped"; return 0; }; sleep 1; done
  echo "$s did not exit after 30s; killing session"; tmux kill-session -t "$s"
}

start_node() {
  local s="dryrun-node-$1"
  if tmux has-session -t "$s" 2>/dev/null; then echo "$s already running"; return 0; fi
  [ -f "$WD/$s.yaml" ] || { echo "no config $WD/$s.yaml"; return 1; }
  # By default no --cleanup-storage, so the node keeps the slivers it already stored.
  local flag=""; [ "${CLEANUP:-0}" = 1 ] && flag="--cleanup-storage"
  local cmd="RUST_LOG=${RUST_LOG:-info} ./target/release/walrus-node run --config-path ./working_dir/$s.yaml $flag |& tee -a ./working_dir/$s.log"
  tmux new -d -s "$s" "$cmd"
  echo "$s started: $cmd"
}

case "${1:-status}" in
  stop)    shift; for n in "$@"; do stop_node "$n"; done ;;
  start)   shift; for n in "$@"; do start_node "$n"; done ;;
  restart) shift; for n in "$@"; do stop_node "$n"; start_node "$n"; done ;;
  status)  tmux ls 2>/dev/null | grep -E 'dryrun|sui-localnet' || echo "no sessions";
           for a in $(node_addrs); do ss -ltn | grep -q ":${a##*:} " && printf '%s:up ' "$a" || printf '%s:DOWN ' "$a"; done; echo ;;
  *) echo "usage: $0 {stop|start|restart} <n>... | status"; exit 1 ;;
esac
