#!/bin/bash
# Set up and build the two code bases that the benchmarks compare.
#   research/variants.sh setup     # create the upstream worktree (original Walrus) next to this repo
#   research/variants.sh build     # release-build walrus, walrus-node, walrus-deploy in both checkouts
#   research/variants.sh build fork|upstream
#   research/variants.sh status    # commits and binary timestamps of both
#
# upstream = original Walrus at the commit the fork's KS commits sit on (`git merge-base HEAD
#            upstream/main`, override with BASE=<commit>), checked out at $UPSTREAM_REPO
#            (default ../walrus-upstream). Its research/ is a symlink to this research/ folder, so all
#            helper scripts work there unchanged and write their results here.
# fork     = this checkout.
# Each checkout has its own target/ and working_dir/; only one testbed runs at a time (same ports).
set -eu
source "$(dirname "$0")/env.sh"

build_one() {  # build_one <repo>
  echo "### building release binaries in $1 (first build ~10-20 min, then incremental)"
  (cd "$1" && nice -n 10 cargo build --release --bin walrus --bin walrus-node --bin walrus-deploy \
    --features deploy)
}

case "${1:-status}" in
  setup)
    if [ -d "$UPSTREAM_REPO" ]; then
      echo "$UPSTREAM_REPO already exists"
    else
      git -C "$FORK_REPO" remote get-url upstream >/dev/null 2>&1 \
        || git -C "$FORK_REPO" remote add upstream https://github.com/MystenLabs/walrus.git
      git -C "$FORK_REPO" fetch -q upstream main
      base=${BASE:-$(git -C "$FORK_REPO" merge-base HEAD upstream/main)}
      echo "creating upstream worktree at $UPSTREAM_REPO (commit $base)"
      git -C "$FORK_REPO" worktree add --detach "$UPSTREAM_REPO" "$base"
    fi
    [ -e "$UPSTREAM_REPO/research" ] || ln -s "$RESEARCH" "$UPSTREAM_REPO/research"
    echo "research/ in the upstream worktree -> $(readlink "$UPSTREAM_REPO/research")"
    echo "next: research/variants.sh build"
    ;;
  build)
    case "${2:-all}" in
      fork) build_one "$FORK_REPO" ;;
      upstream) build_one "$UPSTREAM_REPO" ;;
      all) build_one "$UPSTREAM_REPO"; build_one "$FORK_REPO" ;;
      *) echo "usage: $0 build [fork|upstream|all]"; exit 1 ;;
    esac
    ;;
  status)
    for r in "$UPSTREAM_REPO" "$FORK_REPO"; do
      echo "== $r"
      if [ ! -d "$r" ]; then echo "   missing (run: research/variants.sh setup)"; continue; fi
      echo "   commit: $(git -C "$r" log -1 --format='%h %s')"
      for b in walrus walrus-node walrus-deploy; do
        f="$r/target/release/$b"
        [ -x "$f" ] && echo "   $b: built $(date -r "$f" '+%F %T')" || echo "   $b: NOT BUILT"
      done
    done
    ;;
  *) echo "usage: $0 {setup|build [fork|upstream|all]|status}"; exit 1 ;;
esac
