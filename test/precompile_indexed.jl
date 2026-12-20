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
        for K in (@NamedTuple{}, @NamedTuple{lang::String}, @NamedTuple{lang::String, limit::Int},
                  @NamedTuple{fetch::typeof(Base.fetch), lang::String})
            r = precompile_property!(T, :item, Tuple{Int}; kwargs=K, owner_status)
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
    DynamicObjects.iscached(::Any, ::Val{:loosely_typed}, ::Int) = false
    r = precompile_property!(T, :loosely_typed, Tuple{Int})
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
        r = precompile_property!(F, :item, Tuple{Int}; options...)
        @test (F, options, gaps(r)) == (F, options, only_skipped(skipped...))
        @test r.result_type === Int
    end

    @test BODY_RUNS[] == 0 && CONSTRUCTED[] == 0

    @test_throws ArgumentError precompile_property!(T, :missing_name, Tuple{Int})
    @test_throws ArgumentError precompile_property!(T, :language, Tuple{})
    @test_throws ArgumentError precompile_property!(T, :base, Tuple{})
    @test_throws ArgumentError precompile_property!(T, :item, Tuple{String})

    # The positive control for the counters: the calls themselves do run the bodies.
    object = T(1; __status__=nothing)
    @test object.item(7; lang="de") == "de810" && BODY_RUNS[] == 1
end

# An accepted request proves nothing about the signature it named: a wrong one is accepted
# too. So build a package image with and without the requests, and compare what Julia
# compiles when each call is then made for the first time.
@testitem "a precompiled indexed call compiles no method of its owner" tags=[:core] begin
    using DynamicObjects

    dir, depot = mktempdir(), mktempdir()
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
                (:options, Tuple{Int}, (; kwargs=@NamedTuple{a::Int})), (:queued, Tuple{Int}, (;)))
            r = DynamicObjects.precompile_indexed_property!(TracedCatalog, name, args; owner_status, options...)
            isempty(r.declined) && isempty(r.skipped) || error("incomplete: \$name \$r")
        end
    """
    for (name, body) in ("PlainCatalogs" => catalog, "RequestedCatalogs" => catalog * requests)
        write(joinpath(dir, "$name.jl"), "module $name\nusing DynamicObjects\n$body\nend\n")
    end
    calls = raw"""
        const CALLS = [
            "item(; lang)" => (:item, o -> o.item(7; lang="de")),
            "fresh item(; lang)" => (:item, o -> fresh(o.item, 7; lang="de")),
            "item" => (:item, o -> o.item(8)), "total" => (:total, o -> o.total()),
            "live" => (:live, o -> o.live(7)), "mixed" => (:mixed, o -> o.mixed(7)),
            "opaque" => (:opaque, o -> o.opaque(7)),
            "options" => (:options, o -> o.options(7; a=1)), "queued" => (:queued, o -> o.queued(7)),
        ]
        # Julia flushes the trace after every line, so its size tells which lines a call added.
        const TRACE = only(ARGS)
        for (progress, object) in ("progress" => TracedCatalog(1),
                                   "none" => TracedCatalog(1; __status__=nothing))
            object.language
            for (label, (name, call)) in CALLS
                getproperty(object, name)   # the wrapper, which an object builds once
                from = filesize(TRACE)
                Base.invokelatest(call, Base.inferencebarrier(object))
                println("CALL\t$progress $label\t$from\t$(filesize(TRACE))")
            end
        end
    """
    project = dirname(Base.active_project())
    path = join([depot; DEPOT_PATH], Sys.iswindows() ? ';' : ':')
    function traced(package)
        script, trace = joinpath(dir, "call_$package.jl"), joinpath(dir, "$package.trace")
        write(script, """
            pushfirst!(LOAD_PATH, $(repr(dir)))
            using DynamicObjects, $package
            const TracedCatalog = $package.TracedCatalog
            $calls""")
        # Coverage turns package images off, and with them the code the requests compiled.
        cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --pkgimages=yes --startup-file=no
                      --project=$project --trace-compile=$trace $script $trace`, "JULIA_DEPOT_PATH" => path)
        out, err = IOBuffer(), IOBuffer()
        ok = success(pipeline(ignorestatus(cmd); stdout=out, stderr=err))
        ok || println(String(take!(err)))
        bytes = isfile(trace) ? read(trace) : UInt8[]
        compiled = Pair{String,Vector{String}}[]
        for row in eachline(IOBuffer(take!(out)))
            startswith(row, "CALL\t") || continue
            _, label, from, to = split(row, '\t')
            lines = collect(eachline(IOBuffer(bytes[parse(Int, from)+1:parse(Int, to)])))
            # Without the script's own caller.
            filter!(l -> occursin("TracedCatalog", l) && !startswith(l, "precompile(Tuple{Main."), lines)
            push!(compiled, label => lines)
        end
        ok, compiled
    end

    # Two processes that share nothing but DynamicObjects' image, so they run together.
    (plain_ok, plain), (ok, requested) = asyncmap(traced, ("PlainCatalogs", "RequestedCatalogs"))
    @test plain_ok && ok
    @test length(plain) == length(requested) == 18
    @test all(!isempty ∘ last, plain[1:9])   # the positive control: without requests, every call compiles
    for (label, lines) in requested
        @test (label, lines) == (label, String[])
    end
end

# snag precompile-index-146f8706 (and co-report c4757286-b457-4719-ac42-5b27ec2941d6):
# 2+ positional arguments widened to `Vararg{Any}` across the call pipeline (leaving
# `_indexed_compute`, `fresh`'s keyword body, `memoize!`, and order-dependent 1-arg
# `_computeproperty` gaps); owners with a nested child dynamically dispatched to 5-arg
# `_adopt_source_child`; and progress-only `fresh` calls missed `_computeproperty_body`
# with `__status__::Nothing` (masked when a test also precompiled `owner_status=Nothing`).
@testitem "precompiled multi-arg, nested-child, and progress-only fresh calls compile nothing" tags=[:core] begin
    using DynamicObjects

    dir, depot = mktempdir(), mktempdir()
    catalog = """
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
                (:one, Tuple{RouteVerb{:GET}}, (; kwargs=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:two, Tuple{RouteVerb{:GET}, Int}, (; kwargs=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:two_kw, Tuple{RouteVerb{:GET}, Int}, (;)),
                (:three, Tuple{RouteVerb{:GET}, Int, String}, (; kwargs=@NamedTuple{fetch::typeof(Base.fetch)})),
                (:save, Tuple{RouteVerb{:POST}, Int}, (; fresh=true)),
                (:save1, Tuple{RouteVerb{:POST}}, (; fresh=true)),
                (:live_two, Tuple{RouteVerb{:POST}, Int}, (;)))
            r = DynamicObjects.precompile_indexed_property!(MultiCatalog, name, args; options...)
            isempty(r.declined) && isempty(r.skipped) || error("incomplete: \$name \$r")
        end
    """
    for (name, body) in ("PlainMulti" => catalog, "RequestedMulti" => catalog * requests)
        write(joinpath(dir, "$name.jl"), "module $name\nusing DynamicObjects\n$body\nend\n")
    end
    calls = raw"""
        const CALLS = [
            "one(fetch)" => (:one, o -> o.one(RouteVerb{:GET}(); fetch=Base.fetch)),
            "two(fetch) splat" => (:two, o -> begin
                p = Base.inferencebarrier(o.two)
                a = Any[RouteVerb{:GET}(), 3]
                p(a...; fetch=Base.fetch)
            end),
            "two_kw" => (:two_kw, o -> o.two_kw(RouteVerb{:GET}(), 3)),
            "three(fetch)" => (:three, o -> o.three(RouteVerb{:GET}(), 3, "x"; fetch=Base.fetch)),
            "fresh save" => (:save, o -> fresh(o.save, RouteVerb{:POST}(), 2)),
            "fresh save1" => (:save1, o -> fresh(o.save1, RouteVerb{:POST}())),
            "live_two" => (:live_two, o -> o.live_two(RouteVerb{:POST}(), 2)),
        ]
        const TRACE = only(ARGS)
        object = MultiCatalog(1)
        object.language
        for (label, (name, call)) in CALLS
            getproperty(object, name)
            from = filesize(TRACE)
            Base.invokelatest(call, Base.inferencebarrier(object))
            println("CALL\t$label\t$from\t$(filesize(TRACE))")
        end
    """
    project = dirname(Base.active_project())
    path = join([depot; DEPOT_PATH], Sys.iswindows() ? ';' : ':')
    function traced(package)
        script, trace = joinpath(dir, "call_$package.jl"), joinpath(dir, "$package.trace")
        write(script, """
            pushfirst!(LOAD_PATH, $(repr(dir)))
            using DynamicObjects, $package
            const MultiCatalog = $package.MultiCatalog
            const RouteVerb = $package.RouteVerb
            $calls""")
        cmd = addenv(`$(Base.julia_cmd()) --code-coverage=none --pkgimages=yes --startup-file=no
                      --project=$project --trace-compile=$trace $script $trace`, "JULIA_DEPOT_PATH" => path)
        out, err = IOBuffer(), IOBuffer()
        ok = success(pipeline(ignorestatus(cmd); stdout=out, stderr=err))
        ok || println(String(take!(err)))
        bytes = isfile(trace) ? read(trace) : UInt8[]
        compiled = Pair{String,Vector{String}}[]
        for row in eachline(IOBuffer(take!(out)))
            startswith(row, "CALL\t") || continue
            _, label, from, to = split(row, '\t')
            lines = collect(eachline(IOBuffer(bytes[parse(Int, from)+1:parse(Int, to)])))
            filter!(l -> occursin("MultiCatalog", l) && !startswith(l, "precompile(Tuple{Main."), lines)
            push!(compiled, label => lines)
        end
        ok, compiled
    end

    (plain_ok, plain), (ok, requested) = asyncmap(traced, ("PlainMulti", "RequestedMulti"))
    @test plain_ok && ok
    @test length(plain) == length(requested) == 7
    @test all(!isempty ∘ last, plain)   # positive control: without requests, every call compiles
    for (label, lines) in requested
        @test (label, lines) == (label, String[])
    end
end
