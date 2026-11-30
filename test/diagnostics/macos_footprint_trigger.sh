#!/usr/bin/env bash
# Native macOS check of DynamicObjects' footprint-trigger change (todos 1qwofx4
# and 13yh0pi): the retention fixtures on the candidate, then the pod repro and
# the native-dominated probe on the base and on the candidate, in one run.
# Synthetic data only; it reads no file but the trees it was sent.
#
#   bash macos_footprint_trigger.sh <dir>
#
# <dir> ends in kb-scratch/do-footprint-trigger and holds `base/` and `cand/`
# (DynamicObjects trees: Project.toml, src/, and test/ in `cand`) and
# `treebars/` (a Treebars.jl tree). Packages install into <dir>/depot, never
# into the user's depot, and the script deletes <dir> when it ends. POD_REPS
# (default 2) and POD_N (1500 results, 2.49 GiB) size the pod runs; JULIA
# overrides the Julia it runs.
set -euo pipefail
dir=$1
case "$dir" in
  */kb-scratch/do-footprint-trigger) ;;
  *) echo "refusing a directory other than */kb-scratch/do-footprint-trigger: $dir" >&2; exit 2 ;;
esac
trap 'rm -rf "$dir"' EXIT
reps=${POD_REPS:-2}
pod_n=${POD_N:-1500}
J=${JULIA:-$HOME/.juliaup/bin/julia}
[ -x "$J" ] || J=$(command -v julia)

echo "== host"
uname -sm
sw_vers 2>/dev/null || true
sysctl -n machdep.cpu.brand_string hw.memsize hw.ncpu 2>/dev/null || true
echo "julia: $J"
"$J" --startup-file=no -e 'println(VERSION, " commit ", Base.GIT_VERSION_INFO.commit_short)'
free_pct=$(sysctl -n kern.memorystatus_level 2>/dev/null || true)
case "$free_pct" in *[!0-9]*) free_pct= ;; esac
echo "system-wide memory free: ${free_pct:-unknown} %"
if [ -n "$free_pct" ] && [ "$free_pct" -lt 30 ]; then
  echo "under 30 % of the Mac's memory is free: not starting runs of up to 7 GiB" >&2
  exit 3
fi

# The bundled depot supplies the standard library's compiled images.
share=$("$J" --startup-file=no -e 'print(abspath(Sys.BINDIR, Base.DATAROOTDIR, "julia"))')
export JULIA_DEPOT_PATH="$dir/depot:$share"
export JULIA_PKG_PRECOMPILE_AUTO=0
for arm in base cand; do
  echo "== setup $arm"
  log="$dir/setup-$arm.log"
  if ! "$J" --startup-file=no --project="$dir/env-$arm" -e '
      using Pkg
      Pkg.develop([PackageSpec(path=ARGS[1]), PackageSpec(path=ARGS[2])])
      Pkg.add("Test")
      Pkg.precompile()
      using DynamicObjects
      println("SETUP ", ARGS[3], " DynamicObjects ", pkgversion(DynamicObjects))' \
      "$dir/treebars" "$dir/$arm" "$arm" > "$log" 2>&1; then
    tail -80 "$log"
    echo "setup of $arm failed" >&2
    exit 1
  fi
  grep -E '^SETUP|dependenc' "$log"
done

out="$dir/results.txt"
: > "$out"
fixtures_failed=0
fixture() {   # name, budget bytes or -, julia flags and script arguments...
  local name=$1 budget=$2 log="$dir/fixture.log" t0=$SECONDS rc=0; shift 2
  if [ "$budget" = - ]; then
    "$J" --startup-file=no --project="$dir/env-cand" "$@" > "$log" 2>&1 || rc=$?
  else
    DYNAMICOBJECTS_PROCESS_BUDGET_BYTES=$budget "$J" --startup-file=no --project="$dir/env-cand" "$@" > "$log" 2>&1 || rc=$?
  fi
  echo "FIXTURE	$name	exit=$rc	seconds=$((SECONDS - t0))" | tee -a "$out"
  if [ "$rc" != 0 ]; then fixtures_failed=1; tail -60 "$log"; fi
}
echo "== fixtures (candidate)"
F="$dir/cand/test/fixtures"
G8=$((8 * 1024 * 1024 * 1024)); M128=$((128 * 1024 * 1024))
fixture process_batch $G8 "$F/process_batch.jl"
fixture process_pages $G8 "$F/process_pages.jl"
fixture process_retry - --threads=2 "$F/process_retry.jl"
fixture heap_measurement - --threads=2 "$F/heap_measurement.jl"
fixture heap_feedback - --threads=2 "$F/heap_feedback.jl"
fixture process_memory $G8 "$F/process_memory.jl"
fixture native_retention $G8 "$F/native_retention.jl"
fixture native_retention_growth $G8 "$F/native_retention.jl" growth
fixture native_declarations $G8 "$F/native_declarations.jl"
fixture memo_retention_0 - --threads=1,1 "$F/memo_retention.jl" 0
fixture memo_retention_128M - --threads=1,1 --heap-size-hint=128M "$F/memo_retention.jl" 128M
fixture memo_retention_process $M128 --threads=1,1 "$F/memo_retention.jl" process
fixture memo_retention_order - --threads=2 --heap-size-hint=8G "$F/memo_retention_order.jl"

echo "== pod repro and native probe, base and candidate"
D="$dir/cand/test/diagnostics"
for rep in $(seq "$reps"); do
  if [ $((rep % 2)) = 1 ]; then arms="base cand"; else arms="cand base"; fi
  for arm in $arms; do
    for budget in 1342177280 2147483648; do
      echo "== pod arm=$arm rep=$rep budget=$budget"
      DYNAMICOBJECTS_PROCESS_BUDGET_BYTES=$budget "$J" --startup-file=no --project="$dir/env-$arm" \
        --threads=4,1 "$D/footprint_pod_repro.jl" "$pod_n" | sed "s/^/POD	$arm	$rep	$budget	/" | tee -a "$out"
    done
  done
done
for arm in base cand; do
  echo "== native probe arm=$arm"
  DYNAMICOBJECTS_PROCESS_BUDGET_BYTES=1073741824 "$J" --startup-file=no --project="$dir/env-$arm" \
    -t 5,1 "$D/footprint_native_probe.jl" | sed "s/^/NATIVE	$arm	/" | tee -a "$out"
done

echo "== summary"
grep -E '^POD	.*	(pass=|final)' "$out" | sed 's/	/ /g'
grep -E '^NATIVE' "$out" | sed 's/	/ /g'
pods=$(grep -c -E '^POD	.*	(pass=new|pass=again|final)' "$out" || true)
natives=$(grep -c -E '^NATIVE	.*NATIVE_PROBE released' "$out" || true)
want=$((reps * 2 * 2 * 3))
ok=1
[ "$fixtures_failed" = 0 ] || { echo "CHECK FAILED: a fixture failed"; ok=0; }
[ "$pods" = "$want" ] || { echo "CHECK FAILED: $pods of $want pod readings"; ok=0; }
[ "$natives" = 2 ] || { echo "CHECK FAILED: $natives of 2 native probe results"; ok=0; }
[ "$ok" = 1 ] && echo "CHECK ok: every fixture passed, and every pod run and native probe reported"
[ "$ok" = 1 ]
