using TestItemRunner

# `DynamicObjects.observe_waits!(f)` tells a layer above, with the outcome and the start and
# end time only, about time a task spends inside DynamicObjects on something other than its
# own code, on that task (or the queued computation's), under its scoped values (snag
# `render-timings-w-893c712e`: a report renderer's timing scope could not label it).
@testmodule WaitObserverFixtures begin
using DynamicObjects
const SV = DynamicObjects.ScopedValues
export SV, TAG, Recorder, recording, observed, GatedJob, DiskJob, MmapJob, QueueJob,
       STARTED, GATE, gate_reset!, settles, waiters, CACHE_BASE

# The scope a test records under; a recorder ignores stretches outside one.
const TAG = SV.ScopedValue{Symbol}(:none)

struct Recorder
    lock::ReentrantLock
    seen::Vector{NamedTuple{(:outcome, :started, :ended, :tag),Tuple{Symbol,Float64,Float64,Symbol}}}
end
Recorder() = Recorder(ReentrantLock(), [])
(r::Recorder)(outcome, started, ended) =
    TAG[] === :none || lock(() -> push!(r.seen, (; outcome, started, ended, tag=TAG[])), r.lock)
observed(r::Recorder) = lock(() -> copy(r.seen), r.lock)

function recording(f)
    r = Recorder()
    DynamicObjects.observe_waits!(r)
    try
        f(r)
    finally
        DynamicObjects.unobserve_waits!(r)
    end
end

const STARTED = Threads.Atomic{Int}(0)
const GATE = Ref(Base.Event())
gate_reset!() = (STARTED[] = 0; GATE[] = Base.Event())
gated(x) = (Threads.atomic_add!(STARTED, 1); wait(GATE[]); x)
settles(f, seconds=60.0) = timedwait(f, seconds; pollint=0.01) === :ok

# How many tasks wait on the in-flight latch of `key` in cache `c`.
waiters(c, key) = lock(c.lock) do
    latch = get(c.computing, key, nothing)
    latch === nothing && return 0
    cnd = latch.condition
    length(isdefined(Base, :waitqueue) ? Base.waitqueue(cnd) : cnd.waitq)
end

const CACHE_BASE = Ref("")

@dynamicstruct struct GatedJob
    slow = gated(1)
    work(x::Int) = gated(x)
end

@dynamicstruct struct DiskJob
    seed::Int
    __cache_base__ = CACHE_BASE[]
    @cached stored = 2seed
end

@dynamicstruct struct MmapJob
    seed::Int
    __cache_base__ = CACHE_BASE[]
    @mmap values::Vector{Float64} = fill(Float64(seed), 3)
end

@dynamicstruct struct QueueJob
    @queued blocker(i::Int) = gated(i)
    @queued item(i::Int) = 10i
end
end

@testitem "wait observers: registering is idempotent, nothing registered costs the gate only, a throwing observer is isolated" setup=[WaitObserverFixtures] tags=[:core] begin
using DynamicObjects
const DO = DynamicObjects
before = length(@atomic DO._WAIT_OBSERVERS.list)
r = Recorder()
@test DO.observe_waits!(r) === r
DO.observe_waits!(r)
@test length(@atomic DO._WAIT_OBSERVERS.list) == before + 1
@test DO._WAITS_OBSERVED[]
@test DO._wait_clock() > 0
DO.unobserve_waits!(r)
@test length(@atomic DO._WAIT_OBSERVERS.list) == before
if before == 0
    @test !DO._WAITS_OBSERVED[]
    @test DO._wait_clock() == 0.0
end

# A throwing observer is logged; the wait completes and the others still hear of it.
gate_reset!()
o = GatedJob()
thrower(outcome, started, ended) = error("observer failure")
recording() do rec
    DO.observe_waits!(thrower)
    try
        computer = Threads.@spawn o.slow
        @test settles(() -> STARTED[] == 1)
        waiter = SV.with(() -> Threads.@spawn(o.slow), TAG => :waiter)
        @test settles(() -> waiters(getfield(o, :cache).cache, :slow) == 1)
        notify(GATE[])
        @test fetch(computer) == fetch(waiter) == 1
        @test [s.outcome for s in observed(rec)] == [:wait]
    finally
        DO.unobserve_waits!(thrower)
    end
end
end

@testitem "wait observers: a read joining another read's computation reports :wait on its own task and scope" setup=[WaitObserverFixtures] tags=[:core] begin
using DynamicObjects
gate_reset!()
o = GatedJob()
recording() do rec
    computer = SV.with(() -> Threads.@spawn(o.slow), TAG => :computer)
    @test settles(() -> STARTED[] == 1)
    before = time()
    waiter = SV.with(() -> Threads.@spawn(o.slow), TAG => :waiter)
    @test settles(() -> waiters(getfield(o, :cache).cache, :slow) == 1)
    sleep(0.1)
    notify(GATE[])
    @test fetch(computer) == fetch(waiter) == 1
    after = time()
    seen = observed(rec)
    @test length(seen) == 1                     # the computing read reports nothing
    s = only(seen)
    @test (s.outcome, s.tag) == (:wait, :waiter)
    @test before <= s.started <= s.ended <= after
    @test s.ended - s.started >= 0.1
    # A hit afterwards waits for nothing.
    SV.with(() -> o.slow, TAG => :hit)
    @test length(observed(rec)) == 1
end
end

@testitem "wait observers: own computations report no :wait; a joining poll's Pending does when fetched" setup=[WaitObserverFixtures] tags=[:core] begin
using DynamicObjects
import DynamicObjects: run!
o = GatedJob()
ip = o.work
recording() do rec
    gate_reset!()
    jobs = Channel{Any}(Inf)
    # A poll that starts the computation through an executor gets its own computation's
    # handle: fetching it is that computation's time, not a wait.
    own = SV.with(() -> memoize!(o.work, 1; fetch=Deferred(d -> put!(jobs, d))), TAG => :own)
    @test own isa Pending && !own.joined
    # A poll that finds it running gets a joining handle, and a hand-made one joins nothing.
    joined = SV.with(() -> memoize!(o.work, 1; fetch=identity), TAG => :joined)
    @test joined isa Pending && joined.joined
    handmade = Pending(own.cache, own.key, nothing)
    fetchers = [SV.with(() -> Threads.@spawn(fetch(p)), TAG => tag)
                for (p, tag) in ((own, :own), (joined, :joined), (handmade, :handmade))]
    runner = Threads.@spawn foreach(run!, jobs)
    @test settles(() -> STARTED[] == 1)
    @test settles(() -> waiters(ip.cache, own.key) == 3)
    notify(GATE[])
    @test all(t -> fetch(t) == 1, fetchers)
    close(jobs); wait(runner)
    seen = observed(rec)
    @test [(s.outcome, s.tag) for s in seen] == [(:wait, :joined)]

    # A blocking first read admitted through `@queued` waits for its own computation: no
    # `:wait` (the queue is off, so no `:queue` either).
    q = QueueJob()
    @test SV.with(() -> q.item(3), TAG => :queued_own) == 30
    @test length(observed(rec)) == 1
end
end

@testitem "wait observers: a queued computation that waited for a slot reports :queue in its requester's scope" setup=[WaitObserverFixtures] tags=[:core] begin
using DynamicObjects
gate_reset!()
DynamicObjects.configure_queue!(; max_running=1)
try
    q = QueueJob()
    recording() do rec
        blocker = SV.with(() -> Threads.@spawn(q.blocker(1)), TAG => :blocker)
        @test settles(() -> STARTED[] == 1)
        enqueued = time()
        waiting = SV.with(() -> Threads.@spawn(q.item(2)), TAG => :waiting)
        @test settles(() -> DynamicObjects.queue_settings().queued == 1)
        sleep(0.1)
        notify(GATE[])
        @test fetch(blocker) == 1
        @test fetch(waiting) == 20
        seen = observed(rec)
        s = only(seen)                          # the blocker took a free slot
        @test (s.outcome, s.tag) == (:queue, :waiting)
        @test enqueued <= s.started <= s.ended <= time()
        @test s.ended - s.started >= 0.1
    end
finally
    DynamicObjects.configure_queue!(; max_running=0)
end
end

@testitem "wait observers: @cached and @mmap entries report :disk_save when written and :disk_load when read" setup=[WaitObserverFixtures] tags=[:core] begin
using DynamicObjects
CACHE_BASE[] = mktempdir()
recording() do rec
    @test SV.with(() -> DiskJob(1).stored, TAG => :writer) == 2
    @test [(s.outcome, s.tag) for s in observed(rec)] == [(:disk_save, :writer)]
    @test SV.with(() -> DiskJob(1).stored, TAG => :reader) == 2   # a new object reads the entry
    @test [(s.outcome, s.tag) for s in observed(rec)][2:end] == [(:disk_load, :reader)]
    @test SV.with(() -> MmapJob(2).values, TAG => :writer) == fill(2.0, 3)
    @test SV.with(() -> MmapJob(2).values, TAG => :reader) == fill(2.0, 3)
    @test [(s.outcome, s.tag) for s in observed(rec)][3:end] == [(:disk_save, :writer), (:disk_load, :reader)]
    @test all(s -> s.started <= s.ended, observed(rec))
end
end

@testitem "wait observers: recorder orders stretches sharing a clock tick" setup=[WorkerFixtures] tags=[:core] begin
using WaitRecorder
dir = mktempdir()
# Force readdir order to put the longer stretch before its zero-length predecessor.
write(joinpath(dir, "a"), join((:disk_load, getpid(), 1.0, 2.0), '\t'))
write(joinpath(dir, "b"), join((:worker_reply, getpid(), 1.0, 1.0), '\t'))
seen = WaitRecorder.records(dir)
@test getproperty.(seen, :outcome) == [:worker_reply, :disk_load]
@test seen[1].ended <= seen[2].started
end

@testitem "wait observers: a worker computation reports its startup, send, reply and disk entry in both processes" setup=[WorkerFixtures] tags=[:workers] begin
using DynamicObjects
using WaitRecorder
const SV = DynamicObjects.ScopedValues
with_worker() do
    root = mktempdir()
    t = Toy(1, root)
    dir = mktempdir()
    cube = SV.with(() -> t.cube(2), WaitRecorder.DIR => dir)
    @test cube.value == 8
    @test cube.pid == worker_pid()
    seen = WaitRecorder.records(dir)
    app = [r.outcome for r in seen if r.pid == getpid()]
    worker = [r.outcome for r in seen if r.pid == cube.pid]
    @test length(app) + length(worker) == length(seen)
    # The cold worker is started and loads packages: its startup splits the send.
    @test :worker_start in app
    @test count(==(:worker_send), app) in (1, 2)
    @test count(==(:worker_reply), app) == 1
    @test count(==(:disk_load), app) == 1      # the entry the worker published, read here
    @test sort(worker) == sort([:worker_send, :disk_save, :worker_reply])
    @test all(r -> r.started <= r.ended, seen)
    # Stretches on the requesting side follow one another, never overlapping.
    ordered = [r for r in seen if r.pid == getpid()]
    @test all(i -> ordered[i].ended <= ordered[i+1].started, 1:length(ordered)-1)

    # Warm: no startup, one send and one reply on each side; a value travels itself.
    rm(dir; recursive=true); mkpath(dir)
    square = SV.with(() -> t.square(3), WaitRecorder.DIR => dir)
    @test square.value == 9
    seen = WaitRecorder.records(dir)
    @test sort([(r.outcome, r.pid == getpid()) for r in seen]) ==
          sort([(:worker_send, true), (:worker_reply, true), (:worker_send, false), (:worker_reply, false)])

    # Outside the scope nothing is recorded, here or in the worker.
    rm(dir; recursive=true); mkpath(dir)
    @test t.square(4).value == 16
    @test isempty(readdir(dir))
end
end
