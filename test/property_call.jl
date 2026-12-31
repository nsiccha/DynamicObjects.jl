using TestItemRunner

# snag indexed-property-87e9d974: a property with a keyword of its own named `fetch`,
# `retry_failed` or `force` never saw it, because the functions behind a property call have
# read options of those names and all of them shared one keyword list. A call now passes
# every keyword to the property. Only the named functions take options, and a `PropertyCall`
# keeps the property's arguments apart from them. `again` is the control: no option.
@testmodule PropertyCallFixtures begin
using DynamicObjects
export Named, ALL, DEFAULTS, runs, polled

const ALL = (; again=1, force=2, retry_failed=3, fetch=4)
const DEFAULTS = map(zero, ALL)
const RUNS = Threads.Atomic{Int}(0)
"How often a body ran during `f()`."
runs(f) = (before = RUNS[]; f(); RUNS[] - before)
ran(value) = (Threads.atomic_add!(RUNS, 1); value)
"The value of a poll's result, whether or not it was still running."
polled(value, _) = value isa Pending ? Base.fetch(value) : value
_escapes(app) = nothing

@dynamicstruct struct Named
    ctx = nothing
    gate = Channel{Nothing}(1)
    "Declares every name"
    named(; again=0, force=0, retry_failed=0, fetch=0) = ran((; again, force, retry_failed, fetch))
    "Collects every name"
    rest(; kw...) = ran(NamedTuple(kw))
    @fresh live(; again=0, force=0, retry_failed=0, fetch=0) = ran((; again, force, retry_failed, fetch))
    @queued queued(; again=0, force=0, retry_failed=0, fetch=0) = ran((; again, force, retry_failed, fetch))
    # Shared between remount views under a guard, and computed by each view for itself.
    opaque(; again=0, force=0, retry_failed=0, fetch=0) = (_escapes(__self__); ran((; again, force, retry_failed, fetch)))
    contextual(; again=0, force=0, retry_failed=0, fetch=0) = (ctx; ran((; again, force, retry_failed, fetch)))
    "Waits"
    gated(; force=false, retry_failed=false) = (take!(gate); (; force, retry_failed))
    boom(i; retry_failed=false) = (ran(i); error("boom $i $retry_failed"))
    plain(i::Int; scale=1) = ran(i * scale)

    unmarked() = (named(; again=1, force=2, retry_failed=3, fetch=4), rest(; ALL...), live(; ALL...))
    fetched() = @fetch! __status__ (named(; again=1, force=2, retry_failed=3, fetch=4), rest(; ALL...), live(; ALL...))
    @progress marked() = (named(; again=1, force=2, retry_failed=3, fetch=4), rest(; ALL...), live(; ALL...))
    memo() = (@memo!(named(; ALL...)), @memo!(rest(; ALL...)), @memo!(live(; ALL...)))
    memo_fetched() = @fetch! __status__ (@memo!(named(; ALL...)), @memo!(rest(; ALL...)), @memo!(live(; ALL...)))
    recomputed() = (@fresh(named(; ALL...)), @fresh(rest(; ALL...)), @fresh(live(; ALL...)))
end
end

@testitem "every keyword of a property call reaches the property" tags=[:core] setup=[PropertyCallFixtures] begin
    using DynamicObjects
    for options in ((;), (; __status__=nothing))
        o = Named(; options...)
        for (ip, unset) in ((o.named, DEFAULTS), (o.rest, (;)), (o.live, DEFAULTS), (o.queued, DEFAULTS))
            @test ip() == unset
            @test ip(; ALL...) == ALL
            @test fresh(ip; ALL...) == ALL
            for name in keys(ALL)
                given = NamedTuple{(name,)}((true,))
                @test ip(; given...) == merge(unset, given)
                @test fresh(ip; given...) == merge(unset, given)
            end
        end
        # The same calls written in a property's body, whatever marks them.
        for body in (:unmarked, :fetched, :marked, :memo, :memo_fetched, :recomputed)
            @test (body, getproperty(o, body)()) == (body, (ALL, ALL, ALL))
        end
        # Values that differ only in one of these keywords are different entries.
        @test runs(() -> o.named(; ALL...)) == 0
        @test runs(() -> o.named(; ALL..., fetch=5)) == 1
    end
    # A name the property does not have is an error, not an option.
    o = Named()
    for given in ((; fetch=identity), (; retry_failed=true), (; force=true))
        err = try o.plain(1; given...) catch e; unwrap_error(e) end
        @test err isa MethodError
        @test occursin("unsupported keyword argument", sprint(showerror, err))
    end
end

@testitem "named functions take options, and a PropertyCall keeps the property's own keywords" tags=[:core] setup=[PropertyCallFixtures] begin
    using DynamicObjects
    using DynamicObjects.Treebars: initialize_progress!
    call = PropertyCall(; ALL...)
    for options in ((;), (; __status__=nothing))
        o = Named(; options...)
        node = o.__status__
        for ip in (o.named, o.rest, o.queued)
            reads = Any[
                () -> memoize!(ip, call),
                () -> memoize!(ip, call; retry_failed=false),
                () -> Base.fetch(memoize!(ip, call; fetch=Deferred(DynamicObjects.run!))),
                () -> fetchindex(polled, ip, call),
                () -> fetchindex(polled, ip, call; retry_failed=true),
                () -> fetchindex!(nothing, ip, call),
                () -> fetchindex!(nothing, ip, call; retry_failed=false, fetch=Base.fetch),
            ]
            node === nothing || append!(reads, Any[
                () -> fetchindex!(node, ip, call),
                () -> polled(fetchindex!(node, ip, call; fetch=identity, retry_failed=true), nothing),
            ])
            for read in reads
                invalidate!(ip, call)
                @test read() == ALL
                # It is the entry of the ordinary call.
                @test runs(() -> ip(; ALL...)) == 0
                @test runs(read) == 0
            end
            forced = Any[() -> fetchindex(polled, ip, call; force=true), () -> fetchindex!(nothing, ip, call; force=true)]
            node === nothing || push!(forced, () -> fetchindex!(node, ip, call; force=true))
            for read in forced
                @test runs(() -> @test(read() == ALL)) == 1
            end
            # `invalidate!` and the ordinary keywords drop the same entry.
            invalidate!(ip; ALL...)
            @test runs(() -> ip(; ALL...)) == 1
            invalidate!(ip, call)
            @test runs(() -> ip(; ALL...)) == 1
        end
        @test fresh(o.named, call) == fresh(o.live, call) == ALL

        # Loose arguments keep working: an option is the function's, any other the property's.
        # `fetchindex` has no option `fetch`, so there it is the property's.
        @test fetchindex(polled, o.named; again=1, force=true, retry_failed=true, fetch=4) == (; again=1, force=0, retry_failed=0, fetch=4)
        for target in (nothing, node)
            @test fetchindex!(target, o.named; again=1, force=true, retry_failed=true, fetch=Base.fetch) == (; again=1, force=0, retry_failed=0, fetch=0)
        end
        @test memoize!(o.named; again=1, force=2, retry_failed=true, fetch=Base.fetch) == (; again=1, force=2, retry_failed=0, fetch=0)
        @test memoize!(o.plain, 2; scale=3, retry_failed=false) == 6
    end
end

@testitem "a PropertyCall addresses a running computation and a recorded failure" tags=[:core] setup=[PropertyCallFixtures] begin
    using DynamicObjects
    for o in (Named(), remount(Named(); ctx=1))
        call = PropertyCall(; force=true, retry_failed=true)
        pending = memoize!(o.gated, call; fetch=identity)
        @test pending isa Pending
        node = getstatus(o.gated, call)
        @test node !== nothing
        @test getstatus(o.gated; force=true, retry_failed=true) === node
        @test getstatus(o.gated) === nothing
        put!(o.gate, nothing)
        @test fetch(pending) == (; force=true, retry_failed=true)

        # A failure stays recorded under the property's own `retry_failed`.
        call = PropertyCall(1; retry_failed=true)
        attempt(f) = try f(); nothing catch e; unwrap_error(e) end
        failing = ErrorException("boom 1 true")
        @test runs(() -> @test(attempt(() -> o.boom(1; retry_failed=true)) == failing)) == 1
        @test runs(() -> @test(attempt(() -> fetchindex(polled, o.boom, call)) == failing)) == 0
        @test runs(() -> @test(attempt(() -> memoize!(o.boom, call; retry_failed=false)) == failing)) == 0
        @test runs(() -> @test(attempt(() -> fetchindex(polled, o.boom, call; retry_failed=true)) == failing)) == 1
        @test runs(() -> @test(attempt(() -> memoize!(o.boom, call)) == failing)) == 1
    end
end

@testitem "remount views and governed execution keep a property's own keywords" tags=[:core] setup=[PropertyCallFixtures] begin
    using DynamicObjects
    call = PropertyCall(; ALL...)
    root = Named()
    views = (remount(root; ctx=1), remount(root; ctx=1))
    for name in (:named, :rest, :queued, :opaque, :contextual, :live), view in views
        ip = getproperty(view, name)
        @test ip(; ALL...) == ALL
        name === :live && continue
        @test fetchindex(polled, ip, call) == memoize!(ip, call) == ALL
        @test runs(() -> fetchindex(polled, ip, call)) == 0
        @test runs(() -> fetchindex(polled, ip, call; force=true)) == 1
        invalidate!(ip, call)
        @test runs(() -> ip(; ALL...)) == 1
    end

    context = (; scope=:request, key="", retention=nothing)
    @test execute_materialization(context, root, :named; again=1, force=2, retry_failed=3) ==
        merge(ALL, (; fetch=0))
    for name in (:named, :rest, :queued, :live)
        @test execute_materialization(context, root, name, call) == ALL
        @test execute_materialization(context, root, views[1], name, call) == ALL
    end
    invalidate!(root.named, call)
    pending = execute_materialization(context, root, :named, call; fetch=Deferred(identity))
    @test pending isa Pending
    DynamicObjects.invalidate!(root.named, call)
    err = try execute_materialization(context, root, :live, call; fetch=identity) catch e; e end
    @test err isa ErrorException && occursin("`live` is declared `@fresh`", err.msg)
end

@testitem "a PropertyCall holds all of the property's arguments" tags=[:core] setup=[PropertyCallFixtures] begin
    using DynamicObjects
    o = Named()
    call = PropertyCall(2; scale=3)
    @test (call.args, call.kwargs) == ((2,), (; scale=3))
    @test repr(call) == "PropertyCall(2; scale=3)"
    @test repr(PropertyCall()) == "PropertyCall()"
    for read in (() -> memoize!(o.plain, call; scale=4), () -> fetchindex(polled, o.plain, call; scale=4),
                 () -> fetchindex!(nothing, o.plain, call; scale=4), () -> fetchindex!(o.__status__, o.plain, call; scale=4),
                 () -> fresh(o.plain, call; scale=4), () -> getstatus(o.plain, call; scale=4),
                 () -> invalidate!(o.plain, call; scale=4),
                 () -> fresh(o.plain, call; fetch=identity), () -> memoize!(o.plain, call; force=true))
        err = try read() catch e; e end
        @test err isa ArgumentError && occursin("next to a PropertyCall", err.msg)
    end

    # An ordinary call passes it on like any other argument.
    @dynamicstruct struct TakesACall
        described(x) = repr(x)
        inner = described(PropertyCall(1; fetch=2))
        fetched = @fetch! __status__ described(PropertyCall(1; fetch=2))
    end
    t = TakesACall()
    @test t.described(call) == "PropertyCall(2; scale=3)"
    @test memoize!(t.described, PropertyCall(call)) == "PropertyCall(2; scale=3)"
    @test t.inner == t.fetched == "PropertyCall(1; fetch=2)"
end

# snag property-keyword-b7ffcd52: a progress node had a setting named `transient`, read from the
# same keyword list as the property's arguments. A property's keyword of that name failed unless
# it was a `Bool`, a `@queued` call then never returned, and `false` kept the finished node in
# the tree.
@testitem "a keyword named `transient` is the property's, with or without progress" tags=[:core] begin
    using DynamicObjects
    using DynamicObjects.Treebars: ProgressNode
    label(node::ProgressNode) = node.impl.description
    label(::Nothing) = nothing
    escapes(app) = nothing
    @dynamicstruct struct Transient
        ctx = nothing
        "Shows $transient"
        shown(; transient="unset") = (transient, label(__status__))
        "Needs $transient"
        needed(; transient) = (transient, label(__status__))
        bare(; transient="unset") = transient
        "Collects"
        rest(; kw...) = NamedTuple(kw)
        @queued queued(; transient="unset") = transient
        @fresh live(; transient="unset") = transient
        opaque(; transient="unset") = (escapes(__self__); transient)
        @struct child(; transient="unset") = begin
            value = transient
        end
        unmarked() = bare(; transient="given")
        fetched() = @fetch! __status__ bare(; transient="given")
        @progress marked() = (bare(; transient="given"), @memo!(bare(; transient="given")), @fresh(bare(; transient="given")))
    end
    for options in ((;), (; __status__=nothing))
        o = Transient(; options...)
        shows(text) = o.__status__ === nothing ? nothing : text
        @test o.shown() == ("unset", shows("Shows unset"))
        for given in ("given", 5, true, false, nothing)
            @test o.shown(; transient=given) == (given, shows("Shows $given"))
            @test o.needed(; transient=given) == (given, shows("Needs $given"))
            @test o.rest(; transient=given) == (; transient=given)
            for ip in (o.bare, o.queued, o.live)
                @test ip(; transient=given) === fresh(ip; transient=given) === given
            end
            @test o.child(; transient=given).value === given
            for view in (remount(o; ctx=1), remount(o; ctx=2))
                @test view.opaque(; transient=given) === view.bare(; transient=given) === given
            end
        end
        @test o.unmarked() == o.fetched() == "given"
        @test o.marked() == ("given", "given", "given")
    end
    # A finished node leaves the tree whatever the keyword's value.
    o = Transient()
    for given in (true, false)
        o.shown(; transient=given)
        @test isempty(o.__status__.children)
    end

    # The node's own setting, which a `__substatus__` can pass, does not meet the keyword.
    @dynamicstruct struct KeepsNodes
        __substatus__(name, args...; kw...) =
            DynamicObjects._default_substatus(__status__, __self__, name, args...; __transient__=false, kw...)
        "Kept $transient"
        kept(; transient=0) = transient
    end
    o = KeepsNodes()
    @test (o.kept(; transient=true), o.kept(; transient="b")) == (true, "b")
    @test sort!(map(label, collect(o.__status__.children))) == ["Kept b", "Kept true"]
end

@testitem "a worker process passes every keyword to the property" tags=[:core, :workers] setup=[WorkerFixtures] begin
    using DynamicObjects
    all = (; again=1, force=2, retry_failed=3, fetch=4, transient=5)
    call = PropertyCall(; all...)
    with_worker() do
        t = Toy(1, mktempdir())
        polled(value, _) = value isa Pending ? fetch(value) : value
        value = t.named(; all...)
        @test value.given == all && value.pid == worker_pid()
        @test fetchindex(polled, t.named, call) === value
        forced = fetchindex(polled, t.named, call; force=true)
        @test forced.given == all && forced.n == value.n + 1
        invalidate!(t.named, call)
        again = memoize!(t.named, call)
        @test again.given == all && again.n == forced.n + 1 && again.pid == worker_pid()
        @test fresh(t.named, call).given == all
    end
end
