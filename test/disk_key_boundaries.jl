using TestItemRunner

@testmodule DiskBoundaryFixtures begin
using DynamicObjects
export BoundaryOwner, BOUNDARY_CALLS

const BOUNDARY_CALLS = Ref(0)
@dynamicstruct struct BoundaryOwner
    @cached f(args...; kwargs...) = (BOUNDARY_CALLS[] += 1; (args, NamedTuple(kwargs)))
    @cached f_a(arg) = (BOUNDARY_CALLS[] += 1; (:other_property, arg))
    @cached f_a_b = (BOUNDARY_CALLS[] += 1; :bare_property)
    @struct child(arg) = begin
        @cached result = (BOUNDARY_CALLS[] += 1; arg)
    end
end
end

@testitem "distinct Symbol calls reload their own persisted results" tags=[:core] setup=[DiskBoundaryFixtures] begin
using DynamicObjects
const DO = DynamicObjects

# Each access uses a new owner: neither a memory hit nor recomputation can hide a
# disk collision. Exercise both writer orders and then reload both entries.
cases = (
    ((:a_b,), (:a, :b)),
    ((Symbol("1"),), (1,)),
    ((Symbol("true"),), (true,)),
    ((Symbol("a/b"),), (:aoverb,)),
    ((Symbol(DO.canonical_hash("text")),), ("text",)),
    ((:A,), (:a,)),
    ((Symbol("a:b"),), (Symbol("a%3Ab"),)),
)
for pair in cases, (left, right) in (pair, reverse(pair))
    mktempdir() do base
        owner() = BoundaryOwner(; __cache_base__=base, __status__=nothing)
        BOUNDARY_CALLS[] = 0
        @test !isequal(left, right)
        @test lowercase(DO.cache_segment(:f, left...)) != lowercase(DO.cache_segment(:f, right...))
        for args in (left, right, left, right)
            @test isequal(owner().f(args...), (args, (;)))
        end
        @test BOUNDARY_CALLS[] == 2
        @test length(readdir(owner().__cache_path__)) == 2
    end
end
end

@testitem "property and keyword boundaries are part of disk identity" tags=[:core] setup=[DiskBoundaryFixtures] begin
using DynamicObjects
const DO = DynamicObjects

mktempdir() do base
    owner() = BoundaryOwner(; __cache_base__=base, __status__=nothing)
    BOUNDARY_CALLS[] = 0
    for _ in 1:2
        @test owner().f(:a_b) == ((:a_b,), (;))
        @test owner().f_a(:b) == (:other_property, :b)
        @test owner().f_a_b == :bare_property
        @test owner().f(; a=1) == ((), (a=1,))
        @test owner().f(Symbol(DO.canonical_hash(:a => 1))) == ((Symbol(DO.canonical_hash(:a => 1)),), (;))
        @test owner().f(:a => 1) == ((:a => 1,), (;))
    end
    @test BOUNDARY_CALLS[] == 6
    @test length(readdir(owner().__cache_path__)) == 6
    # Unseen indexed entries must be cleared without deleting another property's file.
    @test DO.clear_cache!(owner(), :f) == [:f]
    @test (@cache_status owner().f(:a_b)) == :unstarted
    @test (@cache_status owner().f(; a=1)) == :unstarted
    @test (@cache_status owner().f_a(:b)) == :ready
    @test (@cache_status owner().f_a_b) == :ready
    @test length(readdir(owner().__cache_path__)) == 2
end
end

@testitem "inline-child directories separate Symbol and numeric indices" tags=[:core] setup=[DiskBoundaryFixtures] begin
using DynamicObjects

mktempdir() do base
    owner() = BoundaryOwner(; __cache_base__=base, __status__=nothing)
    BOUNDARY_CALLS[] = 0
    for _ in 1:2
        @test owner().child(Symbol("1")).result === Symbol("1")
        @test owner().child(1).result === 1
    end
    @test BOUNDARY_CALLS[] == 2
    @test owner().child(Symbol("1")).__cache_path__ != owner().child(1).__cache_path__
    @test length(readdir(owner().__cache_path__)) == 2
    DynamicObjects.clear_cache!(owner().child(Symbol("1")), :result)
    @test (@cache_status owner().child(Symbol("1")).result) == :unstarted
    @test (@cache_status owner().child(1).result) == :ready
end
end

@testitem "legacy entries are left alone and never used as a fallback" tags=[:core] setup=[DiskBoundaryFixtures] begin
using DynamicObjects, Serialization

mktempdir() do base
    owner() = BoundaryOwner(; __cache_base__=base, __status__=nothing)
    dir = owner().__cache_path__
    mkpath(dir)
    for file in ("f_north_east.sjl", "f_a_b.sjl")
        serialize(joinpath(dir, file), :contaminated_legacy_value)
    end
    mkpath(joinpath(dir, "child_1"))
    serialize(joinpath(dir, "child_1", "result.sjl"), :contaminated_legacy_value)
    BOUNDARY_CALLS[] = 0
    for _ in 1:2
        @test owner().f(:north_east) == ((:north_east,), (;))
        @test owner().f_a_b == :bare_property
        @test owner().child(1).result === 1
    end
    @test BOUNDARY_CALLS[] == 3
    @test deserialize(joinpath(dir, "f_north_east.sjl")) === :contaminated_legacy_value
    @test deserialize(joinpath(dir, "child_1", "result.sjl")) === :contaminated_legacy_value
    clear_disk_caches!(owner())
    @test !isfile(joinpath(dir, "f_north_east.sjl"))
    @test !isfile(joinpath(dir, "f_a_b.sjl"))
    @test (@cache_status owner().f(:north_east)) == :unstarted
    @test (@cache_status owner().f_a_b) == :unstarted
end
end

@testitem "disk segments are bounded portable names with unambiguous ownership" tags=[:core] begin
using DynamicObjects
const DO = DynamicObjects

# Sanitized/truncated hints can coincide. Full property identities must still differ,
# and case folding must not introduce aliases. No Windows filesystem is assumed here.
names = Symbol.( ["f", "f_a", "F", "CON", "NUL", "aux", "com1", "a/b", "a_b", "a:b",
    "a%3Ab", "a\\b", "a*b?c|d<e>\"f", "a\tb", "..", "trailing. ", "λ"^300,
    "p"^300 * "a", "p"^300 * "b"] )
segments = [DO.cache_segment(name, Symbol("x"^1000), 1; a=2) for name in names]
@test allunique(lowercase.(segments))
owners = [DO._disk_prefix(name) => name for name in names]
for (name, segment) in zip(names, segments)
    @test ncodeunits(segment) <= DO._CACHE_SEGMENT_MAX
    @test occursin(r"^[A-Za-z0-9_]+$", segment)
    @test DO._disk_owner(owners, segment * "_v1.2.3") === name
end
@test DO._disk_owner(owners, "unrelated_file") === nothing
@test DO.cache_segment(:f, :north_east) != "f_north_east"
@test DO.cache_segment(:f) != "f"
end
