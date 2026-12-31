using TestItemRunner

# snag reviewed-how-htm-eeb55299: HTMXObjects requested DynamicObjects' internal methods by
# name to compile an indexed property without running it, behind ten `isdefined` checks, so a
# rename would have dropped a request without a trace.

@testitem "precompile_indexed_property! reports each step from types alone" tags=[:core] begin
    using DynamicObjects
    const precompile_property! = DynamicObjects.precompile_indexed_property!

    const BODY_RUNS = Ref(0)
    const CONSTRUCTED = Ref(0)
    @dynamicstruct struct PrecompileCatalog
        base::Int
        registered = (CONSTRUCTED[] += 1; nothing)
        language = "en"
        item(i::Int; lang=language, limit=10) = (BODY_RUNS[] += 1; string(lang, i + base, limit))
        total() = (BODY_RUNS[] += 1; base + 1)
        @fresh live(i::Int; scale=2.0) = (BODY_RUNS[] += 1; scale * i)
        mixed(i::Int) = (BODY_RUNS[] += 1; i > 0 ? i : nothing)
        opaque(i::Int) = (BODY_RUNS[] += 1; Base.inferencebarrier(i))
        computed(i::Int; columns=collect(1:i)) = (BODY_RUNS[] += 1; length(columns))
        unknown(i::Int; v=Base.inferencebarrier(i)) = (BODY_RUNS[] += 1; 1)
        options(i::Int; rest...) = (BODY_RUNS[] += 1; i + length(rest))
        loosely_typed(i) = (BODY_RUNS[] += 1; 1)
        failing(i::Int) = (BODY_RUNS[] += 1; error("always"))
        @fresh live_failing(i::Int) = (BODY_RUNS[] += 1; error("always"))
        positive(i::Int) = (BODY_RUNS[] += 1; i > 0 ? i : error("not positive"))
        required(i::Int; v=error("pass v")) = (BODY_RUNS[] += 1; v)
    end
    T = PrecompileCatalog
    # The steps a report leaves out, so that a failure names them.
    gaps(r) = (; r.declined, r.skipped)
    only_skipped(steps...) = (; declined=Symbol[], skipped=Symbol[steps...])
    none = only_skipped()
    memoized = [:call, :lookup, :progress, :body, :store]

    for owner_status in (nothing, Nothing)
        # A keyword default that reads a sibling property, a literal one, and a given keyword.
        for K in (@NamedTuple{}, @NamedTuple{lang::String}, @NamedTuple{lang::String, limit::Int}),
                options in (nothing, @NamedTuple{}, @NamedTuple{fetch::typeof(identity)},
                            @NamedTuple{retry_failed::Bool, fetch::typeof(Base.fetch)})
            r = precompile_property!(T, :item, Tuple{Int}; kwargs=K, options, owner_status)
            @test gaps(r) == none
            @test r.result_type === String
            @test sort(r.accepted) == sort(memoized)
        end
        # With progress, Julia does not infer the read of `base` in the body.
        r = precompile_property!(T, :total, Tuple{}; owner_status)
        @test gaps(r) == none
        @test r.result_type === Int
        @test gaps(precompile_property!(T, :computed, Tuple{Int}; owner_status)) == none
        @test gaps(precompile_property!(T, :options, Tuple{Int}; owner_status,
                                        kwargs=@NamedTuple{a::Int, b::String})) == none

        # A fresh call has nothing to look up or store, whether the call or the
        # declaration asks for it.
        for (name, fresh) in ((:item, true), (:live, false), (:live, true))
            r = precompile_property!(T, name, Tuple{Int}; fresh, owner_status)
            @test gaps(r) == none
            @test sort(r.accepted) == [:body, :call, :progress]
        end

        # snag precompile-index-a9a370b1: a body that always throws returns nothing, so there
        # is no `:store` step to miss, whether Julia infers that or the caller says so.
        for (name, options) in ((:failing, (;)), (:failing, (; result_types=(Union{},))),
                                (:failing, (; fresh=true)), (:live_failing, (;)))
            r = precompile_property!(T, name, Tuple{Int}; owner_status, options...)
            @test gaps(r) == none
            @test r.result_type === Union{}
            @test sort(r.accepted) == (name === :failing && !haskey(options, :fresh) ?
                                       [:body, :call, :lookup, :progress] : [:body, :call, :progress])
        end
        # One that only sometimes throws still stores what it returns.
        for options in ((;), (; result_types=(Int, Union{})))
            r = precompile_property!(T, :positive, Tuple{Int}; owner_status, options...)
            @test gaps(r) == none
            @test r.result_type === Int
            @test sort(r.accepted) == sort(memoized)
        end
        # A call that leaves out a required keyword throws before it reaches the body.
        r = precompile_property!(T, :required, Tuple{Int}; owner_status)
        @test gaps(r) == only_skipped(:body)
        @test r.result_type === Union{}
        @test gaps(precompile_property!(T, :required, Tuple{Int}; owner_status,
                                        kwargs=@NamedTuple{v::Int})) == none
    end

    # Only a memoized call has read options, and only these two.
    @test_throws ArgumentError precompile_property!(T, :item, Tuple{Int}; options=@NamedTuple{lang::String})
    @test_throws ArgumentError precompile_property!(T, :item, Tuple{Int}; options=@NamedTuple{}, fresh=true)
    @test_throws ArgumentError precompile_property!(T, :live, Tuple{Int}; options=@NamedTuple{fetch::typeof(identity)})

    r = precompile_property!(T, :mixed, Tuple{Int})
    @test gaps(r) == none
    @test r.result_type === Union{Nothing,Int}

    # An unknown result type skips storage instead of running the body; naming it fills the gap.
    r = precompile_property!(T, :opaque, Tuple{Int})
    @test r.result_type === Any
    @test gaps(r) == only_skipped(:store)
    @test gaps(precompile_property!(T, :opaque, Tuple{Int}; result_types=(Int,))) == none
    @test gaps(precompile_property!(T, :total, Tuple{}; result_types=(Integer,))) == only_skipped(:store)
    @test gaps(precompile_property!(T, :total, Tuple{}; result_types=())) == only_skipped(:store)

    # A keyword default of unknown type leaves the body's own signature unknown.
    r = precompile_property!(T, :unknown, Tuple{Int})
    @test gaps(r) == only_skipped(:body)
    @test gaps(precompile_property!(T, :unknown, Tuple{Int}; kwargs=@NamedTuple{v::Int})) == none

    # No call passes an abstract type, so code for one would be useless, though Julia accepts it.
    r = precompile_property!(T, :loosely_typed, Tuple{Integer})
    @test :call in r.skipped && :body in r.skipped && isempty(r.declined)
    # An object's progress node of unknown type is a gap too, not an object without progress.
    r = precompile_property!(T, :total, Tuple{}; owner_status=Any)
    @test :progress in r.skipped && :body in r.skipped

    # Julia declines a request that no single method answers, here an ambiguous cache policy.
    struct AmbiguousIndex end
    DynamicObjects.iscached(::Any, ::Val{:loosely_typed}, ::AmbiguousIndex) = false
    r = precompile_property!(T, :loosely_typed, Tuple{AmbiguousIndex})
    @test gaps(r) == (; declined=[:body], skipped=Symbol[])

    # snag precompile-index-a9a370b1: a progress node or executor that always throws has no
    # type to request the steps that take it for; the others are still requested.
    @dynamicstruct struct FailingStatus
        base::Int
        __status__ = error("always")
        item(i::Int) = (BODY_RUNS[] += 1; i)
    end
    @dynamicstruct struct FailingSubstatus
        base::Int
        __substatus__(name, args...) = error("always")
        item(i::Int) = (BODY_RUNS[] += 1; i)
    end
    @dynamicstruct struct FailingExecutor
        base::Int
        item(i::Int) = (BODY_RUNS[] += 1; i)
    end
    DynamicObjects.property_executor(::FailingExecutor, ::Val{:item}) = error("always")
    for (F, options, skipped) in (
            (FailingStatus, (;), (:progress, :body)), (FailingStatus, (; owner_status=Nothing), ()),
            (FailingSubstatus, (;), (:body,)), (FailingSubstatus, (; owner_status=Nothing), (:body,)),
            (FailingExecutor, (;), (:lookup,)), (FailingExecutor, (; fresh=true), (:call,)))
        local r = precompile_property!(F, :item, Tuple{Int}; options...)
        @test (F, options, gaps(r)) == (F, options, only_skipped(skipped...))
        @test r.result_type === Int
    end

    @test BODY_RUNS[] == 0 && CONSTRUCTED[] == 0

    @test_throws ArgumentError precompile_property!(T, :missing_name, Tuple{Int})
    @test_throws ArgumentError precompile_property!(T, :language, Tuple{})
    @test_throws ArgumentError precompile_property!(T, :base, Tuple{})
    @test_throws ArgumentError precompile_property!(T, :item, Tuple{String})

    # The positive control for the counters: the calls themselves do run the bodies.
    function first_call()
        object = T(1; __status__=nothing)
        object.item(7; lang="de")
    end
    @test first_call() == "de810" && BODY_RUNS[] == 1
end

# snag kb-compile-trace-bf5d1da0: an app's start-up compiled the request builder and the storage
# path again for every property and set of keywords, though they only pass the types on.
@testitem "properties and keyword sets share the request builder and the storage path" tags=[:core] begin
    using DynamicObjects
    const DO = DynamicObjects
    settled = Any[]
    @dynamicstruct struct SharedPlumbing
        base::Int
        text(i::Int; a="x", b=1) = string(a, b + base, i)
        twin(i::Int; a="x", b=1) = (a, b, i)
        pair(i::Int; c=1.0, d=:d) = (c, d, i)
        table(i::Int; e=[1], f=nothing) = Dict(i => e)
        list(i::Int; g='g', h=1//2) = [i]
        hooked(i::Int; j="j") = i + base
        DynamicObjects.property_settled(__self__, ::Val{:hooked}, value, i; j="default") =
            push!(settled, (value, i, j))
    end
    instances(f) = sum(m -> count(!isnothing, Base.specializations(m)), methods(f))
    shared = (DO._signature, DO._add_keywords, DO._drop_keywords, DO._request_memoized_call!,
              DO._adopt_source_child, DO._publication_native_bytes, DO._settled!, DO._property_settled!)
    function use(object, name, keywords)
        r = DO.precompile_indexed_property!(SharedPlumbing, name, Tuple{Int}; kwargs=typeof(keywords))
        @test isempty(r.declined) && isempty(r.skipped)
        getproperty(object, name)(1)
        getproperty(object, name)(2; keywords...)
    end
    object = SharedPlumbing(1)
    @test use(object, :text, (; a="y")) == "y22"
    before = map(instances, shared)
    # Storing a computed value depends on the type of the key alone.
    computes = instances(DO._run_cache_compute!)
    @test use(object, :twin, (; a="y")) == ("y", 1, 2)
    @test instances(DO._run_cache_compute!) == computes
    @test use(object, :pair, (; d=:e, c=2.0)) == (2.0, :e, 2)
    @test use(object, :table, (; e=[1.5])) == Dict(2 => [1.5])
    @test use(object, :list, (; g="g", h=2)) == [2]
    @test map(instances, shared) == before

    # The hook still receives the call's keywords, and a property without one takes any.
    @test use(object, :hooked, (; j=3)) == 3
    @test settled == [(2, 1, "default"), (3, 2, 3)]
    @test DO.property_settled(object, Val(:text), "y", 1; a=1, b=2) === nothing
end

@testmodule IndexedCallTraces begin
using Test
export check_traces

# This runs inside the child, after the fixture package and call closures are defined.
# Keep the first use in the constructor's world. Hiding the callee from inference keeps
# its compilation inside the measured interval without advancing the world age.
const TRACE_CALLS = raw"""
    function trace_calls(T, prefix=""; kwargs...)
        object = T(1; kwargs...)
        object.language
        trace = only(ARGS)
        for (label, (name, call)) in CALLS
            getproperty(object, name)   # the wrapper, which an object builds once
            from = filesize(trace)
            Base.inferencebarrier(call)(object)
            to = filesize(trace)
            println("CALL\t$prefix$label\t$from\t$to")
        end
    end
"""

function check_traces(owner, catalog, requests, calls; expected, controls=expected)
    dir, depot = mktempdir(), mktempdir()
    project = dirname(Base.active_project())
    path = join([depot; DEPOT_PATH], Sys.iswindows() ? ';' : ':')
    function traced(request)
        # Keep the owner name out of the module name. A signature mentioning
        # only an argument type such as RouteVerb isn't a method of the owner.
        package = request ? "RequestedFixture" : "PlainFixture"
        body = request ? catalog * requests : catalog
        write(joinpath(dir, "$package.jl"), """
            module $package
            using DynamicObjects
            export $owner
            $body
            end
            """)
        script, trace = joinpath(dir, "call_$package.jl"), joinpath(dir, "$package.trace")
        write(script, """
            pushfirst!(LOAD_PATH, $(repr(dir)))
            using DynamicObjects, $package
            $TRACE_CALLS
            $calls""")
        # Coverage turns package images off, and with them the code the requests compiled.
        cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --pkgimages=yes --startup-file=no
                      --project=$project --trace-compile=$trace $script $trace`, "JULIA_DEPOT_PATH" => path)
        out = read(cmd, String)
        # Julia flushes each trace line, so the two byte offsets isolate one call.
        bytes = read(trace)
        compiled = Pair{String,Vector{String}}[]
        for row in eachline(IOBuffer(out))
            startswith(row, "CALL\t") || continue
            _, label, from, to = split(row, '\t')
            lines = collect(eachline(IOBuffer(bytes[parse(Int, from)+1:parse(Int, to)])))
            # Without the script's own caller.
            filter!(l -> occursin(owner, l) && !startswith(l, "precompile(Tuple{Main."), lines)
            push!(compiled, label => lines)
        end
        compiled
    end

    # These processes share only DynamicObjects' image. The first object in each
    # plain process must compile every call, or the measurement is inconclusive.
    plain, requested = asyncmap(traced, (false, true))
    @test length(plain) == length(requested) == expected
    @test first.(plain) == first.(requested)
    @test all(!isempty ∘ last, plain[1:controls])
    for (label, lines) in requested
        @test (label, lines) == (label, String[])
    end
end
end

# An accepted request proves nothing about the signature it named: a wrong one is accepted
# too. So build a package image with and without the requests, and compare what Julia
# compiles when each call is then made for the first time.
@testitem "a precompiled indexed call compiles no method of its owner" tags=[:core] setup=[IndexedCallTraces] begin
    catalog = """
        @dynamicstruct struct TracedCatalog
            base::Int
            language = "en"
            "Item \$i in \$lang."
            item(i::Int; lang=language, limit=10) = string(lang, i + base, limit)
            total() = base + 1
            @fresh live(i::Int; scale=2.0) = scale * i + base
            mixed(i::Int) = i > base ? i : nothing
            opaque(i::Int) = Base.inferencebarrier(i)
            options(i::Int; rest...) = i + length(rest)
            @queued queued(i::Int) = i + base
        end
    """
    # Objects with and without progress, as `Catalog(1)` and `Catalog(1; __status__=nothing)`.
    requests = """
        for owner_status in (nothing, Nothing), (name, args, options) in (
                (:item, Tuple{Int}, (; kwargs=@NamedTuple{lang::String})),
                (:item, Tuple{Int}, (; kwargs=@NamedTuple{lang::String}, fresh=true)),
                (:item, Tuple{Int}, (;)), (:total, Tuple{}, (;)), (:live, Tuple{Int}, (;)),
                (:mixed, Tuple{Int}, (;)), (:opaque, Tuple{Int}, (; result_types=(Int,))),
                (:options, Tuple{Int}, (; kwargs=@NamedTuple{a::Int})), (:queued, Tuple{Int}, (;)),
                (:queued, Tuple{Int}, (; fresh=true)))
            r = DynamicObjects.precompile_indexed_property!(TracedCatalog, name, args; owner_status, options...)
            isempty(r.declined) && isempty(r.skipped) || error("incomplete: \$name \$r")
        end
    """
    calls = raw"""
        const CALLS = [
            "item(; lang)" => (:item, o -> o.item(7; lang="de")),
            "fresh item(; lang)" => (:item, o -> fresh(o.item, 7; lang="de")),
            "item" => (:item, o -> o.item(8)), "total" => (:total, o -> o.total()),
            "live" => (:live, o -> o.live(7)), "mixed" => (:mixed, o -> o.mixed(7)),
            "opaque" => (:opaque, o -> o.opaque(7)),
            "options" => (:options, o -> o.options(7; a=1)), "queued" => (:queued, o -> o.queued(7)),
            "fresh queued" => (:queued, o -> fresh(o.queued, 7)),
        ]
        trace_calls(TracedCatalog, "progress ")
        trace_calls(TracedCatalog, "none "; __status__=nothing)
    """
    check_traces("TracedCatalog", catalog, requests, calls; expected=20, controls=10)
end

# snag precompile-index-146f8706 (and co-report c4757286-b457-4719-ac42-5b27ec2941d6):
# 2+ positional arguments widened to `Vararg{Any}` across the call pipeline (leaving
# `_indexed_compute`, `fresh`'s keyword body, `memoize!`, and order-dependent 1-arg
# `_computeproperty` gaps); owners with a nested child dynamically dispatched to 5-arg
# `_adopt_source_child`; and progress-only `fresh` calls missed `_computeproperty_body`
# with `__status__::Nothing` (masked when a test also precompiled `owner_status=Nothing`).
@testitem "precompiled multi-arg, nested-child, and progress-only fresh calls compile no owner method" tags=[:core] setup=[IndexedCallTraces] begin
    catalog = """
        export RouteVerb
        struct RouteVerb{V} end
        @dynamicstruct struct MultiCatalog
            base::Int
            language = "en"
            @struct child = begin
                value = base + 1
            end
            one(v::RouteVerb{:GET}) = string(v, base)
            "Two \$v \$i."
            two(v::RouteVerb{:GET}, i::Int) = string(v, i + base)
            two_kw(v::RouteVerb{:GET}, i::Int; lang=language) = string(lang, i + base)
            three(v::RouteVerb{:GET}, i::Int, s::String) = string(s, i + base)
            keyed(v::RouteVerb{:GET}; fetch=0) = string(fetch, base)
            save(v::RouteVerb{:POST}, i::Int) = string("saved ", i + base)
            save1(v::RouteVerb{:POST}) = string("saved1 ", base)
            @fresh live_two(v::RouteVerb{:POST}, i::Int) = string("live ", i + base)
        end
    """
    # Only `owner_status=nothing` (progress enabled): do not also precompile `Nothing`, so
    # fresh calls must supply `_computeproperty_body(..., __status__::Nothing)` themselves.
    # Request 2-arg `save` before 1-arg `save1` to catch `Vararg{Any}` subsumption.
    requests = """
        for (name, args, options) in (
                (:one, Tuple{RouteVerb{:GET}}, (; options=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:two, Tuple{RouteVerb{:GET}, Int}, (; options=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:two_kw, Tuple{RouteVerb{:GET}, Int}, (;)),
                (:three, Tuple{RouteVerb{:GET}, Int, String}, (; options=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:keyed, Tuple{RouteVerb{:GET}}, (; kwargs=@NamedTuple{fetch::Int}, options=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:save, Tuple{RouteVerb{:POST}, Int}, (; fresh=true)),
                (:save1, Tuple{RouteVerb{:POST}}, (; fresh=true)),
                (:live_two, Tuple{RouteVerb{:POST}, Int}, (;)))
            r = DynamicObjects.precompile_indexed_property!(MultiCatalog, name, args; options...)
            isempty(r.declined) && isempty(r.skipped) || error("incomplete: \$name \$r")
        end
    """
    calls = raw"""
        const CALLS = [
            "one(fetch)" => (:one, o -> memoize!(o.one, PropertyCall(RouteVerb{:GET}()); fetch=Base.fetch)),
            "two(fetch) splat" => (:two, o -> begin
                p = Base.inferencebarrier(o.two)
                a = Any[RouteVerb{:GET}(), 3]
                memoize!(p, PropertyCall(a...); fetch=Base.fetch)
            end),
            "two_kw" => (:two_kw, o -> o.two_kw(RouteVerb{:GET}(), 3)),
            "three(fetch)" => (:three, o -> memoize!(o.three, PropertyCall(RouteVerb{:GET}(), 3, "x"); fetch=Base.fetch)),
            "keyed(fetch)" => (:keyed, o -> memoize!(o.keyed, PropertyCall(RouteVerb{:GET}(); fetch=4); fetch=Base.fetch)),
            "fresh save" => (:save, o -> fresh(o.save, RouteVerb{:POST}(), 2)),
            "fresh save1" => (:save1, o -> fresh(o.save1, RouteVerb{:POST}())),
            "live_two" => (:live_two, o -> o.live_two(RouteVerb{:POST}(), 2)),
        ]
        trace_calls(MultiCatalog)
    """
    check_traces("MultiCatalog", catalog, requests, calls; expected=8)
end
