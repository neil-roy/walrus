#!/bin/bash
# Run the benchmark suites on each variant and write one comparison report.
#   research/compare.sh -n                      # dry run: print what would run, change nothing
#   research/compare.sh                         # upstream, ks, ks-off; suites write,storage,faults
#   research/compare.sh -v upstream,ks -S write,storage,decode -c 10 -s 100
#   research/compare.sh -k -v ks -S write       # keep the running testbed (one variant, no redeploy)
#
#   -v variants   comma list of upstream, ks, ks-off           (default upstream,ks,ks-off)
#   -S suites     comma list of write, storage, faults, repair, decode   (default write,storage,faults)
#                 repair wipes a node's database; decode is offline and runs once, not per variant
#   -c / -s / -d  nodes, shards, epoch duration for every testbed (default 4 / 10 / 1h)
#   -k            don't redeploy: run on the testbed that is up now (only with a single variant)
#   -o dir        output folder (default research/out/compare-<timestamp>)
#   -n            dry run
# Env vars for the suites pass through: RUNS, SIZES (write/storage size list), COPIES, SETTLE, TIMEOUT,
# MODE (repair), SHARDS (decode).
#
# DESTRUCTIVE (without -k): every variant gets a fresh Sui chain and Walrus deployment, so the testbed
# that is running now is replaced. Needs research/variants.sh setup + build first for upstream.
# Results: OUTDIR/<variant>/<suite>/*.csv, OUTDIR/decode/, OUTDIR/resources.csv,
# OUTDIR/report.md (also printed at the end), OUTDIR/run.log.
set -u
source "$(dirname "$0")/env.sh"
VARIANTS=upstream,ks,ks-off; SUITES=write,storage,faults; TB=(); KEEP=0; DRY=0; D=""
while getopts "v:S:c:s:d:ko:n" o; do
  case $o in
    v) VARIANTS=$OPTARG ;; S) SUITES=$OPTARG ;;
    c|s|d) TB+=("-$o" "$OPTARG") ;;
    k) KEEP=1 ;; o) D=$OPTARG ;; n) DRY=1 ;;
    *) sed -n '2,20p' "$0"; exit 1 ;;
  esac
done
IFS=, read -ra vs <<< "$VARIANTS"; IFS=, read -ra ss <<< "$SUITES"
for v in "${vs[@]}"; do case $v in upstream|ks|ks-off) ;; *) echo "unknown variant $v"; exit 1 ;; esac; done
for s in "${ss[@]}"; do case $s in write|storage|faults|repair|decode) ;; *) echo "unknown suite $s"; exit 1 ;; esac; done
[ $KEEP = 1 ] && [ ${#vs[@]} -gt 1 ] && { echo "-k works with a single variant only"; exit 1; }
D=${D:-$OUT/compare-$(date +%Y%m%d-%H%M%S)}
SIZE_ARGS=(); [ -n "${SIZES:-}" ] && read -ra SIZE_ARGS <<< "$SIZES"

run() {  # run <cmd...>: print it; execute it unless dry run
  echo "+ $*"
  [ $DRY = 1 ] && return 0
  "$@"
}
repo_of() { [ "$1" = upstream ] && echo "$UPSTREAM_REPO" || echo "$FORK_REPO"; }

if [ $DRY = 0 ]; then
  mkdir -p "$D"; exec > >(tee -a "$D/run.log") 2>&1
  {
    echo "date: $(date -Is)"; echo "variants: $VARIANTS  suites: $SUITES  testbed: ${TB[*]:-default}"
    for r in "$FORK_REPO" "$UPSTREAM_REPO"; do [ -d "$r" ] && echo "$r: $(git -C "$r" log -1 --format='%h %s')"; done
    echo "host: $(nproc) cpus, $(free -g | awk '/Mem:/ {print $2}') GiB RAM"
  } > "$D/meta.txt"
  echo "variant,suite,cpu_s_before,cpu_s_after,rss_kb_before,rss_kb_after,wall_s" > "$D/resources.csv"
else
  echo "DRY RUN (nothing is executed); output would go to $D"
fi

# Preflight: binaries exist for every variant.
for v in "${vs[@]}"; do
  r=$(repo_of "$v")
  [ -e "$r/research/env.sh" ] || { echo "$r is missing: run research/variants.sh setup"; exit 1; }
  [ -x "$r/target/release/walrus" ] || { echo "no binaries in $r: run research/variants.sh build"; [ $DRY = 1 ] || exit 1; }
done

for v in "${vs[@]}"; do
  r=$(repo_of "$v")
  echo; echo "################ variant $v ($r)"
  if [ $KEEP = 1 ]; then
    echo "keeping the running testbed (-k)"
  else
    run "$FORK_REPO/research/use-variant.sh" "$v" "${TB[@]}" || { echo "deploy of $v failed; skipping it"; continue; }
  fi
  for s in "${ss[@]}"; do
    [ "$s" = decode ] && continue
    echo; echo "======== $v / $s"
    if [ $DRY = 1 ]; then
      case $s in write|storage) run env VARIANT="$v" OUTDIR="$D/$v/$s" "$r/research/bench-$s.sh" "${SIZE_ARGS[@]}" ;;
                 *) run env VARIANT="$v" OUTDIR="$D/$v/$s" "$r/research/bench-$s.sh" ;; esac
      continue
    fi
    read -r c0 m0 <<< "$(node_resources)"; t0=$(date +%s)
    case $s in
      write|storage) VARIANT=$v OUTDIR=$D/$v/$s "$r/research/bench-$s.sh" "${SIZE_ARGS[@]}" ;;
      *)             VARIANT=$v OUTDIR=$D/$v/$s "$r/research/bench-$s.sh" ;;
    esac || echo "suite $s on $v exited with an error"
    read -r c1 m1 <<< "$(node_resources)"
    echo "$v,$s,$c0,$c1,$m0,$m1,$(( $(date +%s) - t0 ))" >> "$D/resources.csv"
  done
done

if [[ " ${ss[*]} " == *" decode "* ]]; then
  echo; echo "======== decode (offline, fork code)"
  run env OUTDIR="$D/decode" "$FORK_REPO/research/bench-decode.sh"
fi

if [ $DRY = 0 ]; then
  python3 -I "$RESEARCH/compare_report.py" "$D" > "$D/report.md" && cat "$D/report.md"
  echo; echo "report: $D/report.md"
else
  echo "+ python3 research/compare_report.py $D > $D/report.md"
fi
