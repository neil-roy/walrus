#!/bin/bash
# Criterion micro-benchmarks for RS2 encode/decode (offline, no testbed needed). Runs in tmux `bench`.
#   research/encode-bench.sh                       # encode_with_metadata, all sizes (~2 min incl. build)
#   research/encode-bench.sh 'blob_decoding/.*/(1MiB|32MiB)'
# NOTE: the bench hard-codes N_SHARDS = 1000 (crates/walrus-core/benches/blob_encoding.rs:19),
# not the testbed's 10. Results land in research/out/encode-bench-*.log and target/criterion/.
source "$(dirname "$0")/env.sh"
cd "$REPO"
FILTER=${1:-'blob_encoding/encode_with_metadata/'}
LOG="$OUT/encode-bench-$(date +%Y%m%d-%H%M%S).log"
tmux new -d -s bench "bash -c 'source research/env.sh; cargo bench -p walrus-core --bench blob_encoding -- \"$FILTER\" --warm-up-time 1 --measurement-time 3 > $LOG 2>&1; echo BENCH_EXIT=\$? >> $LOG'"
echo "running in tmux session 'bench'; log: $LOG"
echo "summary when done:  grep -A1 -E '^blob_(en|de)coding/' $LOG | grep -E '^blob|time:' | paste - -"
