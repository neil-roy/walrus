# Source this from every shell / helper script:  source research/env.sh
# Sets up PATH, the e2e stack-size workaround and short-hands for the Walrus testbed.
[ -f "$HOME/.cargo/env" ] && source "$HOME/.cargo/env"
case ":$PATH:" in *":$HOME/bin:"*) ;; *) export PATH="$HOME/bin:$PATH" ;; esac
export RUST_MIN_STACK=${RUST_MIN_STACK:-33554432}   # 32 MiB; e2e tests overflow the 8 MiB default

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO
export WD="$REPO/working_dir"
export W="$REPO/target/release/walrus"
export WN="$REPO/target/release/walrus-node"
export C="$WD/client_config.yaml"
export OUT="$REPO/research/out"
mkdir -p "$OUT"

# REST addresses / count of the storage nodes in the current working_dir/ deployment
node_addrs() { grep -h '^rest_api_address:' "$WD"/dryrun-node-*[0-9].yaml 2>/dev/null | awk '{print $2}'; }
n_nodes() { ls "$WD"/dryrun-node-*[0-9].yaml 2>/dev/null | wc -l; }

# walrus client with the testbed config
wal() { "$W" --config "$C" "$@"; }
# strip ANSI colour codes from the client's stderr logs
nocolor() { sed 's/\x1b\[[0-9;]*m//g'; }

# --- Benchmark variants -------------------------------------------------------------------------
# Every helper runs against the checkout it is called through: research/ in the upstream worktree is
# a symlink to this folder, so `$UPSTREAM_REPO/research/x.sh` drives original Walrus and
# `$FORK_REPO/research/x.sh` drives the fork. Results always land in this folder's out/.
RESEARCH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
export FORK_REPO="${FORK_REPO:-$(dirname "$RESEARCH")}"
export UPSTREAM_REPO="${UPSTREAM_REPO:-$(dirname "$FORK_REPO")/walrus-upstream}"

# The variant of the running testbed (override with VARIANT=...):
#   upstream  original Walrus (no pruning code)
#   ks        the fork; nodes prune and `walrus store` prunes automatically
#   ks-off    the fork with nothing pruned (`store --prune=false`): shows the cost of the code alone
detect_variant() {
  if [ -n "${VARIANT:-}" ]; then echo "$VARIANT"; return; fi
  if ! "$W" store --help 2>/dev/null | grep -q -- '--prune'; then echo upstream
  elif grep -qs '^enable_primary_sliver_pruning: true' "$WD"/dryrun-node-0.yaml; then echo ks
  else echo ks-off; fi
}
# Extra `walrus store` flags for a variant.
store_flags() { [ "$1" = ks-off ] && echo "--prune=false"; true; }

# "node_number name rest_address owned_shards" for every committee member, from the summary table of
# `walrus health` ("Idx Name Node-ID Address Ready / Owned Status"; node_number is N of dryrun-node-N).
committee() {
  wal health --committee 2>/dev/null | sed 's/0x[0-9a-f]\{64\}//' \
    | awk '$2 ~ /^dryrun-node-[0-9]+$/ && $5 == "/" && $6 ~ /^[0-9]+$/ {n = $2; sub(/.*-/, "", n); print n, $2, $3, $6}'
}
n_shards() { wal info 2>/dev/null | grep -oE 'Number of shards: [0-9]+' | grep -oE '[0-9]+'; }

# Total CPU seconds and resident memory (KiB) of all walrus-node processes.
node_resources() {
  ps -C walrus-node -o times=,rss= 2>/dev/null | awk '{c += $1; r += $2} END {printf "%d %d\n", c, r}'
}

# Timestamp in milliseconds.
now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

# Parses sizes like 1048576, 1k, 64KiB, 10m (binary units) into bytes. `max` = the committee's max blob
# size (only if <= 64 MiB).
parse_size() {
  if [ "$1" = max ]; then
    wal info 2>/dev/null | grep -oE 'Maximum blob size: .*\(([0-9,]+) B\)' | grep -oE '\([0-9,]+' | tr -d '(,'
    return
  fi
  numfmt --from=iec "$(echo "$1" | tr -d '[]' | tr '[:lower:]' '[:upper:]' | sed -E 's/I?B$//')" 2>/dev/null
}
