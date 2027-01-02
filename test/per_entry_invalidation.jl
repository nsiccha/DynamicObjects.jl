using TestItemRunner

@testmodule PerEntryInvalidationFixtures begin
using DynamicObjects
export InvApp, INV_CALLS

const INV_CALLS = Dict{Any,Int}()
_bump!(k) = (INV_CALLS[k] = get(INV_CALLS, k, 0) + 1)

@dynamicstruct struct InvApp
    __cache_path__::String
    plain(x; scale=1) = (_bump!((:plain, x, scale)); x * scale * 10)
    @cached saved(x) = (_bump!((:saved, x)); x + 100)
    @state first_task = Channel{Task}(1)
    @state release_first = Base.Event()
    slow(x) = begin
        n = _bump!((:slow, x))
        if n == 1
            put!(first_task, current_task())
            wait(release_first)
        end
        (x, n)
    end
end
end

@testitem "invalidate! drops one entry; next access recomputes and re-caches" setup=[PerEntryInvalidationFixtures] begin
using DynamicObjects

empty!(INV_CALLS)
o = InvApp(mktempdir())
@test o.plain(3) == 30
@test o.plain(3) == 30
@test INV_CALLS[(:plain, 3, 1)] == 1
@test o.plain(4) == 40

@test invalidate!(o.plain, 3) === nothing
@test o.plain(3) == 30
@test INV_CALLS[(:plain, 3, 1)] == 2
@test o.plain(3) == 30
@test INV_CALLS[(:plain, 3, 1)] == 2
@test INV_CALLS[(:plain, 4, 1)] == 1

# kwargs are part of the key: same args, other kwargs untouched.
@test o.plain(3; scale=2) == 60
@test INV_CALLS[(:plain, 3, 2)] == 1
invalidate!(o.plain, 3; scale=2)
@test o.plain(3; scale=2) == 60
@test INV_CALLS[(:plain, 3, 2)] == 2
@test INV_CALLS[(:plain, 3, 1)] == 2

# The macro form shares the primitive, including splats (the route shape).
# NOTE: the cleared key must match the call's kwargs exactly as passed —
# `o.plain(4)` (no kwargs) and `o.plain(4; scale=1)` are distinct entries.
args = (3,); kw = (; scale=2)
@clear_cache! o.plain(args...; kw...)
@test o.plain(3; scale=2) == 60
@test INV_CALLS[(:plain, 3, 2)] == 3
end

@testitem "a clear of a written call preserves its exact argument list" begin
using DynamicObjects

@dynamicstruct struct ClearCalls
    item(i=0; scale=1) = Ref((i, scale))
    derived = Ref(item())
end

function check_calls()
    o = ClearCalls()
    c = PropertyCall(3)
    index, wrapped, scaled = o.item(3), o.item(c), o.item(c; scale=2)
    @test (@clear_cache! o.item(c)) === nothing
    @test o.item(c) !== wrapped
    @test o.item(3) === index
    @test o.item(c; scale=2) === scaled
    @clear_cache! o.item(c; scale=2)
    @test o.item(c; scale=2) !== scaled
    @test o.item(3) === index

    # Named functions unpack the call once. A worker receives the raw indices.
    wrapped = o.item(c)
    DynamicObjects.clear_cache!(o, :item, c)
    @test o.item(3) !== index
    @test o.item(c) === wrapped
    index = o.item(3)
    DynamicObjects._apply_invalidation(Val(:invalidate!), o, :item, (c,), (;))
    @test o.item(c) !== wrapped
    @test o.item(3) === index

    held = o.derived
    empty_args = ()
    for clear in (() -> (@clear_cache! o.item()), () -> (@clear_cache! o.item(empty_args...)),
                  () -> DynamicObjects.clear_cache!(o, :item, PropertyCall()))
        before = o.item()
        @test clear() === nothing
        @test o.item() !== before
        @test o.item(3) === index
        @test o.derived === held
    end
    @test (@clear_cache! o.item) == [:derived, :item]
    @test o.item(3) !== index && o.derived !== held
end
check_calls()
end

@testitem "invalidate! drops the disk entry for @cached" setup=[PerEntryInvalidationFixtures] begin
using DynamicObjects

empty!(INV_CALLS)
o = InvApp(mktempdir())
@test o.saved(7) == 107
@test o.saved(8) == 108
@test (@is_cached o.saved(7))
@test (@is_cached o.saved(8))

invalidate!(o.saved, 7)
@test (@cache_status o.saved(7)) == :unstarted
@test (@is_cached o.saved(8))
@test o.saved(7) == 107
@test INV_CALLS[(:saved, 7)] == 2
@test (@is_cached o.saved(7))

# Before this instance has an indexed wrapper, only the file can be present.
unread = InvApp(o.__cache_path__)
DynamicObjects.clear_cache!(unread, :saved, PropertyCall(7))
@test !(@is_cached o.saved(7))
@test (@is_cached o.saved(8))
end

@testitem "invalidate!-then-call matches force=true transitions" setup=[PerEntryInvalidationFixtures] begin
using DynamicObjects

empty!(INV_CALLS)
o = InvApp(mktempdir())
@test o.plain(5) == 50
@test INV_CALLS[(:plain, 5, 1)] == 1

# The poller path: force recomputes and re-caches exactly once.
forced = fetchindex(o.plain, 5; force=true) do rv, status
    rv isa Pending ? fetch(rv) : rv
end
@test forced == 50
@test INV_CALLS[(:plain, 5, 1)] == 2
@test o.plain(5) == 50
@test INV_CALLS[(:plain, 5, 1)] == 2

# The plain-route shape: identical transitions.
invalidate!(o.plain, 5)
@test o.plain(5) == 50
@test INV_CALLS[(:plain, 5, 1)] == 3
@test o.plain(5) == 50
@test INV_CALLS[(:plain, 5, 1)] == 3
end

@testitem "in-flight invalidation is not cancellation, and its value is not stored" setup=[PerEntryInvalidationFixtures] begin
using DynamicObjects

empty!(INV_CALLS)
for (key, force) in ((1, false), (2, true))
    o = InvApp(mktempdir())
    pending = fetchindex((value, _) -> value, o.slow, key)
    @test pending isa Pending
    first = take!(o.first_task)
    # Finish the replacement first, then let the superseded computation
    # finish and check that its older value cannot overwrite the newer one.
    replacement = Threads.@spawn begin
        if force
            fetchindex(o.slow, key; force=true) do value, status
                value isa Pending ? fetch(value) : value
            end
        else
            invalidate!(o.slow, key)
            fetch(pending)
        end
    end
    try
        @test timedwait(() -> istaskdone(replacement), 30) === :ok
    finally
        notify(o.release_first)
    end
    wait(first)
    @test fetch(replacement) == (key, 2)
    @test fetch(pending) == (key, 2)
    @test o.slow(key) == (key, 2)
    @test INV_CALLS[(:slow, key)] == 2
end
end
