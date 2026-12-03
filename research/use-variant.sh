#!/bin/bash
# Replace the running testbed with a fresh one of the given variant.
#   research/use-variant.sh upstream            # original Walrus, 4 nodes / 10 shards
#   research/use-variant.sh ks -c 10 -s 100     # the fork with pruning on, 10 nodes / 100 shards
#   research/use-variant.sh ks-off              # the fork, nodes without pruning
# Options after the variant go to testbed-up.sh: -c nodes, -s shards, -d epoch duration (default 1h).
#
# DESTRUCTIVE: stops the current testbed and starts a new Sui chain plus a fresh Walrus deployment (all
# blobs on the old testbed are gone). Builds the variant's binaries first if they are missing
# (research/variants.sh build does that ahead of time).
set -eu
source "$(dirname "$0")/env.sh"

variant=${1:-}; shift || true
case "$variant" in
  upstream) repo=$UPSTREAM_REPO ;;
  ks|ks-off) repo=$FORK_REPO ;;
  *) echo "usage: $0 {upstream|ks|ks-off} [-c nodes] [-s shards] [-d epoch_duration]"; exit 1 ;;
esac
[ -e "$repo/research/env.sh" ] || { echo "$repo is not set up; run research/variants.sh setup"; exit 1; }

echo "### switching the testbed to '$variant' ($repo) $*"
YES=1 "$repo/research/reset-fresh.sh" "$@"

if [ "$variant" = ks ]; then
  echo "### enabling enable_primary_sliver_pruning on every node and restarting them"
  "$repo/research/stop-all.sh"
  for f in "$repo"/working_dir/dryrun-node-*[0-9].yaml; do
    grep -q '^enable_primary_sliver_pruning:' "$f" || echo 'enable_primary_sliver_pruning: true' >> "$f"
  done
  "$repo/research/testbed-up.sh" -e
fi

echo "$variant $repo $*" > "$OUT/current-variant"
echo "### testbed is now: $variant  (scripts for it: $repo/research/...)"
