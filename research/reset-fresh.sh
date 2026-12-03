#!/bin/bash
# Full reset: stop everything, new Sui chain, fresh Walrus deploy (new contracts, configs, empty node DBs).
#   research/reset-fresh.sh        # asks for confirmation
#   YES=1 research/reset-fresh.sh  # no prompt
#   research/reset-fresh.sh -c 10 -s 100   # any testbed-up.sh fresh-deploy options are passed through
# What gets destroyed: the Sui chain state, every blob, working_dir/dryrun-node-*.yaml and *.log
# (local-testbed.sh deletes these itself) and the node RocksDBs (--cleanup-storage).
set -u
source "$(dirname "$0")/env.sh"
if [ "${YES:-0}" != 1 ]; then
  read -r -p "This wipes the local chain, all blobs and node logs/configs in working_dir/. Continue? [y/N] " a
  [ "$a" = y ] || [ "$a" = Y ] || { echo aborted; exit 1; }
fi
# (testbed-up.sh copies the old node logs to research/out/old-node-logs-*/ before they are deleted)
"$REPO/research/stop-all.sh" --sui
"$REPO/research/sui-up.sh" || exit 1
"$REPO/research/testbed-up.sh" "$@"
