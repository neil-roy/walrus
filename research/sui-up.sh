#!/bin/bash
# Start a throwaway local Sui chain (validators + faucet) in tmux session `sui-localnet`.
#   research/sui-up.sh
# --force-regenesis means every start is a NEW chain: any Walrus deployment made on the
# previous chain is gone and the testbed must be redeployed (research/testbed-up.sh, no -e).
set -u
source "$(dirname "$0")/env.sh"
if tmux has-session -t sui-localnet 2>/dev/null; then echo "sui-localnet already running"; else
  tmux new -d -s sui-localnet "bash -c 'export PATH=\$HOME/bin:\$PATH; sui start --with-faucet --force-regenesis 2>&1 | tee \$HOME/sui-localnet.log'"
  echo "started tmux session sui-localnet (attach: tmux attach -t sui-localnet, detach: Ctrl-b d)"
fi
echo -n "waiting for RPC :9000/health and faucet :9123 "
for i in $(seq 1 60); do
  rpc=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:9000/health)
  fau=$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' http://127.0.0.1:9123/gas)
  if [ "$rpc" = 200 ] && [ "$fau" != 000 ]; then echo; echo "Sui up after ~$((i*3))s (rpc=$rpc, faucet=$fau; 405 on GET /gas means up)"; exit 0; fi
  echo -n .; sleep 3
done
echo; echo "Sui did not come up in 180s; check: tmux attach -t sui-localnet"; exit 1
