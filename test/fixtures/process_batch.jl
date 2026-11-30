using Test, DynamicObjects
const DO = DynamicObjects
const MiB = 1024^2

# Footprint readings are scripted: the sample, the reading after the measuring
# collection that decides the batch, and the reading after the batch's own
# collection. An indexed read checks pressure twice (the property, then its
# entry); when the first check outlasts the sampling interval, the second finds
# no reading.
const readings = Union{Int,Nothing}[]
@eval DO _process_memory_bytes() = isempty(Main.readings) ? nothing : popfirst!(Main.readings)
# The scripts stand for a footprint that follows releases, as it does where
# glibc returns freed pages; nothing real is freed to return here.
@eval DO _footprint_follows_releases() = true
@eval DO _return_free_memory!() = nothing
# Readings show a release at once, as after glibc's trim; the last testsets
# cover pages that leave late, as on macOS.
@eval DO _footprint_settle_ns() = UInt64(0)

# A rebuildable native result whose size its producer does not know.
mutable struct Opaque end
DO.memo_native_bytes(::Opaque) = missing

@dynamicstruct struct BatchStore
    item(i) = zeros(UInt8, MiB)
    handle(i) = Opaque()
end

function check!(hit, samples...)
    append!(readings, samples)
    DO._NEXT_MEMO_CHECK[] = DO._NEXT_PROCESS_CHECK[] = 0
    hit()
    @test isempty(readings)
    DO._NEXT_PROCESS_CHECK[] = typemax(UInt64)
end
releases() = DO._MEMO_EVICTED[].memory

@testset "a footprint batch covers the excess when the cold cache can" begin
    @test DO._PROCESS_BATCH[] == 1024
    DO._PROCESS_BUDGET[] = 100MiB  # pressure starts at 90, target is 80
    DO._NEXT_PROCESS_CHECK[] = typemax(UInt64)

    # Results without an estimate stop a batch after 16, also in a batch the
    # cold results' estimates (99 MiB) could size to the 30 MiB excess.
    let store = BatchStore()
        for i in 1:40
            store.handle(i)
        end
        for i in 1:100
            store.item(i)
        end
        check!(() -> store.item(100), 110MiB, 110MiB, 79MiB)
        @test releases() == 16
        @test DO._MEMO_EVICTED[].unknown_native_slots == 16
        clear_mem_caches!(store)  # leave no colder results for the cases below
    end
    GC.gc(true)  # the next publications sweep those results' tickets

    store = BatchStore()
    for i in 1:100
        store.item(i)
    end
    hit() = store.item(100)

    # 60 MiB over the target: the 60 coldest one-MiB results, then one collection.
    before = releases()
    check!(hit, 140MiB, 140MiB, 79MiB)
    @test releases() - before == 60
    @test DO._PROCESS_RETRY.delay_ns == 0

    # 500 MiB over, beyond the 39 MiB the cold results hold, as for memory the
    # cache does not own: the batch stays at 16 and the backoff protects the rest.
    before = releases()
    check!(hit, 580MiB, 580MiB, 79MiB)
    @test releases() - before == 16

    # A sized batch never releases more than _PROCESS_BATCH[] results.
    DO._PROCESS_BATCH[] = 20
    for i in 101:200
        store.item(i)
    end
    before = releases()
    check!(hit, 130MiB, 130MiB, 79MiB)
    @test releases() - before == 20
    DO._PROCESS_BATCH[] = 1024
end

collections() = DO._FULL_COLLECTIONS[]

@testset "a footprint batch is decided on the footprint a collection leaves" begin
    DO._PROCESS_BUDGET[] = 100MiB
    store = BatchStore()
    for i in 1:200
        store.item(i)
    end
    hit() = store.item(200)
    retry = DO._PROCESS_RETRY

    # The sample's 220 MiB excess is beyond the 199 MiB of cold results and
    # would keep the batch at 16. Garbage made most of it: the footprint the
    # collection leaves is 60 MiB over the target, which the cold results cover.
    before, n = releases(), collections()
    check!(hit, 300MiB, 140MiB, 79MiB)
    @test releases() - before == 60
    @test collections() - n == 2  # one to decide, one after the batch
    @test retry.measured == 79MiB

    # Below the trigger, a sample takes no collection.
    n = collections()
    check!(hit, 88MiB)
    @test collections() == n

    # Over the trigger but only garbage: one collection, no release.
    before, n = releases(), collections()
    check!(hit, 95MiB, 85MiB)
    @test releases() == before && collections() - n == 1
    @test retry.measured == 85MiB

    # Within a tenth of the budget of that reading, it stands: no collection.
    check!(hit, 93MiB)
    @test releases() == before && collections() - n == 1

    # A batch that leaves the footprint over the trigger: its post-batch
    # reading decides the next one, which needs only its own collection.
    check!(hit, 200MiB, 120MiB, 95MiB)
    @test releases() - before == 40
    @test retry.delay_ns == 0
    n = collections()
    check!(hit, 100MiB, 79MiB)
    @test releases() - before == 55
    @test collections() - n == 1

    # A heap measurement in the same check serves as the collection.
    DO._NEXT_PROCESS_CHECK[] = 0
    append!(readings, (150MiB, 130MiB))
    n = collections()
    @test DO._sample_process_excess!(100MiB, time_ns(), true) == 50MiB
    @test isempty(readings) && collections() == n
    DO._NEXT_PROCESS_CHECK[] = typemax(UInt64)

    # During the backoff after a fruitless batch, a sample takes no collection.
    check!(hit, 580MiB, 580MiB, 575MiB)
    @test retry.delay_ns == 5_000_000_000
    n = collections()
    check!(hit, 580MiB)
    @test collections() == n
    check!(hit, 85MiB)  # below the trigger: the episode ends
    @test retry.delay_ns == 0
end

# Every entry of a cache shares its lock. A sized batch that stops at an entry
# another task holds is finished at the next check, and only then collected and
# judged, against the excess it was decided on.
@testset "a sized batch that a busy entry stopped is finished at the next check" begin
    DO._PROCESS_BUDGET[] = 100MiB
    store = BatchStore()
    for i in 1:200
        store.item(i)
    end
    retry = DO._PROCESS_RETRY
    retry.measured = 0
    cache_lock = last(DO._MEMO_RECENT).second.value.lock  # this store's newest entry
    held, done = Channel{Nothing}(1), Channel{Nothing}(1)
    holder = Threads.@spawn begin
        lock(cache_lock)
        put!(held, nothing)
        take!(done)
        unlock(cache_lock)
    end
    take!(held)
    before, n = releases(), collections()
    append!(readings, (140MiB, 140MiB))
    DO._NEXT_MEMO_CHECK[] = DO._NEXT_PROCESS_CHECK[] = 0
    DO._check_memo_pressure!()
    @test isempty(readings)
    @test releases() == before && collections() - n == 1  # the measuring collection only
    @test retry.unreleased == retry.decided == 60MiB && retry.delay_ns == 0
    put!(done, nothing)
    wait(holder)

    # The next check finishes it on the same decision, then reads its relief.
    append!(readings, (140MiB, 79MiB))
    DO._NEXT_MEMO_CHECK[] = DO._NEXT_PROCESS_CHECK[] = 0
    DO._check_memo_pressure!()
    @test isempty(readings)
    @test releases() - before == 60 && collections() - n == 2
    @test retry.unreleased == retry.decided == 0 && retry.delay_ns == 0
    @test retry.measured == 79MiB
    DO._NEXT_PROCESS_CHECK[] = typemax(UInt64)
end

# Results that other tasks publish while a sized batch runs show in the reading
# after it. They say nothing about what the release freed, so its relief is
# judged net of them. An unsized batch, which a cache that cannot reach the
# target releases, is judged on the reading alone and backs off.
@testset "a sized batch's relief is judged net of concurrent publications" begin
    retry = DO._PROCESS_RETRY
    DO._reset_process_retry!()
    # 60 MiB over the target; 70 MiB published meanwhile left the reading at
    # 70 MiB over it, though the batch freed its 60 MiB.
    retry.published = DO._MEMO_PUBLISHED[]
    DO._MEMO_PUBLISHED[] += 70MiB
    DO._record_process_relief!(60MiB, 150MiB, 100MiB, time_ns())
    @test retry.delay_ns == 0 && retry.published == -1
    DO._reset_process_retry!()
    DO._MEMO_PUBLISHED[] += 70MiB
    DO._record_process_relief!(60MiB, 150MiB, 100MiB, time_ns())
    @test retry.delay_ns == 5_000_000_000
    DO._reset_process_retry!()
end

# Where freed pages leave some seconds after the collection (macOS), a batch is
# decided on the sample, and its relief is read on the first sample once it
# has settled. No footprint batch starts meanwhile.
@eval DO _footprint_settle_ns() = UInt64(10_000_000_000)
@testset "where freed pages leave late, a batch's relief is read once it settles" begin
    DO._PROCESS_BUDGET[] = 100MiB
    store = BatchStore()
    for i in 1:200
        store.item(i)
    end
    hit() = store.item(200)
    retry = DO._PROCESS_RETRY
    retry.measured = 0

    # No collection decides the batch, and none follows it but its own.
    before, n = releases(), collections()
    check!(hit, 140MiB)
    @test releases() - before == 60
    @test collections() - n == 1
    @test retry.settling == 60MiB

    # While it settles, samples start no batch.
    check!(hit, 140MiB)
    @test releases() - before == 60 && collections() - n == 1

    # Settled: the reading shows 45 of the 60 MiB freed, and the remaining
    # 15 MiB over the target decide the next batch.
    retry.settled_at = 0
    check!(hit, 95MiB)
    @test releases() - before == 75
    @test retry.delay_ns == 0 && retry.settling == 15MiB

    # A settled reading that shows no relief backs off.
    retry.settled_at = 0
    check!(hit, 95MiB)
    @test releases() - before == 75
    @test retry.delay_ns == 5_000_000_000 && retry.settling == 0

    # Dropping below the trigger ends the episode, also while a batch settles.
    check!(hit, 85MiB)
    @test retry.delay_ns == 0
    retry.settling, retry.settled_at = 1, typemax(UInt64)
    check!(hit, 85MiB)
    @test retry.settling == 0
end
@eval DO _footprint_settle_ns() = UInt64(0)

# Where the reading after a collection is not known to show what a release
# freed, a coverable excess keeps the 16-result batch, decided on the sample.
@eval DO _footprint_follows_releases() = false
@testset "no sized batch where the footprint does not follow releases" begin
    store = BatchStore()
    for i in 1:100
        store.item(i)
    end
    before = releases()
    check!(() -> store.item(100), 140MiB, 79MiB)
    @test releases() - before == 16
    DO._PROCESS_BUDGET[] = 0
end
