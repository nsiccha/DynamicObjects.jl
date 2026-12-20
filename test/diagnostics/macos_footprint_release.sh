#!/usr/bin/env bash
# Native macOS run for DynamicObjects todo 13yh0pi: does memory that Julia
# frees leave `phys_footprint`, with or without malloc_zone_pressure_relief?
# Synthetic arrays only; it reads no file but this commit's.
#
#   bash macos_footprint_release.sh <dir>
#
# <dir> ends in kb-scratch/do-footprint-release and holds `src/` and
# `test/diagnostics/` of one DynamicObjects commit (`git archive`). The script
# deletes it when it ends. PROBE_TOTAL_MIB (default 1024) sets the bytes each
# class allocates; JULIA overrides the Julia it runs.
set -euo pipefail
dir=$1
case "$dir" in
  */kb-scratch/do-footprint-release) ;;
  *) echo "refusing a directory other than */kb-scratch/do-footprint-release: $dir" >&2; exit 2 ;;
esac
trap 'rm -rf "$dir"' EXIT
probe="$dir/test/diagnostics/macos_footprint_release.jl"
src="$dir/src"
total=${PROBE_TOTAL_MIB:-1024}
# shellcheck source=test/diagnostics/macos_footprint_common.sh
source "$dir/test/diagnostics/macos_footprint_common.sh" 10 "${total} MiB probes"

out="$dir/results.tsv"
: > "$out"
for class in control pool big12k m64k m1m m8m m64m mixed; do
  for variant in "${malloc_variants[@]}"; do
    echo "== $class, $variant"
    run_malloc_variant "$variant" "$probe" "$src" "$class" "$total" | tee -a "$out"
  done
done

echo "== summary"
"$J" --startup-file=no "$probe" "$src" summary "$out"
