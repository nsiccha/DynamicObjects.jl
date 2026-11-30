# Does memory that Julia frees leave the process footprint that the process
# budget reads (`phys_footprint` on macOS), with or without
# `malloc_zone_pressure_relief`? DynamicObjects sizes footprint batches only
# where it does (`_footprint_follows_releases`, todo 13yh0pi).
#
# `macos_footprint_release.sh` runs one process per allocation class, so every
# class starts from a fresh allocator. Linux runs it as a rehearsal, with
# glibc's `malloc_trim` standing in for the relief call.
#
#   julia -t 4 macos_footprint_release.jl <DynamicObjects src dir> <class> [total MiB]
#   julia macos_footprint_release.jl <DynamicObjects src dir> summary <results file>
#
# `macos_footprint_followup.sh` adds readings at delays after the collection
# (`delayed <class> <total MiB>`), the time each libmalloc switch costs
# (`churn <rounds>`, `temporaries <n>`) and their summary
# (`followup <results file> <repeats>`).
const MiB = 1024^2
# The reader the budget uses, from the same commit as this probe.
include(joinpath(ARGS[1], "process_memory.jl"))
_init_malloc_trim!()

const LABEL = get(ENV, "PROBE_ENV_LABEL", "default")

struct MallocStatistics
    blocks_in_use::Cuint
    size_in_use::Csize_t
    max_size_in_use::Csize_t
    size_allocated::Csize_t
end

# Bytes malloc hands out and bytes its zones hold, summed over all zones.
function zone_bytes()
    Sys.isapple() || return (-1, -1)
    s = Ref{MallocStatistics}()
    ccall(:malloc_zone_statistics, Cvoid, (Ptr{Cvoid}, Ref{MallocStatistics}), C_NULL, s)
    (Int(s[].size_in_use), Int(s[].size_allocated))
end

# The call DynamicObjects would make after a footprint collection on macOS.
function relieve!()
    Sys.isapple() || (_return_free_memory!(); return -1)
    Int(ccall(:malloc_zone_pressure_relief, Csize_t, (Ptr{Cvoid}, Csize_t), C_NULL, 0))
end

function report(class, phase, extra="")
    footprint = something(_process_memory_bytes(), -1)
    in_use, allocated = zone_bytes()
    println(join(("RESULT", class, LABEL, phase, footprint, in_use, allocated,
                  Base.gc_live_bytes(), extra), '\t'))
    flush(stdout)
end

collect_all!() = (GC.gc(true); GC.gc(true); nothing)

# `pool` arrays live in Julia's own pages, `big12k` arrays are inline big
# objects, the others own malloc'd data.
const FIXED = Dict("pool" => 512, "big12k" => 12 * 1024, "m64k" => 64 * 1024,
                   "m1m" => MiB, "m8m" => 8MiB, "m64m" => 64MiB)

function class_sizes(class, total)
    haskey(FIXED, class) && return fill(FIXED[class], max(1, total ÷ FIXED[class]))
    class == "mixed" || error("unknown class $class")
    # Log-uniform from 64 KiB to 8 MiB, from a fixed xorshift sequence.
    sizes = Int[]
    state = 0x9e3779b97f4a7c15
    lo, hi = log(64 * 1024), log(8MiB)
    allocated = 0
    while allocated < total
        state ⊻= state << 13
        state ⊻= state >> 7
        state ⊻= state << 17
        push!(sizes, round(Int, exp(lo + (state >> 11) / 2.0^53 * (hi - lo))))
        allocated += last(sizes)
    end
    sizes
end

# Every thread allocates and writes its own share.
function allocate(sizes)
    nt = Threads.nthreads()
    chunks = [Any[] for _ in 1:nt]
    Threads.@threads :static for t in 1:nt
        chunk = chunks[t]
        for i in t:nt:length(sizes)
            a = Vector{UInt8}(undef, sizes[i])
            fill!(a, 0x01)
            push!(chunk, a)
        end
    end
    chunks
end

# Keep every `keep_every`-th array (none for 0), interleaved with the freed ones.
function drop!(chunks, keep_every)
    for chunk in chunks, i in eachindex(chunk)
        keep_every > 0 && i % keep_every == 0 || (chunk[i] = nothing)
    end
end

function probe(class, total)
    sizes = class_sizes(class, total)
    warm = allocate(sizes[1:min(end, 4)])  # compile before the baseline
    drop!(warm, 0)
    collect_all!()
    relieve!()
    report(class, "base", "arrays=$(length(sizes)) bytes=$(sum(sizes)) threads=$(Threads.nthreads())")
    chunks = allocate(sizes)
    report(class, "peak")
    drop!(chunks, 10)
    collect_all!()
    report(class, "gc90")
    sleep(2)
    report(class, "gc90_wait2s")
    report(class, "relief90", "relief_returned=$(relieve!())")
    drop!(chunks, 0)
    collect_all!()
    report(class, "gc100")
    report(class, "relief100", "relief_returned=$(relieve!())")
end

# How long freed memory takes to leave the footprint, and whether what stays
# is bounded: readings at fixed delays after the collection.
const DELAYS = Tuple(parse.(Int, split(get(ENV, "PROBE_DELAYS", "0,1,2,5,10,30"), ',')))
function delayed(class, total)
    sizes = class_sizes(class, total)
    warm = allocate(sizes[1:min(end, 4)])
    drop!(warm, 0)
    collect_all!()
    report(class, "base", "arrays=$(length(sizes)) bytes=$(sum(sizes)) threads=$(Threads.nthreads())")
    chunks = allocate(sizes)
    report(class, "peak")
    for (keep, label) in ((10, "gc90"), (0, "gc100"))
        drop!(chunks, keep)
        collect_all!()
        t0 = time()
        for d in DELAYS
            sleep(max(0, t0 + d - time()))
            report(class, "$(label)_$(d)s")
        end
    end
end

# What a switch costs: allocation churn of mixed 64 KiB-8 MiB arrays on four
# threads, collected by Julia as it goes, and short-lived temporaries of a
# numerical loop.
function churn(rounds)
    sizes = class_sizes("mixed", 512MiB)
    allocate(sizes[1:4]); collect_all!()
    g0 = Base.gc_num()
    t = @elapsed for _ in 1:rounds
        chunks = allocate(sizes)
        drop!(chunks, 0)
    end
    g1 = Base.gc_num()
    report("churn", "end", "seconds=$(round(t; digits=3)) gc_seconds=$(round((g1.total_time - g0.total_time) / 1e9; digits=3)) rounds=$rounds")
end
function temporaries(n)
    s = Threads.Atomic{Float64}(0.0)
    t = @elapsed Threads.@threads :static for k in 1:4
        acc = 0.0
        for i in 1:n
            x = fill(Float64(i), 8192 << (i % 6))  # 64 KiB to 2 MiB
            y = x .* 2.0
            acc += y[end]
        end
        Threads.atomic_add!(s, acc)
    end
    report("temporaries", "end", "seconds=$(round(t; digits=3)) n=$n checksum=$(s[])")
end

const PROT_RW = Cint(3)
const MAP_PRIVATE_ANON = Cint(Sys.isapple() ? 0x1002 : 0x22)
# Darwin's MADV_FREE_REUSABLE / MADV_FREE_REUSE; Linux rehearses with MADV_DONTNEED.
const MADV_DISCARD = Cint(Sys.isapple() ? 7 : 4)
const MADV_REUSE = Cint(8)

function check_rc(rc, what)
    rc == 0 || error("$what failed: $(Libc.strerror())")
end
touch!(p, n) = ccall(:memset, Ptr{Cvoid}, (Ptr{Cvoid}, Cint, Csize_t), p, 1, n)

# Positive controls for the meter: pages the process hands back directly, and
# malloc blocks freed without Julia.
function control()
    n = 256MiB
    collect_all!()
    relieve!()
    report("control", "base")
    p = ccall(:mmap, Ptr{Cvoid}, (Ptr{Cvoid}, Csize_t, Cint, Cint, Cint, Int64),
              C_NULL, n, PROT_RW, MAP_PRIVATE_ANON, -1, 0)
    p == Ptr{Cvoid}(typemax(UInt)) && error("mmap failed: $(Libc.strerror())")
    touch!(p, n)
    report("control", "mmap_touched")
    check_rc(ccall(:madvise, Cint, (Ptr{Cvoid}, Csize_t, Cint), p, n, MADV_DISCARD), "madvise")
    report("control", "mmap_reusable", Sys.isapple() ? "MADV_FREE_REUSABLE" : "MADV_DONTNEED")
    Sys.isapple() && check_rc(ccall(:madvise, Cint, (Ptr{Cvoid}, Csize_t, Cint), p, n, MADV_REUSE), "madvise")
    touch!(p, n)
    report("control", "mmap_reused_touched")
    check_rc(ccall(:munmap, Cint, (Ptr{Cvoid}, Csize_t), p, n), "munmap")
    report("control", "munmap")
    q = Libc.malloc(n)
    q == C_NULL && error("malloc failed")
    touch!(q, n)
    report("control", "malloc256m_touched")
    Libc.free(q)
    report("control", "malloc256m_freed")
    report("control", "malloc256m_relief", "relief_returned=$(relieve!())")
    blocks = [Libc.malloc(MiB) for _ in 1:256]
    any(==(C_NULL), blocks) && error("malloc failed")
    foreach(b -> touch!(b, MiB), blocks)
    report("control", "malloc1m_touched")
    foreach(Libc.free, blocks)
    report("control", "malloc1m_freed")
    report("control", "malloc1m_relief", "relief_returned=$(relieve!())")
end

const PHASES = ("base", "peak", "gc90", "gc90_wait2s", "relief90", "gc100", "relief100")
const CONTROL_PHASES = ("base", "mmap_touched", "mmap_reusable", "mmap_reused_touched", "munmap",
                        "malloc256m_touched", "malloc256m_freed", "malloc256m_relief",
                        "malloc1m_touched", "malloc1m_freed", "malloc1m_relief")

mib(x) = string(round(Int, x / MiB))

function summary(path)
    runs = Dict{Tuple{String,String},Dict{String,Int}}()
    extra = Dict{Tuple{String,String,String},String}()
    order = Tuple{String,String}[]
    for line in eachline(path)
        startswith(line, "RESULT\t") || continue
        f = split(line, '\t')
        k = (String(f[2]), String(f[3]))
        haskey(runs, k) || (runs[k] = Dict{String,Int}(); push!(order, k))
        runs[k][f[4]] = parse(Int, f[5])
        extra[(k..., String(f[4]))] = String(f[9])
    end
    ok = true
    fail(msg) = (ok = false; println("CHECK FAILED: ", msg))
    returned(k, phase) = replace(get(extra, (k..., phase), ""), "relief_returned=" => "")

    println("\nFootprint above each run's baseline, MiB (90 % of the arrays dropped, then all):\n")
    println("| class | env | peak | after GC | +2 s | after relief (returned) | all dropped | after relief (returned) | verdict |")
    println("|---|---|---|---|---|---|---|---|---|")
    for k in order
        k[1] == "control" && continue
        r = runs[k]
        missing_phases = [p for p in PHASES if !haskey(r, p)]
        isempty(missing_phases) || (fail("$k lacks $(join(missing_phases, ", "))"); continue)
        above(p) = r[p] - r["base"]
        grown = above("peak")
        grown > 0 || (fail("$k: the footprint did not grow ($(mib(grown)) MiB)"); continue)
        kept(p) = above(p) / grown
        verdict = kept("gc90") <= 0.3 ? "follows" :
                  kept("relief90") <= 0.3 ? "follows after relief" :
                  "stays ($(round(Int, 100kept("relief90"))) % of the peak kept)"
        println("| ", join((k..., mib(grown), mib(above("gc90")), mib(above("gc90_wait2s")),
                            "$(mib(above("relief90"))) ($(mib(parse(Int, returned(k, "relief90")))))",
                            mib(above("gc100")),
                            "$(mib(above("relief100"))) ($(mib(parse(Int, returned(k, "relief100")))))",
                            verdict), " | "), " |")
        println("VERDICT\t", k[1], "\t", k[2], "\t", verdict)
    end

    println("\nControls, footprint above baseline, MiB:\n")
    println("| env | mmap 256 MiB touched | discarded | reused | unmapped | malloc 256 MiB | freed | relief (returned) | 256 × malloc 1 MiB | freed | relief (returned) |")
    println("|---|---|---|---|---|---|---|---|---|---|---|")
    for k in order
        k[1] == "control" || continue
        r = runs[k]
        missing_phases = [p for p in CONTROL_PHASES if !haskey(r, p)]
        isempty(missing_phases) || (fail("$k lacks $(join(missing_phases, ", "))"); continue)
        above(p) = r[p] - r["base"]
        cells = String[k[2]]
        for p in CONTROL_PHASES[2:end]
            cell = mib(above(p))
            endswith(p, "relief") && (cell *= " ($(mib(parse(Int, returned(k, p)))))")
            push!(cells, cell)
        end
        println("| ", join(cells, " | "), " |")
        # The meter must see touched pages arrive and directly discarded pages leave.
        above("mmap_touched") >= 0.9 * 256MiB ||
            fail("$k: 256 MiB of touched pages raised the footprint by only $(mib(above("mmap_touched"))) MiB")
        r["mmap_touched"] - r["mmap_reusable"] >= 0.9 * 256MiB ||
            fail("$k: discarding 256 MiB lowered the footprint by only $(mib(r["mmap_touched"] - r["mmap_reusable"])) MiB")
        r["mmap_reused_touched"] - r["munmap"] >= 0.9 * 256MiB ||
            fail("$k: unmapping 256 MiB lowered the footprint by only $(mib(r["mmap_reused_touched"] - r["munmap"])) MiB")
    end
    any(k -> k[1] == "control", order) || fail("no control run")
    count(k -> k[1] != "control", order) > 0 || fail("no class run")
    println(ok ? "\nCHECK ok: every run measured every phase, and the meter followed directly discarded pages" :
                 "\nCHECK FAILED: see above")
    ok
end

median(xs) = (s = sort(xs); n = length(s); isodd(n) ? s[(n + 1) ÷ 2] : (s[n ÷ 2] + s[n ÷ 2 + 1]) / 2)

function followup_summary(path, repeats)
    runs = Dict{Tuple{String,String},Dict{String,Int}}()
    order = Tuple{String,String}[]
    costs = Dict{Tuple{String,String},Vector{Tuple{Float64,Float64}}}()
    cost_envs = String[]
    for line in eachline(path)
        startswith(line, "RESULT\t") || continue
        f = split(line, '\t')
        k = (String(f[2]), String(f[3]))
        if k[1] in ("churn", "temporaries")
            kv = Dict(split(x, '=')[1] => split(x, '=')[2] for x in split(f[9]))
            k[2] in cost_envs || push!(cost_envs, k[2])
            push!(get!(costs, k, Tuple{Float64,Float64}[]),
                  (parse(Float64, kv["seconds"]), parse(Float64, get(kv, "gc_seconds", "NaN"))))
            continue
        end
        haskey(runs, k) || (runs[k] = Dict{String,Int}(); push!(order, k))
        runs[k][f[4]] = parse(Int, f[5])
    end
    ok = true
    fail(msg) = (ok = false; println("CHECK FAILED: ", msg))
    phases = ["base"; "peak"; ["$(l)_$(d)s" for l in ("gc90", "gc100") for d in DELAYS]]
    println("\nFootprint above baseline, MiB, at seconds after the collection:\n")
    println("| class | env | peak | ", join(("90 % dropped, $(d) s" for d in DELAYS), " | "), " | ",
            join(("all dropped, $(d) s" for d in DELAYS), " | "), " |")
    println("|---|---|---|", repeat("---|", 2length(DELAYS)))
    for k in order
        r = runs[k]
        missing_phases = [p for p in phases if !haskey(r, p)]
        isempty(missing_phases) || (fail("$k lacks $(join(missing_phases, ", "))"); continue)
        println("| ", join([k...; [mib(r[p] - r["base"]) for p in phases[2:end]]], " | "), " |")
        println("RETAINED\t", k[1], "\t", k[2], "\tpeak=", mib(r["peak"] - r["base"]),
                "\tafter_all_$(last(DELAYS))s=", mib(r["gc100_$(last(DELAYS))s"] - r["base"]))
    end
    println("\nCost of each switch (median of $repeats runs, seconds; garbage-collection seconds in parentheses):\n")
    println("| env | churn: rounds of 512 MiB of mixed arrays | temporaries: 4 threads of 64 KiB–2 MiB arrays |")
    println("|---|---|---|")
    for env in cost_envs
        cells = String[env]
        for w in ("churn", "temporaries")
            xs = get(costs, (w, env), Tuple{Float64,Float64}[])
            length(xs) == repeats || fail("$w under $env ran $(length(xs)) of $repeats times")
            isempty(xs) && (push!(cells, "-"); continue)
            gc = median(last.(xs))
            push!(cells, string(round(median(first.(xs)); digits=2), isnan(gc) ? "" : " ($(round(gc; digits=2)))",
                                " [", join((round(x; digits=2) for x in first.(xs)), ", "), "]"))
        end
        println("| ", join(cells, " | "), " |")
    end
    isempty(order) && fail("no delayed run")
    isempty(costs) && fail("no cost run")
    println(ok ? "\nCHECK ok: every delayed run read every delay, and every cost workload ran $repeats times" :
                 "\nCHECK FAILED: see above")
    ok
end

if ARGS[2] == "summary"
    summary(ARGS[3]) || exit(1)
elseif ARGS[2] == "followup"
    followup_summary(ARGS[3], parse(Int, ARGS[4])) || exit(1)
elseif ARGS[2] == "delayed"
    delayed(ARGS[3], parse(Int, ARGS[4]) * MiB)
elseif ARGS[2] == "churn"
    churn(parse(Int, ARGS[3]))
elseif ARGS[2] == "temporaries"
    temporaries(parse(Int, ARGS[3]))
elseif ARGS[2] == "control"
    control()
else
    probe(ARGS[2], parse(Int, get(ARGS, 3, "1024")) * MiB)
end
