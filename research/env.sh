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
