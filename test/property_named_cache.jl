using TestItemRunner

# snag declare-a-proper-a422bab7: every instance holds its property cache in the Julia
# field `cache`, and reads looked at the fields first. A property declared as `cache`
# was accepted and could never be read: `Named(1).cache(2)` called the `PropertyCache`.

@testmodule PropertyNamedCacheFixtures begin
using DynamicObjects
export CacheBare, CacheIndexed, CacheReaders, CacheStored, CacheParent, CacheIncluded,
    CacheIndexNamed, CacheMounted, CacheUndeclared, BARE_RUNS, expansion_error

const BARE_RUNS = Ref(0)

@dynamicstruct struct CacheBare
    x::Int
    cache = (BARE_RUNS[] += 1; x + 1)
    reader = cache * 10
end

@dynamicstruct struct CacheIndexed
    x::Int
    cache(k) = x + k
    cache(k::String; suffix="") = string(k, x, suffix)
    reader(k) = cache(k) * 10
end

# The marked bodies, which reach a property through `fetchproperty` and the
# progress-threading reads instead of `getproperty`.
@dynamicstruct struct CacheReaders
    x::Int
    cache = x + 1
    @fetch! fetched = cache + 1
    @progress phased = cache + 2
    @PROGRESS marked = cache + 3
    @fresh again() = cache + 4
end

@dynamicstruct struct CacheStored
    x::Int
    __cache_base__::String
    @cached cache(k) = x + k
end

@dynamicstruct struct CacheIncluded
    y = 5
end

# An inline child forwards the parent's `cache` like any other property.
@dynamicstruct struct CacheParent
    x::Int
    cache(k) = x + k
    @struct child(k) = begin
        up = cache(k) * 2
    end
end

@dynamicstruct struct CacheMounted
    x::Int
    @struct cache(k) = begin
        total = x + k
    end
end

# An index argument of an inline child becomes a property of the child.
@dynamicstruct struct CacheIndexNamed
    @struct entry(cache) = begin
        label = string("entry-", cache)
    end
end

@dynamicstruct struct CacheUndeclared
    x::Int
    y = x + 1
end

# The error `@dynamicstruct` raises while expanding `ex`, or `nothing`.
function expansion_error(ex)
    try
        macroexpand(@__MODULE__, ex)
        nothing
    catch e
        e isa LoadError ? e.error : e
    end
end
end

@testitem "a bare property may be named cache" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using DynamicObjects
BARE_RUNS[] = 0
o = CacheBare(1)
@test o.cache == 2
@test o.reader == 20
@test o.cache == 2
@test BARE_RUNS[] == 1          # memoized, and the reader took the same value
@test getproperty(o, Symbol("cache")) == 2
@test fetchproperty((value, status) -> value, o, :cache) == 2
@test hasproperty(o, :cache)

# DO's own storage is still the field, untouched by the property.
@test getfield(o, :cache) isa DynamicObjects.PropertyCache

# Overrides at construction and through `remake`.
@test CacheBare(1; cache=7).cache == 7
@test CacheBare(1; cache=7).reader == 70
@test remake(o; cache=9).reader == 90
@test remake(o; x=5).cache == 6
@test remount(o; cache=9).reader == 90
@test o.reader == 20

# A clear reaches the property and its reader.
runs = BARE_RUNS[]
@test Set(DynamicObjects.clear_cache!(o, :cache)) == Set([:cache, :reader])
@test o.reader == 20
@test BARE_RUNS[] == runs + 1
@test_throws "immutable" o.cache = 3
end

@testitem "an indexed property may be named cache" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using DynamicObjects
o = CacheIndexed(1)
@test o.cache isa DynamicObjects.IndexableProperty
@test o.cache(2) == 3
@test o.cache("k"; suffix="!") == "k1!"
@test o.reader(2) == 30
@test fresh(o.cache, 2) == 3
@test fetchindex((value, status) -> value, o.cache, 2) == 3
@test DynamicObjects.materialization_state(o, :cache, 2) == :ready
DynamicObjects.clear_cache!(o, :cache)
@test DynamicObjects.materialization_state(o, :cache, 2) == :unmaterialized
@test o.cache(2) == 3
end

@testitem "marked bodies read a property named cache" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using DynamicObjects
using DynamicObjects: Treebars
o = CacheReaders(1)
@test (o.fetched, o.phased, o.marked, o.again()) == (3, 4, 5, 6)
status = Treebars.initialize_progress!(:state; description="reader")
p = CacheReaders(1; __status__=status)
@test (p.fetched, p.phased, p.marked, p.again()) == (3, 4, 5, 6)
end

@testitem "a disk-cached property may be named cache" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using Serialization
mktempdir() do dir
    @test CacheStored(1, dir).cache(2) == 3
    entries = [joinpath(d, f) for (d, _, files) in walkdir(dir) for f in files if endswith(f, ".sjl")]
    @test length(entries) == 1
    # A second object reads the stored value.
    serialize(only(entries), 30)
    @test CacheStored(1, dir).cache(2) == 30
end
end

@testitem "inline children work with a property named cache" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using DynamicObjects
parent = CacheParent(10)
@test parent.child(1).up == 22
@test parent.child(1).cache === parent.cache
@test CacheMounted(10).cache(3).total == 13
@test CacheIndexNamed().entry(:a).label == "entry-a"
@test CacheIndexNamed().entry(:a).cache === :a
end

@testitem "without a property named cache, the field reads as before" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
using DynamicObjects
o = CacheUndeclared(1)
@test o.cache === getfield(o, :cache)
@test o.cache isa DynamicObjects.PropertyCache
@test CacheParent(1).child(1).up == 4
end

@testitem "an input named cache is refused by name" tags=[:core] setup=[PropertyNamedCacheFixtures] begin
refused = (
    :(@dynamicstruct struct CacheInput; cache; end),
    :(@dynamicstruct struct CacheTypedInput; x; cache::Int; end),
    :(@dynamicstruct struct CacheCallInput; cache(k); end),
    :(@dynamicstruct struct CacheMarkedInput; @include cache(key::Symbol); end),
    # The input makes the second declaration of the same name no better.
    :(@dynamicstruct struct CacheBoth; cache; cache(k) = k; end),
)
for ex in refused
    err = expansion_error(ex)
    @test err isa ErrorException
    @test occursin("an input cannot be called `cache`", err.msg)
    @test occursin(string(ex.args[end].args[2]), err.msg)
end
@test expansion_error(:(@dynamicstruct struct CacheBody; x; cache = x; end)) === nothing
end
