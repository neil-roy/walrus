#!/bin/bash
# One-screen health check of the Sui localnet + Walrus testbed.
source "$(dirname "$0")/env.sh"
cd "$REPO"
echo "== tmux";  tmux ls 2>/dev/null | grep -E 'sui-localnet|dryrun|testbed' || echo "(no sessions)"
echo "== ports (sui rpc, faucet, then each node's REST API from working_dir/*.yaml)"
for a in 127.0.0.1:9000 127.0.0.1:9123 $(node_addrs); do
  p=${a##*:}; ss -ltn | grep -q ":$p " && printf '%s:up ' "$p" || printf '%s:DOWN ' "$p"; done; echo
# sui 1.82 localnet answers JSON-RPC POSTs with 404; /health + the x-sui-* headers are reliable.
echo "== sui"
h=$(curl -s -i --max-time 5 http://127.0.0.1:9000/health)
if echo "$h" | head -1 | grep -q 200; then
  echo "$h" | grep -E '^x-sui-(chain-id|epoch|checkpoint-height):' | tr -d '\r' | sed 's/^/   /'
else echo "   RPC on :9000 not healthy"; fi
echo "   faucet HTTP $(curl -s --max-time 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:9123/gas) (405 = up)"
[ -f "$C" ] || { echo "no $C yet"; exit 0; }
echo "== walrus"
wal info 2>/dev/null | grep -E 'Current epoch|End time|Number of storage nodes|Number of shards|Maximum blob size:'
wal health --committee 2>/dev/null | grep -E '^ +[0-9]+ +dryrun|Owned shards: [0-9]+$|Active: [0-9]+' | sed 's/0x[0-9a-f]\{64\}//'
echo "== node log errors (ERROR lines per node)"
for f in "$WD"/dryrun-node-*.log; do [ -f "$f" ] && printf '%s: %s  ' "$(basename "$f" .log)" "$(grep -c '"level":"ERROR"' "$f")"; done; echo
