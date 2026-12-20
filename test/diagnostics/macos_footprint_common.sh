# shellcheck shell=bash
# Sourced by each macOS probe with a minimum free percentage and a workload
# description. Keep the selected Julia executable in J for the actual runs.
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
if [ -n "$free_pct" ] && [ "$free_pct" -lt "$1" ]; then
  echo "under $1 % of the Mac's memory is free: not starting $2" >&2
  exit 3
fi

# Each libmalloc switch applies to the whole process. Keep a nonempty array
# even for the default since Bash 3.2 treats empty arrays as unset under -u.
# shellcheck disable=SC2034 # Iterated by the release and follow-up scripts.
malloc_variants=(default MallocSpaceEfficient=1 MallocLargeCache=0)
run_malloc_variant() {
  local variant=$1
  shift
  local envs=("PROBE_ENV_LABEL=$variant")
  [ "$variant" = default ] || envs=("$variant" "${envs[@]}")
  env "${envs[@]}" "$J" --startup-file=no --history-file=no -t 4 "$@"
}
