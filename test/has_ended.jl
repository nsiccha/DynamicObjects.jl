using TestItemRunner

# `DynamicObjects.has_ended(handle)` follows the computation a handle was given for, not its
# key. HTMXObjects keeps a list for each running computation and asks the old handle only
# after a retry of the same key has started, so the answer must not change back.
@testmodule HasEndedFixtures begin
using DynamicObjects
export EndedApp, ended_app, next_run, settles, polls

# A run reports that it started, then returns or throws what the test puts in `finish`.
function run_step(started, finish)
    put!(started, nothing)
    outcome = take!(finish)
    outcome isa Exception ? throw(outcome) : outcome
end
request_step(o, started, finish) = (run_step(started, finish); o.request)

@dynamicstruct struct EndedApp
    started::Channel{Nothing}
    finish::Channel{Any}
    request = nothing
    bare = run_step(started, finish)
    indexed(i::Int) = run_step(started, finish)
    # Hands out `__self__`, so views share the computation until it reads `request`.
    of_request(i::Int) = request_step(__self__, started, finish)
end
ended_app() = EndedApp(Channel{Nothing}(Inf), Channel{Any}(Inf); __status__=nothing)

settles(f) = timedwait(f, 30.0; pollint=0.01) === :ok
next_run(o) = settles(() -> isready(o.started)) ? take!(o.started) : error("no run started")

polls() = (
    (o; kw...) -> fetchproperty((value, status) -> value, o, :bare; kw...),
    (o; kw...) -> fetchindex((value, status) -> value, o.indexed, 1; kw...),
)
end

@testitem "has_ended is true after a failure and stays true while a retry runs" setup=[HasEndedFixtures] begin
using DynamicObjects
using DynamicObjects: has_ended
for poll in polls()
    app = ended_app()
    first_run = poll(app); next_run(app)
    joined = poll(app)
    @test first_run isa Pending && joined isa Pending
    @test !has_ended(first_run) && !has_ended(joined)

    put!(app.finish, ErrorException("run 1"))
    @test settles(() -> has_ended(first_run))
    @test has_ended(joined)
    @test !isready(first_run)
    @test_throws Exception fetch(first_run)

    # The retry runs under the same key: a check by key would answer for the retry.
    retry = poll(app; retry_failed=true); next_run(app)
    by_key = Pending(first_run.cache, first_run.key, nothing)
    @test retry.cache === first_run.cache && isequal(retry.key, first_run.key)
    @test !has_ended(retry) && !has_ended(by_key)
    @test has_ended(first_run) && has_ended(joined)

    put!(app.finish, 2)
    @test settles(() -> has_ended(retry))
    @test isready(retry) && fetch(retry) == 2
    @test has_ended(first_run) && has_ended(by_key)
end
end

@testitem "has_ended is true for a value computed anew and for an invalidated computation" setup=[HasEndedFixtures] begin
using DynamicObjects
using DynamicObjects: has_ended
app = ended_app()
poll(; kw...) = fetchindex((value, status) -> value, app.indexed, 1; kw...)
first_run = poll(); next_run(app)
put!(app.finish, 1)
@test settles(() -> has_ended(first_run))
@test isready(first_run)

forced = poll(; force=true); next_run(app)
@test !has_ended(forced)
@test has_ended(first_run) && !isready(first_run)

# An invalidation drops the computation, although its body still waits at the gate.
invalidate!(app.indexed, 1)
@test has_ended(forced) && !isready(forced)
later = poll(); next_run(app)
@test has_ended(forced) && !has_ended(later)

foreach(_ -> put!(app.finish, 3), 1:2)   # the dropped body and the later one
@test fetch(later) == 3
@test fetch(forced) == 3
@test all(has_ended, (first_run, forced, later))
end

@testitem "has_ended answers for a queued and an abandoned computation" setup=[HasEndedFixtures] begin
using DynamicObjects
using DynamicObjects: has_ended, abandon!
app = ended_app()
queue = DeferredCompute[]
handle = memoize!(app.indexed, 1; fetch=Deferred(d -> push!(queue, d)))
@test !has_ended(handle)
@test abandon!(only(queue), "client went away")
@test has_ended(handle) && !isready(handle)
@test_throws ComputeAbandoned fetch(handle)
end

@testitem "has_ended answers for handles of remount views" setup=[HasEndedFixtures] begin
using DynamicObjects
using DynamicObjects: has_ended
source = ended_app()
a, b = remount(source; request=:a), remount(source; request=:b)

# Two views share one computation, and one retry of it.
for poll in polls()
    from_a = poll(a); next_run(source)
    from_b = poll(b)
    @test !has_ended(from_a) && !has_ended(from_b)
    put!(source.finish, ErrorException("shared run"))
    @test settles(() -> has_ended(from_a)) && has_ended(from_b)
    retry = poll(b; retry_failed=true); next_run(source)
    @test !has_ended(retry) && has_ended(from_a) && has_ended(from_b)
    put!(source.finish, 1)
    @test fetch(retry) == 1 && has_ended(retry)
end

# A shared computation that read request data ends for both views. It leaves its value to
# the view that ran it, so `fetch` computes for the other one.
poll_request(o) = fetchindex((value, status) -> value, o.of_request, 1)
from_a = poll_request(a); next_run(source)
from_b = poll_request(b)
@test from_a isa Pending{<:DynamicObjects._OpaqueSubcache}
@test !has_ended(from_a) && !has_ended(from_b)
put!(source.finish, nothing)
@test settles(() -> has_ended(from_a)) && has_ended(from_b)
@test fetch(from_a) === :a
@test !isready(from_b)
put!(source.finish, nothing)
@test fetch(from_b) === :b
end
