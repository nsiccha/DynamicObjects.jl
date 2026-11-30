# The footprint trigger under a tight process budget, as a small pod serves a
# simulator: N rebuildable results of 64 KiB-8 MiB (2.49 GiB for N = 1500),
# computed on four threads with temporaries of their own size, read once
# ("new") and then all again ("again"). From snag footprint-releas-f86728a4's
# repro; todo 1qwofx4 holds the end footprint against the 80 % target with it.
#
#   DYNAMICOBJECTS_PROCESS_BUDGET_BYTES=<bytes> julia --threads=4,1 --project=<env> footprint_pod_repro.jl <N>
#
# Readings use the footprint the budget reads. `settled` is read after the
# wait for freed pages to leave (macOS) once a pass ends; `final` after a full
# collection and the page return.
using DynamicObjects
const DO = DynamicObjects
const GiB = 1024^3
footprint() = something(DO._process_memory_bytes(), 0)
gib(x) = round(x / GiB; digits=2)
# macOS returns freed memory seconds after a collection (todo 13yh0pi): wait
# as long before a settled reading, whichever DynamicObjects runs.
const SETTLE_S = Sys.isapple() ? 10.0 : 0.0

# 64 KiB .. 8 MiB, log-uniform and deterministic per index
item_bytes(i) = round(Int, 64 * 1024 * exp(log(128) * ((hash(i) % 10007) / 10007)))

const RUNS = Threads.Atomic{Int}(0)
function body(i)
    Threads.atomic_add!(RUNS, 1)
    n = item_bytes(i) ÷ 8
    # Temporaries of the result's order of size, as a simulation would make.
    s = 0.0
    for k in 1:3
        tmp = rand(max(1, n ÷ 2))
        s += tmp[1]
    end
    fill(Float64(i) + 0 * s, n)
end

@dynamicstruct struct Store
    item(i::Int) = body(i)
end

function read_all!(store, n)
    @sync for t in 1:4
        Threads.@spawn for i in t:4:n
            v = store.item(i)
            v[1] == Float64(i) || error("wrong value for $i")
        end
    end
end

function trigger(n)
    store = Store()
    peak = Threads.Atomic{Int}(0)
    done = Threads.Atomic{Bool}(false)
    sampler = Threads.@spawn :interactive while !done[]
        r = footprint()
        r > peak[] && (peak[] = r)
        sleep(0.02)
    end
    budget = DO._PROCESS_BUDGET[]
    println("budget\t$(gib(budget))\ttarget\t$(gib(budget - budget ÷ 5))\theap_hint\t$(DO._HEAP_HINT[])\tN\t$n\tresult_gib\t$(gib(sum(item_bytes, 1:n)))\tsettle_s\t$SETTLE_S")
    for pass in ("new", "again")
        peak[] = footprint()
        runs0 = RUNS[]
        s0 = memo_retention_stats()
        full0 = Base.gc_num().full_sweep
        t = @elapsed read_all!(store, n)
        s1 = memo_retention_stats()
        sleep(SETTLE_S)
        println(join(["pass=$pass", "seconds=$(round(t; digits=2))", "body_runs=$(RUNS[] - runs0)",
                      "released=$(s1.memory + s1.disk - s0.memory - s0.disk)",
                      "full_sweeps=$(Base.gc_num().full_sweep - full0)",
                      "do_collections=$(s1.full_collections - s0.full_collections)",
                      "peak=$(gib(peak[]))", "end=$(gib(s1.process_memory_bytes))",
                      "settled=$(gib(footprint()))", "live_heap=$(gib(s1.live_heap_bytes))"], "\t"))
    end
    done[] = true
    wait(sampler)
    GC.gc(true)
    DO._return_free_memory!()
    sleep(SETTLE_S)
    println("final\tafter_gc=$(gib(footprint()))\tcached_entries=$(count(_ -> true, mem_cache_entries(store)))")
end

trigger(parse(Int, only(ARGS)))
