#!/bin/bash
# Stop the Walrus testbed cleanly (graceful Ctrl-C to every dryrun-* node).
#   research/stop-all.sh          # stop storage nodes only; Sui keeps running -> restart with testbed-up.sh -e
#   research/stop-all.sh --sui    # also stop the Sui chain. With --force-regenesis the chain is then GONE,
#                                 # so the next start must be a fresh deploy (testbed-up.sh without -e).
set -u
source "$(dirname "$0")/env.sh"
for s in $(tmux ls -F '#S' 2>/dev/null | grep -E '^dryrun-node-[0-9]+$'); do "$REPO/research/node.sh" stop "${s#dryrun-node-}"; done
for s in dryrun-aggregator testbed bench; do tmux kill-session -t "$s" 2>/dev/null && echo "killed $s"; done
if [ "${1:-}" = "--sui" ] && tmux has-session -t sui-localnet 2>/dev/null; then
  tmux send-keys -t sui-localnet C-c
  for _ in $(seq 1 30); do tmux has-session -t sui-localnet 2>/dev/null || break; sleep 1; done
  tmux has-session -t sui-localnet 2>/dev/null && tmux kill-session -t sui-localnet
  echo "sui-localnet stopped"
fi
pgrep -af 'walrus-node run|sui start' | grep -v pgrep || echo "no walrus-node / sui processes left"
