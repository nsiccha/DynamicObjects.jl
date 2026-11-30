# What the footprint budget does when the process is over it for a reason no
# cache release can change (snag footprint-budget-ee914152, 0.5.37). Stand-ins:
# 3 GiB of native memory the caches do not own (Stan's tape arenas on the Mac),
# 2000 cold memory-only results of 1 MiB, and four threads in 0.2 s native
# calls (gradients). The 0.5.37 backoff keeps about 1900 of the 2000 results.
#
#   DYNAMICOBJECTS_PROCESS_BUDGET_BYTES=1073741824 julia -t 5,1 --project=<env> footprint_native_probe.jl
using DynamicObjects
const DO = DynamicObjects
@dynamicstruct struct Store
    item(i::Int) = fill(Float64(i), 131072)
end
const SECONDS = parse(Int, get(ENV, "PROBE_SECONDS", "20"))
const CALL_US = parse(Int, get(ENV, "PROBE_CALL_US", "200000"))
const NCALLERS = parse(Int, get(ENV, "PROBE_CALLERS", "4"))
store = Store()
native = Libc.malloc(3 * 2^30)
ccall(:memset, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Csize_t), native, 1, 3 * 2^30)
for i in 1:2000
    store.item(i)
end
stats0 = memo_retention_stats()
gc0 = Base.gc_num()
calls = Threads.Atomic{Int}(0)
stop = Threads.Atomic{Bool}(false)
workers = [Threads.@spawn begin
    while !stop[]
        ccall(:usleep, Cint, (Cuint,), CALL_US)      # a native call the collector has to wait for
        Threads.atomic_add!(calls, 1)
    end
end for _ in 1:NCALLERS]
t0 = time(); hits = 0
while time() - t0 < SECONDS
    store.item(2000)           # the cache reads a running computation makes
    global hits += 1
    hits % 1000 == 0 && yield()
end
stop[] = true; foreach(wait, workers)
gc1 = Base.gc_num(); stats1 = memo_retention_stats()
println("NATIVE_PROBE budget ", DO._PROCESS_BUDGET[], ": native calls of ", CALL_US / 1e6, " s completed in ",
    SECONDS, " s on ", NCALLERS, " threads: ", calls[], " of at most ", round(Int, NCALLERS * SECONDS * 1e6 / CALL_US),
    "; full collections ", gc1.full_sweep - gc0.full_sweep, " (by DynamicObjects ",
    stats1.full_collections - stats0.full_collections, "); time in collection ",
    round((gc1.total_time - gc0.total_time) / 1e9; digits=2), " s")
println("NATIVE_PROBE released ", stats1.memory + stats1.disk - stats0.memory - stats0.disk,
    "; footprint at end ", round(stats1.process_memory_bytes / 2^30; digits=2), " GiB; cached entries ",
    count(_ -> true, mem_cache_entries(store)), " of 2000")
Libc.free(native)
