#!/bin/bash
# Test harness: the KS pruning tests, the end-to-end tests and regression checks, for the fork or for
# original Walrus (upstream). Doesn't touch the running testbed: unit tests use in-memory nodes and the
# e2e tests start their own in-process Sui + Walrus cluster.
#   research/run-tests.sh                       # = ks fork
#   research/run-tests.sh ks                    # KS unit tests (certificate, node, storage, CLI)  ~5 min
#   research/run-tests.sh e2e                   # KS end-to-end tests + baseline store/read      ~10 min
#   research/run-tests.sh regress               # all unit tests of the crates the fork changed  ~20+ min
#   research/run-tests.sh full                  # the whole workspace (like CI, minus simtests)  ~1 h+
#   research/run-tests.sh lint                  # rustfmt check + clippy on the changed crates
#   research/run-tests.sh list                  # just list the tests the ks and e2e suites would run
#   research/run-tests.sh regress upstream      # same suite on original Walrus, as a baseline
#   NEXTEST_ARGS="--no-fail-fast -j 4" research/run-tests.sh ks   # extra args for cargo nextest
#
# Upstream has no KS tests, so `ks`/`e2e` there only run the baseline tests that exist in both.
# The first run compiles the test binaries (10-30 min); later runs are incremental.
# Each checkout builds into its own target/ (set CARGO_TARGET_DIR to share one).
# Logs: research/out/tests-<timestamp>-<suite>-<checkout>/ (one log per step + summary.txt).
set -u
source "$(dirname "$0")/env.sh"
SUITE=${1:-ks}; WHICH=${2:-fork}
case "$WHICH" in fork) R=$FORK_REPO ;; upstream) R=$UPSTREAM_REPO ;; *) echo "checkout must be fork or upstream"; exit 1 ;; esac
[ -d "$R" ] || { echo "$R missing (run research/variants.sh setup)"; exit 1; }
cd "$R"
D="$OUT/tests-$(date +%Y%m%d-%H%M%S)-$SUITE-$WHICH"; mkdir -p "$D"
read -ra EXTRA <<< "${NEXTEST_ARGS:-}"
CHANGED=(-p walrus-core -p walrus-sdk -p walrus-storage-node-client -p walrus-service)
FMT_CFG='group_imports=StdExternalCrate,imports_granularity=Crate,imports_layout=HorizontalVertical'

# KS unit tests: certificate (walrus-core), node / storage / CLI (walrus-service), SDK. Names contain
# prun / certificate / dissemination.
KS_FILTER='(package(walrus-core) & test(/certificate/)) | (package(walrus-service) & kind(lib) & test(/prun|certificate|dissemination/)) | (package(walrus-sdk) & test(/prun/))'
# End-to-end: the three KS tests + the plain store/read test as a baseline (exists upstream too).
E2E_FILTER='package(walrus-e2e-tests) & binary(test_client) & test(/prune|pruned|test_store_and_read_blob_without_failures/)'

declare -a RESULTS=()
step() {  # step <name> <cmd...>
  local name=$1; shift
  echo; echo "### $name: $*"
  local t0; t0=$(date +%s)
  "$@" 2>&1 | tee "$D/$name.log"
  local rc=${PIPESTATUS[0]}
  RESULTS+=("$(printf '%-10s %-5s %5ss  %s' "$name" "$([ "$rc" = 0 ] && echo PASS || echo FAIL)" "$(( $(date +%s) - t0 ))" "$D/$name.log")")
}

case "$SUITE" in
  ks)      step ks cargo nextest run --workspace --no-tests=warn -E "$KS_FILTER" "${EXTRA[@]}" ;;
  e2e)     step e2e cargo nextest run --no-tests=warn -E "$E2E_FILTER" "${EXTRA[@]}" ;;
  regress) step regress cargo nextest run "${CHANGED[@]}" "${EXTRA[@]}" ;;
  full)    step full cargo nextest run --workspace "${EXTRA[@]}"
           step doctests cargo test --doc --workspace ;;
  lint)    step fmt cargo fmt --all -- --check --config "$FMT_CFG"
           step clippy cargo clippy "${CHANGED[@]}" --all-features --tests -- -D warnings ;;
  list)    step list-ks cargo nextest list --workspace -E "$KS_FILTER"
           step list-e2e cargo nextest list -E "$E2E_FILTER" ;;
  *) sed -n '2,22p' "$0"; exit 1 ;;
esac

{
  echo "suite=$SUITE checkout=$WHICH ($R @ $(git -C "$R" log -1 --format=%h))"
  printf '%s\n' "${RESULTS[@]}"
  # nextest's own summary line, e.g. "Summary [ 81.2s] 14 tests run: 14 passed, 0 skipped"
  grep -h -E '^ *Summary \[' "$D"/*.log 2>/dev/null | sed 's/^ */nextest: /'
  grep -h -E '^ *(FAIL|TIMEOUT|SIGSEGV|SIGABRT) \[' "$D"/*.log 2>/dev/null | sort -u | sed 's/^ */  /'
} > "$D/summary.txt"
echo; echo "================ summary"; cat "$D/summary.txt"
grep -q ' FAIL ' "$D/summary.txt" && exit 1 || exit 0
