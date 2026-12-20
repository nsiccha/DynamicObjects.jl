using TestItemRunner

# `@mmap` DataFrames through DataFramesArrowExt: what a caller gets back from the
# cache file has the element types, values and cache identity of what was computed.

@testmodule ArrowFrameFixtures begin
using DynamicObjects, DataFrames, Dates
export ArrowFrameOwner, arrow_frame, visit_frame, ARROW_FRAME_CALLS, ARROW2_FILES

# `fixtures/arrow2_dataframe.arrow` and `fixtures/arrow2_visits.arrow` hold these two
# frames as Arrow 2.8.1 wrote them for DynamicObjects 0.5.72: `Arrow.write(path, frame)`.
arrow_frame() = DataFrame(
    id = [1, 2, 3],
    name = ["short", "longer than twelve bytes", "ü"],
    note = ["a", missing, "another long string value"],
    day = Date(2025, 1, 1) .+ Day.(0:2),
    at = DateTime(2025, 1, 1, 12, 30, 0, 7) .+ Day.(0:2),
    seen = [DateTime(1960, 2, 3), missing, DateTime(2025, 6, 7, 8, 9, 10)],
)
visit_frame() = DataFrame(
    visit = [(id = 1, at = DateTime(2025)), (id = 2, at = DateTime(2026))],
    span = [(Date(2025), Date(2026)), (Date(2026), Date(2027))],
)
const ARROW2_FILES = (
    frame = joinpath(@__DIR__, "fixtures", "arrow2_dataframe.arrow"),
    visits = joinpath(@__DIR__, "fixtures", "arrow2_visits.arrow"),
)

const ARROW_FRAME_CALLS = Ref(0)
@dynamicstruct struct ArrowFrameOwner
    __cache_base__
    @mmap frame::DataFrame = (ARROW_FRAME_CALLS[] += 1; arrow_frame())
    @mmap visits::DataFrame = (ARROW_FRAME_CALLS[] += 1; visit_frame())
end
end

@testitem "an @mmap DataFrame keeps its element types, values and identity" tags=[:core] setup=[ArrowFrameFixtures] begin
using DynamicObjects, Arrow, DataFrames, Dates
using DataFrames.DataAPI: refpool
using DataFrames.PooledArrays: PooledArray
const DO = DynamicObjects

reload(df) = (path = tempname(); DO.save(Val(:mmap), path, df); DO.load(Val(:mmap), path, DataFrame))

scalars = arrow_frame()
scalars.pooled = PooledArray(["u", "longer than twelve bytes", "u"])
scalars.symbol = [:a, :b, :a]
scalars.fields = [(x = i, s = "field $i", at = DateTime(2025, i)) for i in 1:3]
scalars.lookup = [Dict("k$i" => DateTime(2025, i)) for i in 1:3]
scalars.lists = [Dict("k$i" => ["field $i"]) for i in 1:3]
scalars.nested = [(inner = (at = DateTime(2025, i),),) for i in 1:3]
scalars.optional = NamedTuple{(:x, :s),Tuple{Int,Union{Missing,String}}}[(x = 1, s = "a"), (x = 2, s = missing), (x = 3, s = "c")]
scalars.span = [(DateTime(2025, i), DateTime(2026, i)) for i in 1:3]
back = reload(scalars)
@test names(back) == names(scalars)
for name in names(scalars)
    @test eltype(back[!, name]) == eltype(scalars[!, name])
    @test isequal(back[!, name], scalars[!, name])
end
# Grouping uses a pooled column's pool.
@test refpool(back.pooled) !== nothing
# A frame read from the cache keys the caches of what depends on it as the computed one did.
@test DO.canonical_hash(back) == DO.canonical_hash(scalars)

# A list row is a view of the file, so only its own element type is the saved one.
lists = DataFrame(
    tags = [["x", "a long nested string"], String[], ["y"]],
    times = [[DateTime(2025, 1, 2, 3)], DateTime[], [DateTime(1960), DateTime(2026)]],
    kinds = [[:a, :b], Symbol[], [:c]],
)
back_lists = reload(lists)
for name in names(lists)
    @test all(row -> eltype(row) == eltype(eltype(lists[!, name])), back_lists[!, name])
    @test back_lists[!, name] == lists[!, name]
end

# The columns are read-only, the converted ones included.
for name in (:id, :name, :at)
    @test_throws Exception back[!, name][1] = back[!, name][2]
end
@test isequal(back.name, scalars.name)

@test size(reload(DataFrame())) == (0, 0)
empty_frame = reload(DataFrame(s = String[], at = DateTime[]))
@test size(empty_frame) == (0, 2)
@test eltype.(eachcol(empty_frame)) == [String, DateTime]
end

@testitem "an @mmap DataFrame that Arrow cannot restore is refused, not changed" tags=[:core] begin
using DynamicObjects, Arrow, DataFrames, Dates
const DO = DynamicObjects

dated = DataFrame(r = [(id = 1, at = DateTime(2025))])
@test DO._automatic_mmap_eligible(dated)
for labelled in (DataFrame(r = [(id = 1, kind = :a)]), DataFrame(r = [Dict("kind" => :a)]),
        DataFrame(r = [[(id = 1, kind = :a)]]), DataFrame(r = [missing, (id = 1, kind = :a)]),
        DataFrame(r = [(:a, :b)]))
    path = tempname()
    if pkgversion(Arrow) < v"3"
        DO.save(Val(:mmap), path, labelled)
        @test isequal(DO.load(Val(:mmap), path, DataFrame), labelled)
    else
        @test_throws "cannot restore column r" DO.save(Val(:mmap), path, labelled)
        @test !DO._automatic_mmap_eligible(labelled)   # serialized instead
    end
end

# What only the other version of Arrow reads correctly is never served.
if pkgversion(Arrow) < v"3"
    path = tempname()
    Arrow.write(path, dated; metadata = ["DynamicObjects" => "Arrow 3"])
    @test_throws "written through Arrow 3" DO.load(Val(:mmap), path, DataFrame)
    rm(path)  # a rejected mapping must be removable immediately, also on Windows
else
    for r in (NTuple{2,Union{Missing,Int}}[(1, missing), (2, 3)], Any[(id = 1, kind = :a)])
        @test_throws "cannot restore column r" DO.save(Val(:mmap), tempname(), DataFrame(; r))
    end
end
end

@testitem "Arrow 3 invalid UTF-8 needs @cached or automatic serialization" tags=[:core] begin
using DynamicObjects, Arrow, DataFrames
const DO = DynamicObjects
const calls = Ref(0)
@dynamicstruct struct TextOwner
    __cache_base__
    source
    result = (calls[] += 1; source)
end

function check_storage(df, tier)
    owner = TextOwner(mktempdir(), df)
    context = (; scope=:job, key=(; job=:text), retention=(; max_entries=1, ttl=60.0))
    calls[] = 0
    @test isequal(execute_materialization(context, owner, :result), df)
    observed = materialization_observation(owner, :result)
    @test observed.stored
    @test observed.tier === tier
    clear_mem_caches!(owner)
    @test materialization_state(owner, :result) === :stored
    back = execute_materialization(context, owner, :result)
    @test calls[] == 1
    @test isequal(back, df)
    @test eltype(back.text) == eltype(df.text)
end

large = repeat("x", 1_100_000)
valid = DataFrame(text=[large * "ü"])
check_storage(valid, :mmap)
if pkgversion(Arrow) >= v"3"
    # The Arrow 3 migration promises @cached guidance even if the invalid
    # string is in the nesting probe itself, or beyond the row it sampled.
    bad = String(UInt8[0xff, 0x61])
    for text in ([bad], [[bad]], [missing, bad], [["ok"], ["a", bad]])
        path = tempname()
        @test_throws r"column text.*UTF-8.*@cached" DO.save(Val(:mmap), path, DataFrame(; text))
        @test !isfile(path)
    end
    check_storage(DataFrame(text=[large * String(UInt8[0xff])]), :serialized)
    check_storage(DataFrame(text=[missing, large, bad]), :serialized)
    check_storage(DataFrame(text=[["ok"], [large, bad]]), :serialized)

    # A failed rename over a directory is a storage error, not a format refusal.
    @test_throws Base.IOError DO._try_save_automatic_mmap(mktempdir(), valid)
end
end

@testitem "loading an @mmap DataFrame leaves its strings in the file" tags=[:core] begin
using DynamicObjects, Arrow, DataFrames
const DO = DynamicObjects

df = DataFrame(s = [string(i; pad = 200) for i in 1:20_000])
path = tempname()
DO.save(Val(:mmap), path, df)
DO.load(Val(:mmap), path, DataFrame)
allocated = @allocated back = DO.load(Val(:mmap), path, DataFrame)
@test allocated < filesize(path) ÷ 4
@test back.s[end] == df.s[end]
end

@testitem "a long @mmap DataFrame loads as contiguous columns" tags=[:core] begin
using DynamicObjects, Arrow, DataFrames
const DO = DynamicObjects

df = DataFrame(id = 1:1_100_000)
path = tempname()
DO.save(Val(:mmap), path, df)
back = DO.load(Val(:mmap), path, DataFrame)
@test back.id isa Arrow.ArrowVector
@test back.id == df.id
end

@testitem "a cache file written through Arrow 2 is still a hit" tags=[:core] setup=[ArrowFrameFixtures] begin
using DynamicObjects, Arrow, DataFrames, Dates

expected = arrow_frame()
owner = ArrowFrameOwner(mktempdir())
path = @cache_path owner.frame
mkpath(dirname(path))
cp(ARROW2_FILES.frame, path)
ARROW_FRAME_CALLS[] = 0
@test isequal(owner.frame, expected)
@test ARROW_FRAME_CALLS[] == 0
for name in names(expected)
    @test eltype(owner.frame[!, name]) == eltype(expected[!, name])
end

# Arrow 3 must release the rejected mapping before recovery unlinks this file.
path = @cache_path owner.visits
mkpath(dirname(path))
cp(ARROW2_FILES.visits, path)
if pkgversion(Arrow) >= v"3"
    @test_throws "nested column visit, span" DynamicObjects.load(Val(:mmap), path, DataFrame)
    rm(path)
    cp(ARROW2_FILES.visits, path)
end
for recomputed in (pkgversion(Arrow) < v"3" ? (0, 0) : (1, 0))
    ARROW_FRAME_CALLS[] = 0
    visits = ArrowFrameOwner(owner.__cache_base__).visits
    @test isequal(visits, visit_frame())
    @test eltype.(eachcol(visits)) == eltype.(eachcol(visit_frame()))
    @test ARROW_FRAME_CALLS[] == recomputed
end
@test isequal(owner.frame, expected)  # a successful mapping remains usable
end

@testitem "a damaged @mmap DataFrame file is recomputed" tags=[:core] setup=[ArrowFrameFixtures] begin
using DynamicObjects, Arrow, DataFrames

owner = ArrowFrameOwner(mktempdir())
@test isequal(owner.frame, arrow_frame())
path = @cache_path owner.frame
intact = read(path)
zeroed_footer = copy(intact)
zeroed_footer[end-150:end-10] .= 0
damaged = [
    "empty" => UInt8[],
    "leading magic only" => intact[1:8],
    "cut in half" => intact[1:end÷2],
    "last byte missing" => intact[1:end-1],
]
# Arrow 2 does not read the footer: the rows before it still load correctly.
pkgversion(Arrow) < v"3" || push!(damaged, "footer overwritten" => zeroed_footer)
for (label, bytes) in damaged
    # Each successful read can keep its file mapped. Start the next case
    # at a fresh path so Windows never has to replace a live mapping.
    base = mktempdir()
    reader = ArrowFrameOwner(base)
    damaged_path = @cache_path reader.frame
    mkpath(dirname(damaged_path))
    write(damaged_path, bytes)
    ARROW_FRAME_CALLS[] = 0
    @testset "$label" begin
        @test isequal(reader.frame, arrow_frame())
        @test ARROW_FRAME_CALLS[] == 1
        @test isequal(ArrowFrameOwner(base).frame, arrow_frame())
        @test ARROW_FRAME_CALLS[] == 1
    end
end
end
