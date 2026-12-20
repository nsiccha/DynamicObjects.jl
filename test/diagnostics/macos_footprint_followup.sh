#!/usr/bin/env bash
# Native macOS follow-up for DynamicObjects todo 13yh0pi, after
# macos_footprint_release.sh found that libmalloc's default keeps part of the
# memory Julia frees in phys_footprint, and MallocSpaceEfficient=1 or
# MallocLargeCache=0 do not. It measures (1) whether what the default keeps is
# bounded and how fast the rest leaves, with 4 GiB per class and readings up
# to 30 s after the collection, and (2) what each switch costs in time.
# Synthetic arrays only; it reads no file but this commit's.
#
#   bash macos_footprint_followup.sh <dir>
#
# <dir> ends in kb-scratch/do-footprint-followup and holds `src/` and
# `test/diagnostics/` of one DynamicObjects commit (`git archive`). The script
# deletes it when it ends. PROBE_TOTAL_MIB (default 4096), PROBE_REPEATS (3),
# PROBE_CHURN_ROUNDS (40) and PROBE_TEMP_N (4000) size it; JULIA overrides the
# Julia it runs.
set -euo pipefail
dir=$1
case "$dir" in
  */kb-scratch/do-footprint-followup) ;;
  *) echo "refusing a directory other than */kb-scratch/do-footprint-followup: $dir" >&2; exit 2 ;;
esac
trap 'rm -rf "$dir"' EXIT
probe="$dir/test/diagnostics/macos_footprint_release.jl"
src="$dir/src"
total=${PROBE_TOTAL_MIB:-4096}
repeats=${PROBE_REPEATS:-3}
rounds=${PROBE_CHURN_ROUNDS:-40}
temp_n=${PROBE_TEMP_N:-4000}
# shellcheck source=test/diagnostics/macos_footprint_common.sh
source "$dir/test/diagnostics/macos_footprint_common.sh" 25 "${total} MiB probes"

out="$dir/results.tsv"
: > "$out"
for class in mixed m1m m64m; do
  for variant in "${malloc_variants[@]}"; do
    echo "== delayed $class, $variant"
    run_malloc_variant "$variant" "$probe" "$src" delayed "$class" "$total" | tee -a "$out"
  done
done
# Interleaved, so a change in the Mac's own load spreads over every switch.
for rep in $(seq "$repeats"); do
  for variant in "${malloc_variants[@]}"; do
    echo "== cost $rep, $variant"
    run_malloc_variant "$variant" "$probe" "$src" churn "$rounds" | tee -a "$out"
    run_malloc_variant "$variant" "$probe" "$src" temporaries "$temp_n" | tee -a "$out"
  done
done

echo "== summary"
"$J" --startup-file=no "$probe" "$src" followup "$out" "$repeats"
