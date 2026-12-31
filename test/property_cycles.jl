using TestItemRunner

@testmodule PropertyCycleFixtures begin
using DynamicObjects
export Cycles, GatedCycle, poll, reader, result

poll(o, name) = fetchproperty((value, _) -> value, o, name)

@dynamicstruct struct Cycles
    direct = __self__.direct
    @progress attached = __self__.attached
    a = b
    b = a
    outside = x
    x = y
    y = z
    z = x
    localonly = localonly
    polled = begin
        p = poll(__self__, :polled)
        p isa Pending && !isready(p)
    end
    blocked = fetch(poll(__self__, :blocked))
    recurse(i) = i == 0 ? 1 : 1 + __self__.recurse(i - 1)
    loop(i) = __self__.loop(i)
    child = nothing
    other = child === nothing ? 23 : child.other
    generation = Ref(0)
    again = replace_generation(__self__, generation)
    recovered = try
        direct
    catch
        __self__.recovered
    end
end

# Fetching a handle from before retraction re-resolves on the same task and key.
function replace_generation(o, runs)
    runs[] += 1
    runs[] == 2 && return 17
    runs[] == 1 || error("unexpected extra computation")
    first = poll(o, :again)
    DynamicObjects.clear_cache!(o, :again)
    fetch(first) + 1
end

@dynamicstruct struct GatedCycle
    gate::Base.Event
    cycle::Bool
    runs::Threads.Atomic{Int}
    gated = begin
        Threads.atomic_add!(runs, 1)
        wait(gate)
        cycle ? __self__.gated : 42
    end
end

# A regression must fail the test instead of hanging the runner. Check cleanup on
# the task that made the read, including when a nested computation threw.
reader(f) = Threads.@spawn begin
    value = try f() catch err; err end
    @assert DynamicObjects._active_computation() === nothing
    value
end
function result(t)
    timedwait(() -> istaskdone(t), 30; pollint=0.01) === :ok || error("property read timed out")
    fetch(t)
end
end

@testitem "blocking reads report the cycle on the executing task" tags=[:core] setup=[PropertyCycleFixtures] begin
using DynamicObjects
o = Cycles()
c = getfield(o, :cache).cache
for (name, path) in ((:direct, "direct → direct"), (:attached, "attached → attached"),
                     (:a, "a → b → a"), (:outside, "x → y → z → x"),
                     (:blocked, "blocked → blocked"),
                     (:recovered, "recovered → recovered"))
    err = result(reader(() -> getproperty(o, name)))
    @test err isa PropertyComputationError
    @test err.property === name
    @test sprint(showerror, unwrap_error(err)) == "Cyclic property computation: $path"
    @test isempty(c.computing)
    @test c.errors[name] === err
end
@test DynamicObjects.Treebars.is_failed(c.status[:attached])
@test !(c.status[:attached] in c.status[:attached].children)

# A deferred body can run on a different task from the one registering its latch.
queue = Channel{DeferredCompute}(1)
p = memoize!(o.loop, 1; fetch=Deferred(d -> put!(queue, d)))
@test p isa Pending
@test result(reader(() -> DynamicObjects.run!(take!(queue)))) === true
err = result(reader(() -> fetch(p)))
@test err isa PropertyComputationError
@test sprint(showerror, unwrap_error(err)) == "Cyclic property computation: loop → loop"
end

@testitem "only blocking on the same publication is a cycle" tags=[:core] setup=[PropertyCycleFixtures] begin
using DynamicObjects
o = Cycles(; b=7, child=Cycles())
@test result(reader(() -> o.a)) == 7
@test result(reader(() -> o.localonly)) === nothing
@test result(reader(() -> o.other)) == 23
@test result(reader(() -> o.recurse(4))) == 5
@test result(reader(() -> o.polled)) === true
@test result(reader(() -> o.again)) == 18
@test result(reader(() -> o.again)) == 17
@test o.generation[] == 2
end

@testitem "independent readers share a value or a cycle failure" tags=[:core] setup=[PropertyCycleFixtures, InflightInvalidationFixtures] begin
using DynamicObjects
for cycle in (false, true)
    o = GatedCycle(Base.Event(), cycle, Threads.Atomic{Int}(0))
    c = getfield(o, :cache).cache
    p = poll(o, :gated)
    @test p isa Pending && !isready(p)
    ordinary = reader(() -> o.gated)
    pending = reader(() -> fetch(p))
    try
        @test timedwait(() -> waiting(c, :gated) == 2, 30; pollint=0.01) === :ok
    finally
        notify(o.gate)
    end
    value = result(ordinary)
    @test result(pending) === value
    @test o.runs[] == 1
    @test isempty(c.computing)
    if cycle
        @test value isa PropertyComputationError
        @test sprint(showerror, unwrap_error(value)) == "Cyclic property computation: gated → gated"
    else
        @test value == 42
    end
end
end
