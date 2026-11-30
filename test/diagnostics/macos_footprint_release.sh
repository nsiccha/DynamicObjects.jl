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
J=${JULIA:-$HOME/.juliaup/bin/julia}
[ -x "$J" ] || J=$(command -v julia)

echo "== host"
uname -sm
sw_vers 2>/dev/null || true
sysctl -n machdep.cpu.brand_string hw.memsize hw.ncpu 2>/dev/null || true
echo "julia: $J"
"$J" --startup-file=no -e 'println(VERSION, " commit ", Base.GIT_VERSION_INFO.commit_short)'
# The system-wide free percentage memory_pressure prints, read without it.
free_pct=$(sysctl -n kern.memorystatus_level 2>/dev/null || true)
case "$free_pct" in *[!0-9]*) free_pct= ;; esac
echo "system-wide memory free: ${free_pct:-unknown} %"
if [ -n "$free_pct" ] && [ "$free_pct" -lt 10 ]; then
  echo "under 10 % of the Mac's memory is free: not starting ${total} MiB probes" >&2
  exit 3
fi

out="$dir/results.tsv"
: > "$out"
# Each libmalloc switch applies to the whole process; unknown ones are ignored.
for class in control pool big12k m64k m1m m8m m64m mixed; do
  for variant in default MallocSpaceEfficient=1 MallocLargeCache=0; do
    echo "== $class, $variant"
    # Split on purpose: no value holds a space (bash 3.2 treats an empty "$@" as unset).
    envs="PROBE_ENV_LABEL=$variant"
    [ "$variant" = default ] || envs="$variant $envs"
    env $envs "$J" --startup-file=no --history-file=no -t 4 \
      "$probe" "$src" "$class" "$total" | tee -a "$out"
  done
done

echo "== summary"
"$J" --startup-file=no "$probe" "$src" summary "$out"
