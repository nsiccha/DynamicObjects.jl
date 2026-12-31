using TestItemRunner

@testitem "workers: heap hints follow the parent unless explicitly overridden" tags=[:core, :workers] begin
# The parent must itself start with each hint: JLOptions describes startup options.
script = joinpath(@__DIR__, "fixtures", "worker_heap_hint.jl")
for hint in (0, 2 * 1024^3)
    # Start from the executable, so the no-hint case cannot inherit a runner's hint.
    flags = hint == 0 ? String[] : ["--heap-size-hint=$hint"]
    cmd = `$(first(Base.julia_cmd().exec)) --startup-file=no --project=$(Base.active_project()) --threads=1,1 $flags $script $hint`
    @test success(cmd)
end
end

# The worker process behind `@queued` (`configure_queue!(; workers=1)`). The toy application
# is a real package, `test/fixtures/workers/WorkerToy`, because the worker loads the package
# that defines the root object's type. Its values carry the computing process's id and a
# per-process computation count; gates are files, which both processes see.
#
# Every item switches the worker off again in `finally`: other files' `@queued` types live in
# test modules, which a worker cannot load.
@testmodule WorkerFixtures begin
const FIXTURES = joinpath(@__DIR__, "fixtures", "workers")
FIXTURES in LOAD_PATH || push!(LOAD_PATH, FIXTURES)
using DynamicObjects
using WorkerToy
export Toy, settled_count, reset_settled!, with_worker, waitfor, worker_pid, settles
export with_watchdog, with_watched_worker

settles(f, seconds=60.0) = timedwait(f, seconds; pollint=0.02) === :ok
waitfor(path, seconds=120.0) = settles(() -> isfile(path), seconds)
worker_pid() = DynamicObjects.worker_status().pid

function with_worker(f)
    DynamicObjects.configure_queue!(; workers=1)
    try
        f()
    finally
        DynamicObjects.configure_queue!(; workers=0)
    end
end

# The next visible warning after Toy.shouts comes from the replacement
# test. Cover that whole interval, including shutdown, with separate bounds.
Base.include(@__MODULE__, joinpath(@__DIR__, "fixtures", "worker_watchdog.jl"))

function with_watched_worker(f, name; kwargs...)
    with_watchdog(name; kwargs...) do checkpoint
        with_worker() do
            try
                f(checkpoint)
            finally
                checkpoint("queue teardown")
            end
        end
    end
end
end

@testitem "workers: bounded event replies preserve order and isolate an abandoned transfer" tags=[:core, :workers] begin
using DynamicObjects, Serialization
const DO = DynamicObjects

# Record the actual bulk reads Julia's deserializer requests from a reply.
struct ReadProbe <: IO
    io::IOBuffer
    reads::Vector{Int}
end
Base.read(p::ReadProbe, ::Type{UInt8}) = read(p.io, UInt8)
function Base.unsafe_read(p::ReadProbe, ptr::Ptr{UInt8}, n::UInt)
    push!(p.reads, n)
    unsafe_read(p.io, ptr, n)
end

conn = DO._WorkerConn(1)
worker = :original
requests = [DO._RemoteRequest(i, "Toy.test($i)") for i in 1:2]
for req in requests
    req.worker = worker
    conn.inflight[req.id] = req
end
events = Channel{Tuple{Int,Symbol,IOBuffer}}(Inf)
queue(id, kind, value) = put!(events, (id, kind, DO._serialized_buffer(value)))
budget = 1024
large = UInt8[mod(i, 251) for i in 1:(3budget + 17)]
queue(1, :progress, :running)
queue(1, :pinned_result, large)
queue(2, :message, reverse(large))
queue(2, :progress_closed, :done)
queue(2, :done, large)

reads = Int[]
orphans = Tuple{Int,Bool}[]
let polls = 0
    while isready(events)
        batch = DO._worker_take_events(events, budget)
        @test sum(part -> length(last(part)), batch) <= budget
        reply = deserialize(ReadProbe(DO._serialized_buffer(batch), reads))
        released = DO._deliver_worker_events!(conn, worker, reply)
        released === nothing || append!(orphans, released)
        polls += 1
        if polls == 1
            @test first.(batch) == [1, 1]
            kind, data = DO._take_worker_event(requests[1].events)
            @test kind === :progress && DO._deserialized(data) === :running
            delete!(conn.inflight, 1)  # requester leaves during its pinned result
        end
    end
    @test polls > 3
end
@test maximum(reads) == budget
@test orphans == [(1, false)]
reason = (worker, ComputeAbandoned("worker stopped", true))
put!(requests[1].events, (:abandoned, reason))
close(requests[1].events)
@test DO._take_worker_event(requests[1].events) === (:abandoned, reason)
@test !isready(requests[1].events)
close(requests[2].events)
for expected in [(:message, reverse(large)), (:progress_closed, :done), (:done, large)]
    kind, data = DO._take_worker_event(requests[2].events)
    @test (kind, DO._deserialized(data)) == expected
end
@test !isready(requests[2].events)

# Tiny events have a header cost even when their payloads fit the byte budget.
for i in 1:(DO._WORKER_REPLY_PARTS + 1)
    queue(i, :log, nothing)
end
first_batch = DO._worker_take_events(events)
@test first.(first_batch) == 1:DO._WORKER_REPLY_PARTS
@test bytesavailable(DO._serialized_buffer(first_batch)) < 64 * 1024
@test only(DO._worker_take_events(events))[1] == DO._WORKER_REPLY_PARTS + 1
end

@testitem "workers: large results warn once at the current queue threshold" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects, WorkerToy
const DO = DynamicObjects
q = DO.job_queue()
previous = q.worker_reply_warn_bytes
other = DO.JobQueue()
@test other.worker_reply_warn_bytes == 64 * 1024^2
@test_throws ArgumentError DO.configure_queue!(other; worker_reply_warn_bytes=-1)
@test_throws ArgumentError DO.configure_queue!(other; worker_reply_warn_bytes=1.5)
label = DO._worker_call(other, :plot, (:a, repeat("界", 32), zeros(500), 4, 5), (; page=2))
@test startswith(label, "JobQueue.plot(:a, ")
@test occursin(repeat("界", 16) * "…", label)
@test occursin("Array(500,), 4, …; page=2)", label)
path, io = mktemp()
n = DO._WORKER_REPLY_BYTES + 17
sizes = Dict{Int,Int}()
try
    redirect_stderr(io) do
        with_worker() do
            t = Toy(2, mktempdir())
            pid = t.square(0).pid
            threshold = bytesavailable(DO._serialized_buffer((pid=pid, bytes=zeros(UInt8, 4096))))
            DO.configure_queue!(; worker_reply_warn_bytes=threshold)
            for k in (4095, 4096, 4097, n)
                r = k == n ? with_compute_scope(() -> t.byte_pattern(k)) : t.byte_pattern(k)
                @test r.pid == pid
                @test length(r.bytes) == k
                sizes[k] = bytesavailable(DO._serialized_buffer(r))
            end
            @test sizes[4096] == threshold
            @test other.worker_reply_warn_bytes == previous
            # A 1 MiB on-disk result sends only its small published-file reference.
            @test length(WorkerToy.RetentionRoot(mktempdir()).saved(1)) == 1024^2
        end
    end
finally
    close(io)
    DO.configure_queue!(; worker_reply_warn_bytes=previous)
end
warnings = split(read(path, String), "DynamicObjects: large worker result")[2:end]
@test length(warnings) == 2
for (record, k) in zip(warnings, (4097, n))
    @test occursin("Toy.byte_pattern($k)", record)
    @test occursin("serialized_bytes = $(sizes[k])", record)
end
end

@testitem "workers: a disconnect identifies only outstanding calls on the lost process" tags=[:core, :workers] begin
using DynamicObjects, Logging
const DO = DynamicObjects
conn = DO._WorkerConn(1)
w = (; handle=(; proc_pid=101))
conn.worker = w
for id in 1:4
    req = DO._RemoteRequest(id, "Toy.item($id)")
    req.worker = id == 4 ? :replacement : w
    conn.inflight[id] = req
end
# One result is partly received, one has no result header, one is complete.
DO._deliver_worker_events!(conn, w, [(1, :done, 0, 20, UInt8[1]), (3, :done, 0, 1, UInt8[2])])
logger = Test.TestLogger()
failure = ComputeAbandoned("test worker exited", true)
with_logger(logger) do
    DO._abandon_inflight!(conn, w, failure)
    DO._abandon_inflight!(conn, w, failure)  # the stop and event pump can both observe the exit
end
@test length(logger.logs) == 2
records = sort!([Dict(r.kwargs) for r in logger.logs]; by=r -> r[:request])
@test [r[:computation] for r in records] == ["Toy.item(1)", "Toy.item(2)"]
@test all(r -> r[:worker] == 101, records)
@test [(r[:event], r[:serialized_bytes]) for r in records] == [(:done, 20), (:unknown, :unknown)]
@test DO._take_worker_event(conn.inflight[1].events) == (:abandoned, (w, failure))
@test DO._take_worker_event(conn.inflight[2].events) == (:abandoned, (w, failure))
@test DO._take_worker_event(conn.inflight[3].events) == (:done, UInt8[2])
@test !isready(conn.inflight[4].events)
end

@testitem "workers: @queued values come back from the worker, memory and disk tier" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
with_worker() do
    root = mktempdir()
    t = Toy(2, root)
    reset_settled!()

    # Memory tier: computed in the worker, serialized back, stored here, settled once.
    r = t.square(3)
    @test r.value == 18
    @test r.pid == worker_pid() != getpid()
    # `property_settled` runs after waiters are released, so a caller can return first.
    @test settles(() -> settled_count(:square) == 1)
    @test t.square(3) === r                     # a hit: no new computation, no new settlement
    sleep(0.2)
    @test settled_count(:square) == 1
    @test DynamicObjects.worker_status().in_flight == 0

    # Cross a Malt reply boundary while another request is live on the same worker.
    slots = DynamicObjects.queue_settings().max_running
    dir = mktempdir()
    DynamicObjects.configure_queue!(; max_running=2)
    peer = try
        pending = memoize!(t.gated, 1; dir, fetch=identity)
        waitfor(joinpath(dir, "started_1_1")) || error("peer did not reach the worker")
        n = DynamicObjects._WORKER_REPLY_BYTES + 17
        large = t.byte_pattern(n)
        @test large.pid == r.pid
        @test large.bytes == UInt8[mod(i, 251) for i in 1:n]
        pending
    finally
        touch(joinpath(dir, "go_1"))
        DynamicObjects.configure_queue!(; max_running=slots)
    end
    @test fetch(peer) == (pid=r.pid, n=1, value=3)

    # Disk tier: the worker publishes the entry; this process loads it from disk.
    c = t.cube(2)
    @test c.value == 16 && c.pid == worker_pid()
    @test isfile(DynamicObjects.get_cache_path(t, :cube, 2))
    @test settles(() -> settled_count(:cube) == 1)
    # A content-equal object reads the same entry; the worker serves it from its warm memo.
    @test Toy(2, root).cube(2) == c

    # An inline child is addressed by its memoized step from the root.
    @test t.child(3).scaled(2) == (pid=worker_pid(), value=12)
    # A DO object a worker computation returns is this process's object at that address.
    kid = Threads.@spawn t.kid(3)
    settles(() -> istaskdone(kid), 30.0) || error("worker child result did not settle")
    @test fetch(kid) === t.child(3)
    # A fresh call goes to the worker too, every time.
    f1, f2 = t.fresh_item(4), t.fresh_item(4)
    @test f1.pid == f2.pid == worker_pid()
    @test f2.n == f1.n + 1
    # A remount view travels with its context.
    @test remount(t; __prefix__="/a").prefixed(1) == (pid=worker_pid(), value="/a1")
    @test remount(t; __prefix__="/b").prefixed(1) == (pid=worker_pid(), value="/b1")

    # A failure in the worker arrives as this property's PropertyComputationError.
    err = try
        t.doomed(1); nothing
    catch e
        e
    end
    @test err isa PropertyComputationError && err.property == :doomed
    @test unwrap_error(err) isa ErrorException && unwrap_error(err).msg == "doomed 1"
    @test occursin("doomed 1", sprint(showerror, err))
    @test DynamicObjects.queue_settings().workers == 1
end
@test DynamicObjects.worker_status() == (; workers=0, running=false, pid=nothing,
    started_at=nothing, in_flight=0, last_message_at=nothing)
end

@testitem "workers: container identities agree for disk, mmap, children and versions" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects, Serialization
using WorkerToy: HashCompiled, HashToy, HashVersioned
const DO = DynamicObjects
data = Dict{String,Any}("k$i" => i for i in 1:30)
sizehint!(data, 1000)
data["matrix"] = reshape(collect(1.0:6.0), 2, 3)'
data["nested"] = Any[(values=Set([:a, :b]),), :pair => Dict(:x => 1, :y => 2)]
io = IOBuffer(); serialize(io, data); seekstart(io)
rebuilt = deserialize(io)
@test isequal(data, rebuilt)

with_worker() do
    dir = mktempdir()
    o = HashToy(HashCompiled("model", data), dir)
    peer = HashToy(HashCompiled("model", rebuilt), dir)
    @test o.__hash__ == peer.__hash__
    status = DO.Treebars.initialize_progress!(:state; description="Hash requester")
    result = DO.fetchindex!(status, o.saved, 2)
    @test result.pid == worker_pid() != getpid()
    @test result.value == 2 + length(data)
    @test result.hash == o.__hash__
    @test result.compiled_hash == o.compiled.__hash__
    @test isfile(DO.get_cache_path(o, :saved, 2))
    @test peer.saved(2) == result

    mapped = o.mapped(2)
    @test mapped == fill(Float64(result.value), 4)
    @test isfile(DO.get_cache_path(o, :mapped, 2))
    @test peer.mapped(2) == mapped
    child_result = o.child(3).saved(4)
    @test child_result == (pid=worker_pid(), value=7 + length(data))
    @test peer.child(3).saved(4) == child_result
    view_result = remount(o; __prefix__="/view").saved(3)
    @test view_result.pid == worker_pid() && view_result.hash == o.__hash__

    # Invalidation addresses the same worker object even after the Dict travelled.
    invalidate!(o.saved, 2)
    again = o.saved(2)
    @test again.n > result.n && again.value == result.value
    @test again.hash == o.__hash__ && again.pid == worker_pid()

    a, b = HashVersioned(data, dir, "v1"), HashVersioned(rebuilt, dir, "v2")
    @test a.__identity_hash__ == b.__identity_hash__
    @test a.__cache_path__ != b.__cache_path__
    @test a.saved(2) == (pid=worker_pid(), revision="v1", value=2 + length(data))
    @test b.saved(2) == (pid=worker_pid(), revision="v2", value=2 + length(data))
    @test HashVersioned(rebuilt, dir, "v1").saved(2) == a.saved(2)
end
end

@testitem "workers: roots that share __hash__ keep their own construction inputs" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy: HashCompiled, HashToy, HashVersionedOwn
const DO = DynamicObjects
with_worker() do
    root = mktempdir()
    # Request context is not identity: these fresh roots share `__hash__`, so the worker
    # used to compute both on the root it built first (snag `fresh-root-worke-beeaa921`).
    a, b = Toy(2, root; __prefix__="/a"), Toy(2, root; __prefix__="/b")
    @test a.__hash__ == b.__hash__
    @test a.prefixed(1) == (pid=worker_pid(), value="/a1")
    @test b.prefixed(1) == (pid=worker_pid(), value="/b1")
    # A content-equal root with the same context finds the worker's warm root; a root
    # with other context computes on its own, as a fresh root does in this process.
    first = a.square(5)
    @test first.pid == worker_pid()
    @test Toy(2, root; __prefix__="/a").square(5) == first
    @test b.square(5).n == first.n + 1
    # A DO object a worker computation returns is this process's object at that address.
    kid = Threads.@spawn b.kid(3)
    settles(() -> istaskdone(kid), 30.0) || error("worker child result did not settle")
    @test fetch(kid) === b.child(3)

    # Cache placement is not identity either: each root publishes under its own base.
    dir_a, dir_b = mktempdir(), mktempdir()
    c1, c2 = Toy(3, root; __cache_base__=dir_a), Toy(3, root; __cache_base__=dir_b)
    @test c1.__hash__ == c2.__hash__
    @test c1.cube(2).value == c2.cube(2).value == 24
    @test startswith(DO.get_cache_path(c2, :cube, 2), dir_b)
    @test isfile(DO.get_cache_path(c1, :cube, 2)) && isfile(DO.get_cache_path(c2, :cube, 2))

    # A declared identity may leave out a fixed field, here the one that places the cache.
    compiled = HashCompiled("model", Dict("k" => 1))
    h1, h2 = HashToy(compiled, dir_a), HashToy(compiled, dir_b)
    @test h1.__hash__ == h2.__hash__
    @test h1.saved(2).value == h2.saved(2).value == 3
    @test isfile(DO.get_cache_path(h1, :saved, 2)) && isfile(DO.get_cache_path(h2, :saved, 2))

    # The same for a version a declared identity leaves out (todo `12fnna6`), and an
    # invalidation reaches the root of its own version.
    data = Dict("k" => 1)
    v1, v2 = HashVersionedOwn(data, dir_a, "v1"), HashVersionedOwn(data, dir_a, "v2")
    @test v1.__hash__ == v2.__hash__ && v1.__cache_path__ != v2.__cache_path__
    @test v1.saved(2) == (pid=worker_pid(), revision="v1", value=3)
    @test v2.saved(2) == (pid=worker_pid(), revision="v2", value=3)
    path = DO.get_cache_path(v2, :saved, 2)
    @test isfile(path)
    invalidate!(v2.saved, 2)
    @test !isfile(path)
    @test v2.saved(2).revision == "v2"
    @test isfile(path)
end
end

@testitem "workers: a remount view's kept construction keyword is the worker root's" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects
with_worker() do
    root = mktempdir()
    # The default of `label` reads the prefix each view rebinds.
    t = Toy(2, root; label="kept")
    view = remount(t; __prefix__="/a")
    @test view.label == "kept"
    # The view's address carries its context only: the keyword travels with the root.
    address = DO._address(view)
    @test keys(address.context) == (:__prefix__,)
    @test address.base.seed.label == "kept"
    @test view.labelled(1) == (pid=worker_pid(), value="kept1")
    @test view.prefixed(1) == (pid=worker_pid(), value="/a1")
    # Without the keyword the worker's view computes the default from its own context.
    @test remount(Toy(2, root); __prefix__="/b").labelled(1) == (pid=worker_pid(), value="/blabel1")
end
end

@testitem "workers: a constructor __hash__ names one directory in both processes" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy: HashVersioned, HashVersionedOwn
const DO = DynamicObjects
with_worker() do
    dir = mktempdir()
    data = Dict("k" => 1)
    # A versioned type with a declared identity, then with the default one. Without the
    # keyword reaching the worker, it would publish elsewhere and the requester's read of
    # the entry would fail: `the two processes do not agree on the cache location`.
    for make in ((; kw...) -> HashVersionedOwn(data, dir, "v1"; kw...),
                 (; kw...) -> HashVersioned(data, dir, "v1"; kw...))
        earlier = make(; __hash__ = "earlier-identity")
        @test earlier.__cache_path__ == joinpath(dir, "earlier-identity", earlier.__version_tag__)
        @test earlier.saved(2) == (pid=worker_pid(), revision="v1", value=3)
        path = DO.get_cache_path(earlier, :saved, 2)
        @test startswith(path, earlier.__cache_path__) && isfile(path)
        @test !isfile(DO.get_cache_path(make(), :saved, 2))
        invalidate!(earlier.saved, 2)
        @test !isfile(path)
    end
end
end

@testitem "workers: the worker keeps a bounded number of request-context objects" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects
with_worker() do
    root, dir = mktempdir(), mktempdir()
    plain = Toy(2, root)
    warm = plain.square(3)
    conn = DO.job_queue().conns[1]
    kept() = DO._remote_fetch(conn, conn.worker, DO._worker_kept_objects)

    # A computation in flight keeps its context-bearing root, however many others pass.
    held = Threads.@spawn Toy(2, root; __prefix__="/held").gated(1; dir)
    @test waitfor(joinpath(dir, "started_1_1"))
    for i in 1:(DO._WORKER_KEEP + 6)
        o = isodd(i) ? Toy(2, root; __prefix__="/p$i") : remount(plain; __prefix__="/p$i")
        @test o.prefixed(i).value == "/p$i$i"
    end
    @test kept().context == DO._WORKER_KEEP
    joined = Threads.@spawn Toy(2, root; __prefix__="/held").gated(1; dir)
    @test settles(() -> DO.worker_status().in_flight == 2)
    touch(joinpath(dir, "go_1"))
    @test fetch(joined) == fetch(held)
    @test !isfile(joinpath(dir, "started_1_2"))

    # An evicted context computes again on a root built anew; a root built from its
    # identity alone is never evicted, so its memo stays warm.
    @test Toy(2, root; __prefix__="/p1").prefixed(1).value == "/p11"
    @test Toy(2, root).square(3) == warm
    @test kept().context <= DO._WORKER_KEEP
    @test kept().pinned == 0
end
end

@testitem "workers: same-key callers share one worker computation" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
with_worker() do
    dir = mktempdir()
    t = Toy(1, mktempdir())
    tasks = [Threads.@spawn t.gated(5; dir) for _ in 1:4]
    @test waitfor(joinpath(dir, "started_5_1"))
    @test DynamicObjects.worker_status().in_flight == 1
    touch(joinpath(dir, "go_5"))
    results = fetch.(tasks)
    @test all(==(results[1]), results)
    @test results[1].n == 1 && results[1].pid == worker_pid()
    @test !isfile(joinpath(dir, "started_5_2"))
end
end

@testitem "workers: an invalidation during a worker computation publishes nothing" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects, WorkerToy
with_worker() do
    dir = mktempdir()
    t = Toy(1, mktempdir())
    reset_settled!()
    p = memoize!(t.gated, 1; dir, fetch=identity)
    @test p isa Pending
    @test waitfor(joinpath(dir, "started_1_1"))
    # The clear retracts this process's computation and, forwarded, the worker's: the
    # worker's first computation stores nothing there either, so the re-resolved access
    # computes again instead of joining it.
    DynamicObjects.clear_cache!(t, :gated)
    touch(joinpath(dir, "go_1"))
    v = fetch(p)
    @test v.n == 2
    @test isfile(joinpath(dir, "started_1_2"))
    @test t.gated(1; dir) === v
    @test settles(() -> settled_count(:gated) == 1)
    sleep(0.2)
    @test settled_count(:gated) == 1

    # The same for one entry of a disk-tier property: both processes drop it, and the
    # recomputed value is published again.
    first_cube = t.cube(3)
    path = DynamicObjects.get_cache_path(t, :cube, 3)
    @test isfile(path)
    invalidate!(t.cube, 3)
    @test !isfile(path)
    second_cube = t.cube(3)
    @test second_cube.n == first_cube.n + 1
    @test isfile(path)

    # Retract an in-flight disk write. Hold the replacement so that an old writer
    # publishing after invalidation cannot be hidden by a new successful write.
    p = memoize!(t.gated_disk, 9; dir, fetch=identity)
    @test waitfor(joinpath(dir, "disk_started_9_1"))
    path = DynamicObjects.get_cache_path(t, :gated_disk, 9; dir)
    invalidate!(t.gated_disk, 9; dir)
    replacement = Threads.@spawn fetch(p)
    touch(joinpath(dir, "disk_go_9_1"))
    @test waitfor(joinpath(dir, "disk_started_9_2"))
    # The old remote request may re-resolve its Pending and join the replacement,
    # so both requests can stay in flight. Wait for the old computing task itself:
    # its publication fence has run, while the replacement remains gated.
    conn = DynamicObjects.job_queue().conns[1]
    @test settles(() -> DynamicObjects._remote_fetch(conn, conn.worker,
        WorkerToy.disk_task_finished, 1))
    @test !isfile(path)
    touch(joinpath(dir, "disk_go_9_2"))
    @test fetch(replacement).n == 2
    @test isfile(path)
    @test settles(() -> settled_count(:gated_disk) == 1)
end
end

@testitem "workers: a dead worker fails its computations with ComputeAbandoned; the next call starts a fresh one" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
with_worker() do
    dir = mktempdir()
    t = Toy(3, mktempdir())
    p = memoize!(t.gated, 7; dir, fetch=identity)
    @test waitfor(joinpath(dir, "started_7_1"))
    pid = worker_pid()
    run(Sys.iswindows() ? `taskkill /F /PID $pid` : `kill -9 $pid`)
    err = try
        fetch(p); nothing
    catch e
        e
    end
    @test err isa ComputeAbandoned && err.started
    # The reason says how the worker ended: a `kill -9` is a `SIGKILL`, which an
    # out-of-memory kill also is, while a crash names its own signal (snag
    # `computeabandoned-90a7dcd7`).
    @test occursin("the worker process (pid $pid) exited while computing it, " *
        (Sys.iswindows() ? "with exit code 1" : "killed by signal 9 (SIGKILL)"), sprint(showerror, err))
    r = t.square(2)
    @test r.value == 12
    @test r.pid == worker_pid() != pid

    # Both requests are running when the queue asks this worker to exit.
    p = memoize!(t.gated, 8; dir, fetch=identity)
    @test waitfor(joinpath(dir, "started_8_1"))
    other = memoize!(t.gated, 9; dir, fetch=identity)
    @test waitfor(joinpath(dir, "started_9_2"))
    old = worker_pid()
    stopped = @elapsed status = DynamicObjects.restart_worker!()
    @test status.running == false
    @test stopped < 15
    for work in (p, other)
        err = try fetch(work); nothing catch e; e end
        @test err isa ComputeAbandoned && err.started
        @test err.reason == "the worker process (pid $old) was stopped, with exit code 0"
    end
    @test settles(() -> DynamicObjects.worker_status().in_flight == 0)
    touch(joinpath(dir, "go_8"))
    @test t.gated(8; dir).pid != old

    # Stop the process without restart_worker!'s fallback notification. Only the
    # event pump can wake this requester, regardless of scheduler timing.
    p = memoize!(t.gated, 10; dir, fetch=identity)
    @test waitfor(joinpath(dir, "started_10_2"))
    conn = DynamicObjects.job_queue().conns[1]
    old = worker_pid()
    @test DynamicObjects._stop_process(conn, conn.worker)
    settles(() -> DynamicObjects._settled(p)) || error("event pump did not abandon the request")
    err = try fetch(p); nothing catch e; e end
    @test err isa ComputeAbandoned && err.started
    @test err.reason == "the worker process (pid $old) was stopped, with exit code 0"
end
end

# snag `a-computeabandon-16f14f1d`: after a worker died, its `ComputeAbandoned` stayed the
# failure of the queued key and of every memo that read it, and every later `@fetch!` /
# `@progress` read or poll replayed it (Bruno: a report embed six hours later).
@testitem "workers: a dead worker's ComputeAbandoned is not replayed to later reads, polls or the memos that failed on it" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
import DynamicObjects.Treebars

@dynamicstruct struct AbandonReader
    t
    "Chains"
    @progress chains(x::Int; dir::String) = @fetch!(__status__, t.gated(x; dir)).value * 10
    "Embed"
    embed(x::Int; dir::String) = @fetch!(__status__, chains(x; dir)) + 1
end

with_worker() do
    dir = mktempdir()
    t = Toy(3, mktempdir())
    h = AbandonReader(t)
    waiting = Threads.@spawn try h.embed(7; dir) catch e; e end
    started = joinpath(dir, "started_7_1")
    @test waitfor(started)
    pid = worker_pid()
    run(Sys.iswindows() ? `taskkill /F /PID $pid` : `kill -9 $pid`)
    err = unwrap_error(fetch(waiting))
    @test err isa ComputeAbandoned && err.started
    @test occursin("(pid $pid) exited while computing it", err.reason)

    # A poll of the dependent computes the chain again, on a new worker. The new
    # process counts its computations from 1 again, so the marker file is the same.
    rm(started)
    p = fetchindex((rv, s) -> rv, h.embed, 7; dir)
    @test p isa Pending
    @test waitfor(started)
    @test worker_pid() != pid
    # A blocking `fetchindex!` read joins that computation.
    blocking = Threads.@spawn fetchindex!(Treebars.initialize_progress!(:state; description="reader"),
                                          h.chains, 7; dir)
    touch(joinpath(dir, "go_7"))
    @test fetch(p) == 101
    @test fetch(blocking) == 100
    @test h.embed(7; dir) == 101
    @test t.gated(7; dir).pid == worker_pid()
end
end

@testitem "workers: the reason a dead worker fails a computation with names its exit code or signal" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
abandoned(f) = try f(); nothing catch e; unwrap_error(e) end
with_worker() do
    t = Toy(4, mktempdir())
    # A crash: `abort()` raises `SIGABRT`, which Julia's handler reports and then re-raises.
    @test t.square(1).pid == worker_pid()
    pid = worker_pid()
    dir = mktempdir()
    other = memoize!(t.gated, 40; dir, fetch=identity)
    @test waitfor(joinpath(dir, "started_40_1"))
    err = abandoned(() -> t.crashes(1))
    @test err isa ComputeAbandoned && err.started
    @test occursin("the worker process (pid $pid) exited while computing it, " *
        (Sys.iswindows() ? "with exit code" : "killed by signal 6 (SIGABRT)"), sprint(showerror, err))
    @test !occursin('\n', err.reason)
    @test abandoned(() -> fetch(other)).worker_stderr === err.worker_stderr
    if Sys.islinux()
        # Julia prints `signal (6): Aborted` or, with the signal's code, `signal 6 (-6): Aborted`.
        @test occursin(r"signal \(?6\b", err.worker_stderr)
        @test occursin("WorkerToy.jl", err.worker_stderr)
        @test endswith(sprint(showerror, err), "\nlast stderr lines of the worker:\n" * err.worker_stderr)
    end
    # An exit: its exit code, and no signal.
    @test t.square(2).pid == worker_pid() != pid
    pid = worker_pid()
    err = abandoned(() -> t.exits(3))
    @test err isa ComputeAbandoned && err.started
    @test occursin("the worker process (pid $pid) exited while computing it, with exit code 3", sprint(showerror, err))
    @test !occursin("WorkerToy.jl", err.worker_stderr)
    replacement = t.square(3)
    @test replacement.value == 36
    # A worker can also exit successfully without the queue asking it to stop.
    err = abandoned(() -> t.exits(0))
    @test err isa ComputeAbandoned && err.started
    @test err.reason == "the worker process (pid $(replacement.pid)) exited while computing it, with exit code 0"
end
end

# Malt's own forwarding stopped reading once the worker was gone: of 200 lines written right
# before a `SIGKILL`, 2 arrived. A crash report is written the same way.
#
# Julia 1.10 on aarch64 macOS sometimes goes silent after "toy stdout only"
# until the 6 h cancel, even with the in-process timeout below. Record the
# last stage outside Julia's test process, including inside the diagnostic.
@testitem "workers: what a worker wrote to stderr before it was killed is all printed here" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects
const STALL_SECONDS = 120.0
outcome(x) = x isa ComputeAbandoned ? "ComputeAbandoned: " * x.reason : repr(x)
pid_of(w) = w isa DO._QueueWorker ? w.handle.proc_pid : w
function report_stall(checkpoint, conn, w, pid, n, lines, call)
    checkpoint("report / worker process")
    println("STALL: Toy.shouts($n) did not return within $STALL_SECONDS s")
    flush(stdout)
    proc = w.handle.proc
    alive = ccall(:kill, Cint, (Cint, Cint), pid, 0) == 0   # also true for an unreaped zombie
    checkpoint("report / worker_status")
    println("  worker_status: ", DO.worker_status())
    checkpoint("report / exit status")
    println("  worker pid $pid exists: $alive; this process's handle: process_exited=",
            process_exited(proc), " exitcode=", proc.exitcode, " termsignal=", proc.termsignal)
    checkpoint("report / stderr reader and captured lines")
    println("  stderr reader finished: ", istaskdone(w.stderr_task), "; toy lines forwarded: ", length(lines()), " of $n")
    # Malt's exit loop polls `isrunning` each second and then fails the calls still waiting for
    # a reply. On 1.10 aarch64 macOS its `sleep` has been woken with an error (Malt #97); an
    # error other than EOFError ends that loop for good, and no call learns of the exit.
    checkpoint("report / Malt replies")
    h = w.handle
    replies = collect(values(h.expected_replies))
    checkpoint("report / Malt.isrunning")
    println("  Malt: isrunning=", DO.Malt.isrunning(h), ", replies awaited=", length(replies),
            ", of them delivered=", count(isready, replies))
    # A worker that dies before acknowledging the request has it sent on to a fresh one.
    checkpoint("report / connection lock and requests")
    state = lock(conn.lock) do
        spawning = conn.spawning === nothing ? nothing : istaskdone(conn.spawning) ? :done : :running
        ["  connection: worker=$(pid_of(conn.worker)) starting=$(pid_of(conn.starting_worker)) " *
         "spawning=$spawning actor queue=$(Base.n_avail(conn.ops))";
         ["  request $(r.id) $(r.call): sent to $(pid_of(r.worker)), settled=$(r.settled), " *
          "unread events=$(Base.n_avail(r.events))" for r in values(conn.inflight)]]
    end
    foreach(println, state)
    flush(stdout)
    if alive && process_running(proc)
        checkpoint("report / worker ps")
        run(ignorestatus(`ps -o pid,ppid,stat,etime,wchan,comm -p $pid`))
        # Native stacks of every worker thread; JIT frames show as addresses.
        checkpoint("report / worker sample")
        Sys.isapple() && run(ignorestatus(`sample $pid 3 -mayDie`))
    end
    # Taken before anything is ended: Malt's exit loop stops by itself once it sees the worker
    # gone. While it still runs it waits in `sleep` under `_exit_loop` (Malt.jl).
    checkpoint("report / test task backtraces")
    println("  this process's tasks, as the stall left them:")
    flush(stdout)
    ccall(:jl_print_task_backtraces, Cvoid, (Cint,), 0)   # to fd 2; 1.10 takes no argument
    checkpoint("report / worker still running")
    if alive && process_running(proc)
        checkpoint("report / kill worker and wait for call")
        println("  ending the worker with SIGKILL")
        kill(proc, Base.SIGKILL)
        recovered = settles(() -> istaskdone(call), 60.0)
        println("  after SIGKILL the call ", recovered ? "returned $(outcome(fetch(call)))" : "still waits")
    end
    # Check whether supplying a missing termination reply releases the call.
    checkpoint("report / call and Malt liveness after worker exit")
    if !istaskdone(call) && !DO.Malt.isrunning(h)
        checkpoint("report / pending replies")
        waiting = filter(!isready, collect(values(h.expected_replies)))
        if isempty(waiting)
            println("  no pending replies on this worker, but the call still waits")
        else
            checkpoint("report / supply missing replies and wait for call")
            foreach(c -> put!(c, DO.Malt.WorkerResult(DO.Malt.MsgType.special_worker_terminated, nothing)), waiting)
            recovered = settles(() -> istaskdone(call), 60.0)
            println("  Malt never answered $(length(waiting)) replies for the exited worker; answered here, the call ",
                    recovered ? "returned $(outcome(fetch(call)))" : "still waits")
        end
    end
    flush(stdout)
end
if Sys.iswindows()
    @test_skip "the toy kills its worker with POSIX kill"
else
    path = tempname()
    with_watched_worker("stderr"; capture=path) do checkpoint
        t = Toy(5, mktempdir())
        checkpoint("initial square")
        @test t.square(1).pid == worker_pid()
        checkpoint("read worker and connection")
        pid = worker_pid()
        conn = only(DO.job_queue().conns)
        w = lock(() -> conn.worker, conn.lock)
        n = 200
        lines() = filter(l -> occursin("toy line", l), readlines(path))
        call = nothing
        checkpoint("open stderr capture for worker $pid")
        returned = open(path, "w") do io
            checkpoint("redirect stderr")
            result = redirect_stderr(io) do
                checkpoint("start shouts")
                call = @async try t.shouts(n); nothing catch e; unwrap_error(e) end
                checkpoint("wait for shouts")
                done = settles(() -> istaskdone(call), STALL_SECONDS)
                checkpoint("wait for stderr lines (call returned=$done)")
                drained = settles(() -> length(lines()) == n, 30.0)
                checkpoint("restore stderr (all lines=$drained)")
                done
            end
            checkpoint("close stderr capture")
            result
        end
        returned || report_stall(checkpoint, conn, w, pid, n, lines, call)
        checkpoint("check call outcome")
        @test returned
        returned || return   # the report above holds what this run can tell
        err = fetch(call)
        @test err isa ComputeAbandoned
        @test occursin("killed by signal 9 (SIGKILL)", sprint(showerror, err))
        @test split(err.worker_stderr, '\n') ==
            ["[earlier worker stderr omitted]"; ["toy line $i of $n" for i in 101:n]]
        checkpoint("read captured lines")
        got = lines()
        @test length(got) == n
        @test got[end] == "[Worker $pid]: toy line $n of $n"
        checkpoint("replacement square")
        @test t.square(2).pid == worker_pid() != pid
    end
end
end

@testitem "workers: stderr excerpts respect the byte budget and existing abandonments print as before" tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects
tail = DO._WorkerStderr()
@test isempty(DO._stderr_excerpt(tail))
DO._record_stderr!(tail, "before the long line")
huge = repeat("🙂", 30_000) * " final frame"
DO._record_stderr!(tail, huge)
DO._record_stderr!(tail, "last line")
excerpt = DO._stderr_excerpt(tail)
@test isvalid(excerpt)
@test sizeof(excerpt) <= 64 * 1024
@test startswith(excerpt, "[earlier worker stderr omitted]\n🙂")
@test endswith(excerpt, " final frame\nlast line")
@test !occursin("before the long line", excerpt)
@test sizeof(only(filter(l -> endswith(l, "final frame"), tail.lines))) <= 64 * 1024
@test ComputeAbandoned("cancelled").worker_stderr == ""
@test sprint(showerror, ComputeAbandoned("cancelled")) ==
    "ComputeAbandoned: the queued compute was abandoned before it started: cancelled"
@test sprint(showerror, ComputeAbandoned("cancelled", true)) ==
    "ComputeAbandoned: the compute was abandoned while it ran: cancelled"
end

@testitem "workers: _exit_status names the terminating signal before the exit code" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
if Sys.iswindows()
    @test_skip "no POSIX signals on Windows"
else
    status = DynamicObjects._exit_status
    with_watchdog("exit status") do checkpoint
        function killed(signal)
            checkpoint("signal $signal")
            # Avoid racing process startup. A sleep sent SIGBUS immediately
            # after launch has slept the full minute and exited normally.
            script = "kill -$signal \$\$"
            status(run(ignorestatus(`sh -c $script`)))
        end
        @test killed(Base.SIGKILL) == "killed by signal 9 (SIGKILL)"
        @test killed(Base.SIGTERM) == "killed by signal 15 (SIGTERM)"
        @test killed(11) == "killed by signal 11 (SIGSEGV)"
        @test killed(Sys.islinux() ? 7 : 10) == "killed by signal $(Sys.islinux() ? 7 : 10) (SIGBUS)"
        @test killed(Sys.islinux() ? 10 : 30) == "killed by signal $(Sys.islinux() ? 10 : 30)"   # SIGUSR1: unnamed
        checkpoint("normal exits")
        @test status(run(ignorestatus(`sh -c "exit 3"`))) == "with exit code 3"
        @test status(run(`true`)) == "with exit code 0"
        checkpoint("still running")
        running = run(`sleep 60`; wait=false)
        try
            @test status(running; timeout=0.1) == "with an unknown exit status"
        finally
            kill(running, Base.SIGKILL)
        end
    end
end
end

@testitem "workers: a replaced worker's computations log to their requesters" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects, Logging
# The records of the gated talking item that reached `logger`, as `x => worker pid`.
talked(logger) = [Dict(r.kwargs)[:x] => Dict(r.kwargs)[:worker] for r in logger.logs
                  if r.message == "gated toy log"]
kill_worker(pid) = run(Sys.iswindows() ? `taskkill /F /PID $pid` : `kill -9 $pid`)
with_watched_worker("requester logs") do checkpoint
    t = Toy(1, mktempdir())
    dir = mktempdir()
    received = []
    DynamicObjects.on_requester_message!(p -> push!(received, p), :toy)
    checkpoint("initial square")
    @test t.square(1).pid == worker_pid()
    if !Sys.iswindows()
        # Hold the worker, so the next request waits in its send, and kill it there. The
        # request never reached it, so it goes to a fresh worker and logs to its requester
        # from there. Its requester used to get `ComputeAbandoned` while the fresh worker
        # computed it for nobody, so a retry joined that computation and received none of
        # its records (snag `worker-log-recor-d660d227`).
        held = worker_pid()
        checkpoint("stop worker $held and wait for in-flight request")
        run(`kill -STOP $held`)
        logger = TestLogger()
        task = Threads.@spawn with_logger(() -> t.gated_talks(1; dir), logger)
        @test settles(() -> DynamicObjects.worker_status().in_flight == 1)
        run(`kill -KILL $held`)
        checkpoint("wait for replacement")
        @test settles(() -> something(worker_pid(), held) != held, 120.0)
        fresh = worker_pid()
        @test waitfor(joinpath(dir, "talking_1_$fresh"))
        touch(joinpath(dir, "talk_go_1"))
        checkpoint("fetch re-sent request")
        @test fetch(task) == 1
        @test talked(logger) == [1 => fresh]
        @test received == [(1, fresh)]
        @test DynamicObjects.worker_status().in_flight == 0
    end

    # A worker killed while it computes fails that computation, after its records arrived.
    # The retry computes on a fresh worker, and its records reach the retry's logger.
    empty!(received)
    old = worker_pid()
    checkpoint("wait for log from worker $old")
    first_logger, retry_logger = TestLogger(), TestLogger()
    task = Threads.@spawn with_logger(() -> t.gated_talks(2; dir), first_logger)
    @test waitfor(joinpath(dir, "talking_2_$old"))
    @test settles(() -> length(received) == 1)
    @test talked(first_logger) == [2 => old]
    kill_worker(old)
    checkpoint("fetch abandoned request")
    err = try
        fetch(task); nothing
    catch e
        unwrap_error(e)
    end
    @test err isa ComputeAbandoned && err.started
    touch(joinpath(dir, "talk_go_2"))
    checkpoint("retry")
    @test with_logger(() -> t.gated_talks(2; dir), retry_logger) == 2
    new = worker_pid()
    @test new != old
    @test talked(retry_logger) == [2 => new]
    @test received == [(2, old), (2, new)]
end
end

@testitem "workers: requester messages, forwarded logs and interrupts" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects, Logging
import DynamicObjects.Treebars
with_worker() do
    t = Toy(1, mktempdir())
    received = []
    DynamicObjects.on_requester_message!(:toy) do payload
        push!(received, payload)
    end
    # Messages and log records arrive in order, before the value, under the requester's logger.
    @test_logs (:info, "toy log") match_mode=:any begin
        @test t.talks(5) == 5
    end
    @test received == [(5, worker_pid()), (6, worker_pid())]

    # In one process the send reaches the handler at once.
    empty!(received)
    DynamicObjects.send_to_requester(:toy, :local)
    @test received == [:local]

    # An interrupt requested on this process's node reaches the worker's.
    dir = mktempdir()
    p = memoize!(t.stoppable, 1; dir, fetch=identity)
    @test waitfor(joinpath(dir, "stoppable_1"))
    node = getstatus(t.stoppable, 1; dir)
    @test node isa Treebars.ProgressNode
    Treebars.request_interrupt!(node)
    @test fetch(p) == (pid=worker_pid(), value=:interrupted)
end
end

@testitem "workers: request-reading bodies stay local; types outside a package are refused" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
@dynamicstruct struct NotInAPackage
    @queued twice(x::Int) = 2x
end
@test_throws ArgumentError DynamicObjects.configure_queue!(; workers=-1)
@test_throws ArgumentError DynamicObjects.configure_queue!(; worker_start=:later)
with_worker() do
    t = Toy(1, mktempdir())
    r = @test_logs (:warn, r"reads the request") match_mode=:any t.reads_request(1)
    @test r.pid == getpid()
    @test t.reads_request(2).pid == getpid()          # warned once per property
    err = try
        NotInAPackage().twice(1); nothing
    catch e
        e
    end
    @test err isa PropertyComputationError
    @test unwrap_error(err) isa ArgumentError
    @test occursin("cannot send `twice` to the worker process", sprint(showerror, err))
end
# Without a worker the same property computes here, as before.
@test NotInAPackage().twice(1) == 2
end

@testitem "workers: a worker's exception reads as it does in one process" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy: ToyFault
failure(f) = try
    f()
    error("expected a failure")
catch e
    e
end
# Wherever the computation throws, a layer above sees its own exception, with its fields.
faults(t) = map((
    () -> t.refused(1),                     # the body of a memoized computation
    () -> t.fresh_refused(2),               # the body of a fresh one
    () -> t.reads_refusal(3),               # a property the body reads
    () -> t.reads_refused(4),               # a `@queued` property the body reads
    () -> t.unmarked_refused(5),            # read by an unmarked property in this process
    () -> fetch(memoize!(t.refused, 6; fetch=identity)),  # polled
)) do read
    inner = unwrap_error(failure(read))
    inner isa ToyFault ? (inner.status, inner.message) : inner
end
expected = ((401, "refused 1"), (402, "fresh refused 2"), (422, "refused by a property"),
    (404, "refused 4"), (405, "refused 5"), (406, "refused 6"))
@test faults(Toy(1, mktempdir())) == expected
with_worker() do
    t = Toy(1, mktempdir())
    @test t.square(1).pid == worker_pid() != getpid()   # the worker path is taken
    @test faults(t) == expected

    # The worker's printout and backtrace stay what the error prints.
    err = failure(() -> t.refused(7))
    @test err isa PropertyComputationError && err.property == :refused
    cause = DynamicObjects._cause_error(err)
    @test cause isa DynamicObjects.RemoteComputationError && cause.pid == worker_pid()
    @test cause.exception === unwrap_error(err)
    text = sprint(showerror, err)
    @test occursin("in worker process $(worker_pid())", text)
    @test occursin("refused 7", text)
    @test occursin("Stacktrace:", text)
    # A failed computation is retried and fails the same way.
    @test unwrap_error(failure(() -> t.refused(7))) isa ToyFault

    # Base's exception types cross too. A rebuilt `MethodError` prints as it does in one
    # process: the world it records is another process's count, so it is not kept.
    inner = unwrap_error(failure(() -> t.wrong_method(1)))
    @test inner isa MethodError
    @test occursin("takes_string", sprint(showerror, inner))
    @test !occursin("too new", sprint(showerror, inner))
    @test unwrap_error(failure(() -> t.wrong_closure(1))) isa MethodError
    # Anything thrown crosses, not only an `Exception`.
    @test unwrap_error(failure(() -> t.throws_string(1))) == "a thrown string"
end
end

@testitem "workers: what cannot cross stays the worker's printout, which says why" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy: BulkyFault
failure(f) = try
    f()
    error("expected a failure")
catch e
    e
end
with_worker() do
    t = Toy(1, mktempdir())
    limit = DynamicObjects._MAX_CARRIED_BYTES
    under = unwrap_error(failure(() -> t.bulky(limit ÷ 2)))
    @test under isa BulkyFault && length(under.payload) == limit ÷ 2

    only_the_worker = Base.PkgId(Base.UUID("f6d9a3c2-1e0b-4c57-8a44-7d2e9b6c1f30"), "WorkerOnlyFault")
    @test !haskey(Base.loaded_modules, only_the_worker)
    for (read, printed, why) in (
        (() -> t.bulky(2limit), "BulkyFault", "serializes to more than 1 MiB"),
        (() -> t.holds_self(1), "MethodError", "holds a DynamicObjects object"),
        (() -> t.holds_task(1), "HoldsTask", "cannot serialize a running Task"),
        (() -> t.worker_only(1), "only the worker knows 1", "WorkerOnlyFault"),
    )
        err = failure(read)
        @test err isa PropertyComputationError
        inner = unwrap_error(err)
        @test inner isa DynamicObjects.RemoteComputationError
        @test inner.exception === nothing && inner.pid == worker_pid()
        @test occursin(printed, inner.message)
        @test occursin("Stacktrace:", inner.message)
        @test occursin("did not reach the requesting process: ", inner.message)
        @test occursin(why, inner.message)
        # The requester does not hold the payload, as an exception or as its printout.
        @test sizeof(inner.message) < limit ÷ 2
    end
    # Reading the failure did not load the package here.
    @test !haskey(Base.loaded_modules, only_the_worker)
end
end

@testitem "workers: the worker's progress tree shows under the requester's node" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy
import DynamicObjects.Treebars
with_worker() do
    t = Toy(4, mktempdir())
    dir = mktempdir()
    for n in (12, 14)   # the first run includes the mirror's first-use compilation
        p = memoize!(t.counted, n; dir, fetch=identity)
        @test waitfor(joinpath(dir, "half_$n"))
        node = getstatus(t.counted, n; dir)
        # The replica rebuilds the worker's tree live under this process's node.
        @test settles(() -> occursin("Steps ($(n ÷ 2)/$n)", Treebars.render_text(node)), 30.0)
        touch(joinpath(dir, "go_$n"))
        @test fetch(p) == n
        text = Treebars.render_text(node)
        @test occursin("✓ Counted item", text)
        @test occursin("✓ Steps ($n/$n)", text)
        conn = DynamicObjects.job_queue().conns[1]
        source_duration = DynamicObjects._remote_fetch(conn, conn.worker,
            WorkerToy.counted_duration, n)
        @test Treebars.duration(node) == source_duration
    end

    # A fresh, progress-threaded call has no cache cell, but its replica still
    # keeps the worker's end time. Delay the requester to expose re-finalization.
    DynamicObjects.on_requester_message!(_ -> sleep(0.15), :counted_end)
    parent = Treebars.prepare_progress!(t.__status__; description="Fresh requester")
    task = Threads.@spawn maybeprogress!(parent, t.counted, 16; dir)
    @test waitfor(joinpath(dir, "half_16"))
    @test settles(() -> occursin("Steps (8/16)", Treebars.render_text(parent)), 30.0)
    node = only(parent.children) # a successful fresh call removes its transient node
    touch(joinpath(dir, "go_16"))
    settles(() -> istaskdone(task), 30.0) || error("fresh worker result did not settle")
    @test fetch(task) == 16
    conn = DynamicObjects.job_queue().conns[1]
    source_duration = DynamicObjects._remote_fetch(conn, conn.worker, WorkerToy.counted_duration, 16)
    @test Treebars.duration(node) == source_duration
    DynamicObjects.on_requester_message!(identity, :counted_end)
end
end

# Worker startup and package loading appear as phases of the computation node.
# Both phases remain visible after completion, in the page's language.
@testitem "workers: starting the worker and loading packages are phases of the computation" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
using WorkerToy
import DynamicObjects.Treebars
# The phases DO wrote on `node`, as a page in `lang` writes them.
waits(node, lang) = [Treebars._note_text(c.impl.message, Treebars.treebar_texts(lang))
                     for c in collect(node.children)
                     if isempty(c.impl.description) && c.impl.message isa Treebars.TreebarNote]
lines(node) = split(Treebars.render_text(node), '\n')
with_worker() do
    t = Toy(5, mktempdir())
    dir = mktempdir()
    # The first computation starts the worker: its node says so while it waits.
    p = memoize!(t.counted, 10; dir, fetch=identity)
    node() = getstatus(t.counted, 10; dir)
    @test settles(() -> (n = node(); n !== nothing &&
        occursin("▶ — Starting the worker process", Treebars.render_text(n))))
    @test waitfor(joinpath(dir, "half_10"))
    touch(joinpath(dir, "go_10"))
    @test fetch(p) == 10
    # Both waits stay, finished, ahead of the worker's own phases. The worker also loads the
    # package of every registered requester scope (HTMXObjects', when a test loaded it).
    l = lines(node())
    @test startswith(l[2], "├─ ✓ — Starting the worker process [")
    @test occursin(r"^├─ ✓ — Loading packages: (.*, )?WorkerToy(, .*)? \[", l[3])
    @test startswith(l[4], "└─ ✓ Steps (10/10)")
    en, de = waits(node(), :en), waits(node(), :de)
    @test length(en) == length(de) == 2
    @test en[1] == "Starting the worker process"
    @test de[1] == "Rechenprozess wird gestartet"
    @test occursin(r"^Loading packages: .*WorkerToy", en[2])
    @test occursin(r"^Pakete werden geladen: .*WorkerToy", de[2])

    # The worker runs and has the package: nothing to wait on, so no phase.
    touch(joinpath(dir, "go_12"))
    @test t.counted(12; dir) == 12
    @test isempty(waits(getstatus(t.counted, 12; dir), :en))
    # What the worker loaded as a dependency (Treebars, under DynamicObjects) is known to be
    # loaded: naming it neither asks the worker nor shows a phase.
    conn = DynamicObjects.job_queue().conns[1]
    probe = Treebars.initialize_progress!(:state; description="probe")
    DynamicObjects._ensure_packages!(conn, conn.worker,
        [Base.PkgId(Treebars), Base.PkgId(DynamicObjects), Base.PkgId(WorkerToy)], probe)
    @test isempty(probe.children)

    # A restarted worker starts again and loads the package again.
    DynamicObjects.restart_worker!()
    touch(joinpath(dir, "go_14"))
    @test t.counted(14; dir) == 14
    en = waits(getstatus(t.counted, 14; dir), :en)
    @test length(en) == 2 && en[1] == "Starting the worker process"
    @test occursin("WorkerToy", en[2])
end
end

# Malt registers an exit hook per worker that waits for the worker to exit; DO replaces it with
# one that kills the worker at once (snag `worker-executor-6b472ad3`). Malt's half is pinned
# too, so a Malt release that registers its hook differently fails here instead of leaving a
# waiting hook in place.
@testitem "workers: a worker's exit hook kills it without waiting; Malt's waiting hook is gone" setup=[WorkerFixtures] tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects
const Malt = DO.Malt
added(before) = filter(f -> !any(g -> g === f, before), Base.atexit_hooks)

# Malt's hook: one per worker, a closure of Malt's that holds the worker.
before = copy(Base.atexit_hooks)
w = Malt.Worker()
try
    hooks = added(before)
    @test length(hooks) == 1 && DO._stops_worker(only(hooks), w)
    exiting = Threads.Atomic{Bool}(false)
    DO._exit_without_waiting!(w, exiting)
    hooks = added(before)
    @test length(hooks) == 1 && parentmodule(typeof(only(hooks))) === DO
    # Run at exit, DO's hook kills the worker and returns without waiting for it to go.
    @test (@elapsed only(hooks)()) < 1
    @test exiting[]
    @test settles(() -> !Malt.isrunning(w), 10.0)
finally
    Malt.isrunning(w) && Malt.stop(w)
end

# DO's own worker: starting it leaves one exit hook, DO's.
before = copy(Base.atexit_hooks)
with_worker() do
    Toy(2, mktempdir()).square(3)
    hooks = added(before)
    @test length(hooks) == 1 && parentmodule(typeof(only(hooks))) === DO
end
end

# On Julia 1.10, SIGTERM ran Malt's waiting exit hook on an interrupted task holding libuv's
# lock, and the process spun forever; on any version a stuck worker held the exit 30 s. The
# worker is stopped (`SIGSTOP`) to stand for a stuck one: it acts on nothing, only a kill ends
# it. `--threads=2` puts the actor on the default pool, where the hang was most frequent.
@testitem "workers: SIGTERM ends a process holding a stuck worker at once, and the worker with it" tags=[:core, :workers] begin
using DynamicObjects
if Sys.iswindows()
    @test_skip "no SIGTERM on Windows"
else
    script = normpath(joinpath(dirname(pathof(DynamicObjects)), "..", "test", "fixtures", "worker_exit_process.jl"))
    project = dirname(Base.active_project())
    out, err = tempname(), tempname()
    alive(pid) = (s = strip(readchomp(ignorestatus(`ps -o stat= -p $pid`))); !isempty(s) && !startswith(s, "Z"))
    proc = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --threads=2 --project=$project $script`;
                        stdout=out, stderr=err); wait=false)
    local wpid = nothing
    local ok = false
    try
        ready = timedwait(() -> process_exited(proc) || occursin(r"^ready$"m, read(out, String)), 300.0; pollint=0.2)
        m = match(r"^worker pid (\d+)$"m, read(out, String))
        @test ready === :ok && process_running(proc) && m !== nothing
        if m !== nothing && process_running(proc)
            wpid = parse(Int, m[1])
            run(`kill -STOP $wpid`)
            sleep(1)
            kill(proc, Base.SIGTERM)
            exited = @test timedwait(() -> process_exited(proc), 15.0; pollint=0.05) === :ok
            gone = @test timedwait(() -> !alive(wpid), 10.0; pollint=0.05) === :ok
            ok = exited isa Test.Pass && gone isa Test.Pass
        end
    finally
        process_running(proc) && kill(proc, Base.SIGKILL)
        wpid !== nothing && alive(wpid) && run(ignorestatus(`kill -KILL $wpid`))
        ok || println(read(out, String), read(err, String))
    end
end
end

@testitem "workers: normal parent exit lets eager supervision finish without replacing the worker" tags=[:core, :workers] begin
using DynamicObjects
script = joinpath(dirname(pathof(DynamicObjects)), "..", "test", "fixtures", "worker_exit_process.jl")
mktempdir() do dir
    check = joinpath(dir, "exit-check")
    project = dirname(Base.active_project())
    proc = run(`$(Base.julia_cmd()) --startup-file=no --threads=2 --project=$project $script $check`; wait=false)
    try
        @test timedwait(() -> process_exited(proc), 180.0) === :ok && success(proc)
        @test isfile(check) && read(check, String) == "ok false"
    finally
        process_running(proc) && kill(proc, Base.SIGKILL)
        wait(proc)
    end
end
end
