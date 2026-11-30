using Test, DynamicObjects
const DO = DynamicObjects
const MiB = 1024^2

mutable struct BufferResult
    data::Vector{UInt8}
    lock::ReentrantLock
end
DO.memo_native_bytes(::BufferResult) = missing
@dynamicstruct struct BufferStore
    item(i) = BufferResult(fill(UInt8(mod(i, 251)), 128 * 1024), ReentrantLock())
end

@testset "warm cache hits reclaim opaque Julia results after a burst" begin
    DO._PROCESS_BUDGET[] = 0
    DO._HEAP_HINT[] = 16 * 1024MiB
    store = BufferStore()
    item = store.item
    foreach(item, 1:512)
    hot = item(512)
    GC.gc(true)
    live = DO._collected_heap_bytes()
    # Relative to this process's warmed runtime, require 16 MiB of relief.
    # Even a complete first probe can reclaim only 2 MiB of these buffers.
    trigger = live - 16MiB
    DO._HEAP_HINT[] = fld(10 * trigger, 9)
    before = memo_retention_stats()
    # Hosted CI (Julia 1.13.4) has stopped after the first 16-entry probe, which
    # 90 local runs did not reproduce (todo 1igpjv0): keep the release state as
    # it changes, and print it if the wait times out.
    m = DO._HEAP_MEASURE
    trace = String[]
    function observe!()
        n = Base.gc_num()
        state = string("live=", m.live, " pending=", m.pending, " batch=", m.batch, " delay_ns=", m.delay_ns,
                       " waiting=", m.check_after > time_ns(), " released=", DO._MEMO_EVICTED[].memory - before.memory,
                       " do_collections=", DO._FULL_COLLECTIONS[], " gc_pause=", n.pause, " gc_full=", n.full_sweep,
                       " trimming=", DO._TRIMMING_MEMOS[])
        isempty(trace) || last(trace) != state || return
        length(trace) < 80 && push!(trace, state)
    end
    result = timedwait(20; pollint=0.07) do
        item(512)
        observe!()
        DO._collected_heap_bytes() < trigger
    end
    result == :ok || @info("Heap release stalled; its state at each change", trigger, hint = DO._HEAP_HINT[],
                           collected = DO._collected_heap_bytes(), threads = Threads.nthreads(),
                           trace = Text(join(trace, "\n")))
    @test result == :ok
    @test item(512) === hot
    after = memo_retention_stats()
    @test after.memory - before.memory > 16
    @test after.estimated_native_bytes == before.estimated_native_bytes
    @test after.estimated_payload_bytes == before.estimated_payload_bytes
    @test after.unknown_native_slots > before.unknown_native_slots
end

# Hosted CI on Julia 1.13.4 (run 46477021927) stalled with the last
# measurement above the trigger: the fixture's own full collection had been
# taken as a measurement under the earlier, larger hint, and the rule "wait
# until the estimate is a tenth of the hint above the last measurement" held
# every probe while nothing grew. That rule is for a measurement that found no
# pressure; one above the trigger is measured again.
@testset "a last measurement above the trigger does not hold the next probe" begin
    DO._PROCESS_BUDGET[] = 0
    DO._HEAP_HINT[] = 16 * 1024MiB
    store = BufferStore()
    item = store.item
    foreach(item, 1:512)
    item(512)
    GC.gc(true)
    live = DO._collected_heap_bytes()
    trigger = live - 16MiB
    DO._HEAP_HINT[] = fld(10 * trigger, 9)
    m = DO._HEAP_MEASURE
    m.live, m.pending, m.check_after, m.delay_ns = live, nothing, 0, 0
    before = memo_retention_stats()
    @test timedwait(20; pollint=0.07) do
        item(512)
        DO._collected_heap_bytes() < trigger
    end == :ok
    @test memo_retention_stats().memory - before.memory > 16
end
DO._HEAP_HINT[] = 0

@testset "a skipped collection supplies no heap measurement" begin
    before = DO._FULL_COLLECTIONS[]
    enabled = GC.enable(false)
    try
        @test DO._measure_heap!() === nothing
        @test DO._HEAP_MEASURE.pending === nothing
        @test DO._FULL_COLLECTIONS[] == before
    finally
        GC.enable(enabled)
    end
end
