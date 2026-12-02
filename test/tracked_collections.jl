using TestItemRunner

@testmodule TrackedCollectionFixtures begin
using DynamicObjects
export CollectionStore, CollectionChild, CollectionHolder, retained_fixture

@dynamicstruct struct CollectionStore
    root::String
    request = "retained"
    __cache_base__ = root
    @state entries = TrackedDict{Symbol,Any}()
    ids = sort!(collect(keys(entries)))
    count = length(ids)
    @cached disk_count = length(entries)
    indexed(key) = get(entries, key, nothing)
    banner = string(request, ":", count)
    total = sum((child.count for child in values(entries)); init=0)
end

@dynamicstruct struct CollectionChild
    __parent__ = nothing
    count = length(__parent__.entries)
end

@dynamicstruct struct CollectionHolder
    collection
    count = length(collection)
    total = sum((child.count for child in values(collection)); init=0)
end

function retained_fixture()
    value = Ref(42)
    (TrackedDict(:kept => value), WeakRef(value))
end
end

@testitem "TrackedDict dictionary operations and no-op versions" begin
using DynamicObjects

source = Dict(:a => 1)
d = TrackedDict{Symbol,Int}(source)
source[:b] = 2
@test d == Dict(:a => 1)
@test TrackedDict(:a => 1, :b => 2) == Dict(:a => 1, :b => 2)
@test TrackedDict{Symbol,Int}(:a => 1) == d
@test isempty(TrackedDict())
@test keytype(d) === Symbol && valtype(d) === Int
@test empty(d) isa TrackedDict{Symbol,Int}

changes = Ref(0)
on_change!(() -> changes[] += 1, d)
version = tracked_version(d)
@test get!(d, :a, 99) == 1
@test get!(() -> error("must not run"), d, :a) == 1
@test get(d, :missing, 4) == 4
@test get(() -> 5, d, :missing) == 5
@test get(() -> error("must not run"), d, :a) == 1
@test setindex!(d, 1, :a) === d
@test delete!(d, :missing) === d
@test pop!(d, :missing, 5) == 5
@test_throws KeyError pop!(d, :missing)
@test_throws KeyError d[:missing]
@test_throws ErrorException get!(() -> error("initializer"), d, :failed)
@test_throws InexactError setindex!(d, 1.5, :a)
@test !haskey(d, :failed)
@test tracked_version(d) == version
@test changes[] == 0

@test get!(() -> 2, d, :b) == 2
@test tracked_version(d) == version + 1
d[:a] = 3
@test tracked_version(d) == version + 2
@test pop!(d, :b) == 2
@test tracked_version(d) == version + 3
@test pop!(d) == (:a => 3)
@test tracked_version(d) == version + 4
@test empty!(d) === d
@test tracked_version(d) == version + 4
d[:c] = 4
@test empty!(d) === d
@test changes[] == 6
@test isempty(d)
@test notify_change!(d) == version + 7
@test changes[] == 7

# Equal mutable values are still different retained objects.
refs = TrackedDict(:a => [1])
v = tracked_version(refs)
refs[:a] = [1]
@test tracked_version(refs) == v + 1
refs[:a] = refs[:a]
@test tracked_version(refs) == v + 1
end

@testitem "TrackedDict snapshot enumeration and strong retention" setup=[TrackedCollectionFixtures] begin
using DynamicObjects

d = TrackedDict(:a => Ref(1), :b => Ref(2))
saved_pairs, saved_keys, saved_values = pairs(d), keys(d), values(d)
first_pair, iteration = iterate(d)
copied = copy(d)
@test copied isa TrackedDict{Symbol,Base.RefValue{Int}}
@test copied[:a] === d[:a]
empty!(d)
d[:c] = Ref(3)
rest, done = iterate(d, iteration)
@test iterate(d, done) === nothing
@test Set(first.((first_pair, rest))) == Set([:a, :b])
@test Set(first.(saved_pairs)) == Set(saved_keys) == Set([:a, :b])
@test Set(x[] for x in saved_values) == Set([1, 2])
@test Set(keys(copied)) == Set([:a, :b])
@test collect(d) == [:c => d[:c]]

retained, weak = retained_fixture()
GC.gc()
@test weak.value !== nothing
@test weak.value === retained[:kept]
delete!(retained, :kept)
GC.gc()
@test weak.value === nothing
end

@testitem "TrackedDict concurrent insertion, snapshots and observer locks" begin
using DynamicObjects

d = TrackedDict{Int,Vector{Int}}()
calls = Threads.Atomic{Int}(0)
start = Base.Event()
tasks = [Threads.@spawn begin
    wait(start)
    get!(d, 1) do
        Threads.atomic_add!(calls, 1)
        yield()
        [42]
    end
end for _ in 1:32]
notify(start)
results = fetch.(tasks)
@test calls[] == 1
@test all(value -> value === d[1], results)

v = tracked_version(d)
writers = [Threads.@spawn begin
        d[i] = [i]
        all(p -> only(last(p)) == (first(p) == 1 ? 42 : first(p)), collect(d))
    end for i in 2:201]
@test all(fetch.(writers))
@test length(d) == 201
@test tracked_version(d) == v + 200

# A different task can acquire the lock inside each observer. This also tests
# reentrant mutations made by an initializer and a throwing observer.
observed = Bool[]
on_change!(d) do
    unlocked = fetch(Threads.@spawn begin
        got = trylock(d.state.lock)
        got && unlock(d.state.lock)
        got
    end)
    push!(observed, unlocked)
end
get!(d, 202) do
    d[203] = [203]
    [202]
end
@test observed == [true, true]
@test_throws ErrorException get!(d, 204) do
    d[205] = [205]
    error("outer initializer failed")
end
@test !haskey(d, 204) && haskey(d, 205)
@test observed == [true, true, true]
on_change!(() -> error("observer failed"), d)
@test_logs (:error, r"tracked-value observer threw") match_mode=:any delete!(d, 205)
@test !haskey(d, 205)
end

@testitem "TrackedDict first sync, disk invalidation, state and remounts" setup=[TrackedCollectionFixtures] begin
using DynamicObjects

mktempdir() do root
    store = CollectionStore(root)
    entries = store.entries
    @test store.count == store.disk_count == 0
    @test store.indexed(:a) === nothing
    disk = @cache_path store.disk_count
    @test isfile(disk)
    # No sync before the first computation: the first read is the baseline.
    entries[:a] = 1
    changed = sync!(store)
    @test Set([:ids, :count, :disk_count, :indexed]) ⊆ Set(changed)
    @test !isfile(disk)
    @test store.entries === entries
    @test store.count == store.disk_count == 1
    @test store.indexed(:a) == 1
    @test isempty(sync!(store))
    delete!(entries, :missing)
    entries[:a] = 1
    @test isempty(sync!(store))
    entries[:a] = 2
    sync!(store)
    @test store.indexed(:a) == 2

    view = remount(store; request="request")
    @test view.entries === entries
    @test view.banner == "request:1"
    entries[:b] = 3
    sync!(view)
    @test view.banner == "request:2"
    @test store.count == 2
    clear_mem_caches!(view)
    @test store.entries === view.entries === entries
    @test length(entries) == 2
    empty!(entries)
    sync!(view)
    @test view.banner == "request:0"
    @test store.entries === entries
end
end

@testitem "TrackedDict nested objects, tracked values and parent reads" setup=[TrackedCollectionFixtures] begin
using DynamicObjects

mktempdir() do root
    child = CollectionStore(root)
    dict = TrackedDict(:child => child)
    holder = CollectionHolder(dict)
    other_holder = CollectionHolder(dict)
    @test holder.total == other_holder.total == 0
    child.entries[:a] = 1
    @test :total in sync!(holder)
    @test :total in sync!(other_holder)
    @test holder.total == other_holder.total == 1
    @test holder.collection === dict
    @test isempty(sync!(holder))

    # Collections nested directly in another collection or a plain container.
    nested = TrackedDict(:child => child.entries)
    for collection in (nested, [child.entries], (child.entries,), Dict(:x => child.entries))
        parent = CollectionHolder(collection)
        parent.count
        sync!(parent)
        parent.count
        notify_change!(child.entries)
        @test :count in sync!(parent)
    end

    # Self references terminate and a stable cycle stays stable.
    cycle = TrackedDict{Symbol,Any}()
    cycle[:self] = cycle
    parent = CollectionHolder(cycle)
    @test parent.count == 1
    sync!(parent)
    @test isempty(sync!(parent))
    cycle[:another] = 1
    @test :count in sync!(parent)
    @test parent.count == 2

    # A retained child reading its parent follows parent membership changes.
    owner = CollectionStore(joinpath(root, "owner"))
    retained_child = CollectionChild(; __parent__=owner)
    owner.entries[:child] = retained_child
    @test owner.total == 1
    sync!(owner)
    owner.entries[:second] = CollectionChild(; __parent__=owner)
    sync!(owner)
    @test retained_child.count == 2
    @test owner.total == 4
    @test any(e -> e.object === retained_child, mem_cache_entries(owner))

    path = joinpath(root, "input.txt")
    write(path, "first")
    file = TrackedFile(path; read=p -> read(p, String), version=:hash)
    files = CollectionHolder(TrackedDict(:file => file))
    @test files.count == 1
    @test read(file) == "first"
    write(path, "second")
    @test :count in sync!(files)
    @test read(file) == "second"
    @test files.count == 1
    @test isempty(sync!(files))
end
end
