using TestItemRunner

# The persistent stores (`PersistentSet`, `LazyPersistentDict`, `SharedFileTracker`
# and `@persist`) keep user data in one serialized file, rewritten whole on every
# change. A write used to truncate the file and then stream into it, so a writer
# that died mid-write left a partial file that the next load could not read, and
# the data was gone (snag `persistentset-re-d5536a91`, Recipes' four stores).

@testmodule PersistentStoreFixtures begin
using DynamicObjects, Serialization
export Explodes, ShortIO, PersistApp, PERSIST_BASE, PersistedOwner

# Serializing this writes part of the stream, then throws: a writer failing mid-write.
struct Explodes end
function Serialization.serialize(s::Serialization.AbstractSerializer, ::Explodes)
    Serialization.serialize(s, repeat("x", 100_000))
    error("serialization failed mid-write")
end

# A stream that takes none of the bytes it is given, as a full disk did for a large
# write while the stream reported nothing.
struct ShortIO <: IO end
Base.write(::ShortIO, ::UInt8) = 0
Base.unsafe_write(::ShortIO, ::Ptr{UInt8}, ::UInt) = 0

const PERSIST_BASE = Ref("")
@dynamicstruct struct PersistApp
    __cache_base__ = PERSIST_BASE[]
    @cached items = Any["a"]
end

# An application root holding its records in a file-backed `TrackedDict`, built anew
# per request as HTMXObjects' default fresh-per-request root is.
@dynamicstruct struct PersistedOwner
    dir::String
    @state entries = TrackedDict{String,Int}("a" => 1; path = joinpath(dir, "owner.sjl"))
    total = sum(values(entries))
end
end

@testitem "a store write that fails mid-stream leaves the file and the store unchanged" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects, Serialization

dir = mktempdir()
path = joinpath(dir, ".", "set.sjl")
s = PersistentSet(path)
push!(s, "a")
push!(s, "b")
before = read(path)
@test_throws ErrorException push!(s, Explodes())
@test read(path) == before
@test Set(collect(s)) == Set(["a", "b"])
@test DynamicObjects.Serialization.deserialize(path) == Set(["a", "b"])
# This fixture bypasses the path constructor. Use the same resolved path as
# the real handle, even when the temporary directory uses a Windows short name.
bad = PersistentSet(ReentrantLock(), s.path, Set{Any}(["a", Explodes()]))
@test_throws "serialization failed mid-write" pop!(bad, "a")
@test "a" in bad
@test read(path) == before
@test readdir(dir) == ["set.sjl"] # the failed writes left no temporary file

dict_path = joinpath(dir, "dict.sjl")
d = LazyPersistentDict(dict_path, Dict{Any,Any}())
d["a"] = 1
before = read(dict_path)
@test_throws ErrorException (d["x"] = Explodes())
@test !haskey(d, "x")
@test_throws ErrorException get!(() -> Explodes(), d, "y")
@test !haskey(d, "y")
d.data["bad"] = Explodes() # in memory only, so the next write fails
@test_throws ErrorException delete!(d, "a")
@test d["a"] == 1
delete!(d.data, "bad")
@test read(dict_path) == before
@test Dict(LazyPersistentDict(dict_path, Dict{Any,Any}())) == Dict("a" => 1)

# A seed whose write fails is undone, so the next operation seeds again.
seeded_path = joinpath(dir, "seeded.sjl")
seeds = Ref(0)
seeded = LazyPersistentDict(seeded_path, Dict{Any,Any}(); seed! = data -> begin
    seeds[] += 1
    data["s"] = seeds[] == 1 ? Explodes() : 1
end)
@test_throws ErrorException length(seeded)
@test !isfile(seeded_path)
@test length(seeded) == 1
@test Serialization.deserialize(seeded_path) == Dict("s" => 1)

tracker_path = joinpath(dir, "keys.sjl")
tracker = SharedFileTracker(tracker_path)
record!(tracker, :a)
before = read(tracker_path)
@test_throws ErrorException record!(tracker, Explodes())
@test read(tracker_path) == before
@test load_keys(tracker) == Set([:a])

PERSIST_BASE[] = joinpath(dir, "cache")
app = PersistApp()
@test app.items == ["a"]
entry = @cache_path app.items
before = read(entry)
push!(app.items, Explodes())
@test_throws ErrorException @persist app.items
@test read(entry) == before
pop!(app.items)
push!(app.items, "b")
@persist app.items
@test Serialization.deserialize(entry) == ["a", "b"]
end

@testitem "a store write the stream accepts only in part raises before it is published" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects, Serialization

@test_throws ErrorException Serialization.serialize(DynamicObjects._CheckedWrites(ShortIO()), [1, 2, 3])
# The case that needs the check: on Linux, a full device takes a 1 MiB array write
# without the stream reporting an error.
if Sys.islinux() && ispath("/dev/full")
    @test_throws ErrorException DynamicObjects._save_store_file("/dev/full", Dict("k" => rand(UInt8, 2^20)))
end
end

@testitem "store files keep bare names, symlinks and permission bits" tags=[:core] begin
using DynamicObjects

cd(mktempdir()) do
    s = PersistentSet("bare.sjl")
    push!(s, 1)
    @test collect(PersistentSet("bare.sjl")) == [1]
    @test readdir() == ["bare.sjl"]
end

if !Sys.iswindows()
    dir = mktempdir()
    target = joinpath(dir, "target.sjl")
    link = joinpath(dir, "link.sjl")
    push!(PersistentSet(target), "a")
    chmod(target, 0o600)
    symlink(target, link)
    push!(PersistentSet(link), "b")
    @test islink(link)
    @test Set(collect(PersistentSet(target))) == Set(["a", "b"])
    @test filemode(target) & 0o777 == 0o600
end
end

@testitem "a store survives its writer being killed mid-write" tags=[:core] begin
using DynamicObjects

dir = mktempdir()
path = joinpath(dir, "set.sjl")
ready = joinpath(dir, "ready")
log = joinpath(dir, "writer.log")
s = PersistentSet(path)
push!(s, "a")
push!(s, "b")
script = normpath(joinpath(dirname(pathof(DynamicObjects)), "..", "test", "fixtures", "persistent_store_kill.jl"))
project = dirname(Base.active_project())
writer = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$project $script $path $ready`;
    stdout=log, stderr=log); wait=false)
deadline = time() + 300
while !isfile(ready) && process_running(writer) && time() < deadline
    sleep(0.1)
end
@test isfile(ready) # the writer is inside its write
isfile(ready) || print(read(log, String))
kill(writer, Base.SIGKILL)
wait(writer)
@test DynamicObjects.Serialization.deserialize(path) == Set(["a", "b"])
end

# Application-owned records kept across requests and restarts (snag
# `persisted-owned-1e0d0bfa`, Hut101's project store): a `TrackedDict` with a `path`.

@testitem "a TrackedDict with a path writes each change before publishing it" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects, Serialization

dir = mktempdir()
path = joinpath(dir, "sub", "store.sjl")
d = TrackedDict{String,Any}("seed" => 0; path)
@test !ispath(path) # nothing is read or written at construction
@test d["seed"] == 0
@test Serialization.deserialize(path) == Dict("seed" => 0) # the initial entries are the first content
changes = Ref(0)
on_change!(() -> changes[] += 1, d)
version = tracked_version(d)
d["a"] = 1
@test Serialization.deserialize(path) == Dict("seed" => 0, "a" => 1)
@test tracked_version(d) > version
@test changes[] == 1
@test get!(() -> 2, d, "b") == 2
@test get!(() -> 3, d, "b") == 2
@test pop!(d, "seed") == 0
delete!(d, "a")
@test Serialization.deserialize(path) == Dict("b" => 2)
# A change made inside a get! initializer is written with the insertion.
inserted = get!(d, "c") do
    d["inner"] = 4
    5
end
@test inserted == 5
@test Serialization.deserialize(path) == Dict("b" => 2, "inner" => 4, "c" => 5)

# A write that throws leaves the file, the entries and the version unchanged.
before = read(path)
version = tracked_version(d)
seen = changes[]
@test_throws ErrorException (d["x"] = Explodes())
@test_throws ErrorException get!(() -> Explodes(), d, "y")
@test !haskey(d, "x") && !haskey(d, "y")
@test read(path) == before
@test tracked_version(d) == version && changes[] == seen
box = Ref{Any}(1)
d["box"] = box
before = read(path)
version = tracked_version(d)
box[] = Explodes() # an in-place edit whose notify_change! cannot be written
@test_throws ErrorException notify_change!(d)
box[] = 1
@test read(path) == before && tracked_version(d) == version
delete!(d, "box")
@test readdir(dirname(path)) == ["store.sjl"] # no temporary file left behind

# One live dictionary per file: every construction for it returns that dictionary.
@test TrackedDict{String,Any}(; path) === d
@test TrackedDict{String,Any}("ignored" => 1; path) === d && !haskey(d, "ignored")
cd(dirname(path)) do
    @test TrackedDict{String,Any}(; path = "store.sjl") === d
end
@test_throws ArgumentError TrackedDict{String,Int}(; path)
# Also through a symlinked directory, named before its subdirectory exists.
realdir = mkpath(joinpath(dir, "real"))
link = joinpath(dir, "link")
symlink(realdir, link)
linked = TrackedDict{String,Int}(; path = joinpath(link, "new", "s.sjl"))
linked["a"] = 1
@test TrackedDict{String,Int}(; path = joinpath(realdir, "new", "s.sjl")) === linked

empty!(d)
@test Serialization.deserialize(path) == Dict{String,Any}()
@test copy(d) isa TrackedDict && copy(d) !== d
end

@testitem "per-request TrackedDict constructions on one file keep every concurrent change" tags=[:core] begin
using DynamicObjects, Serialization

path = joinpath(mktempdir(), "store.sjl")
@sync for i in 1:64
    Threads.@spawn TrackedDict{String,Int}(; path)["k$i"] = i
end
store = TrackedDict{String,Int}(; path)
@test length(store) == 64
@test Serialization.deserialize(path) == Dict("k$i" => i for i in 1:64)
end

@testitem "sync! refreshes values derived from a TrackedDict with a path" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects

dir = mktempdir()
first_request = PersistedOwner(dir)
@test first_request.total == 1
first_request.entries["b"] = 2
sync!(first_request)
@test first_request.total == 3
second_request = PersistedOwner(dir)
@test second_request.entries === first_request.entries
@test second_request.total == 3
end

@testitem "a TrackedDict with a path survives a restart" tags=[:core] begin
using DynamicObjects

dir = mktempdir()
path = joinpath(dir, "store.sjl")
d = TrackedDict{String,Int}("seed" => 0; path)
d["a"] = 1
delete!(d, "seed")
emptied = joinpath(dir, "emptied.sjl")
empty!(TrackedDict{String,Int}("seed" => 0; path = emptied))
# A new process with the same declaration reads what this one committed: the
# initial entries apply to neither file, and the emptied one stays empty.
code = """
using DynamicObjects
d = TrackedDict{String,Int}("seed" => 0; path = $(repr(path)))
e = TrackedDict{String,Int}("seed" => 0; path = $(repr(emptied)))
print(sort(collect(pairs(d))), "|", length(e))
"""
project = dirname(Base.active_project())
@test read(`$(Base.julia_cmd()) --startup-file=no --project=$project -e $code`, String) == "[\"a\" => 1]|0"
end

@testitem "a missing symlink target has one writer before and after the first save" tags=[:core] begin
using DynamicObjects, Serialization

if !Sys.iswindows()
    for relative in (false, true), open_link_first in (false, true), write_link_first in (false, true)
        local dir = mktempdir()
        target = joinpath(dir, "data", "db")
        folder = mkpath(joinpath(dir, "links"))
        alias = joinpath(folder, "alias")
        middle = joinpath(dir, "middle")
        symlink(relative ? "../middle" : middle, alias)
        symlink(relative ? "data/db" : target, middle)
        open_store(p) = TrackedDict{String,Int}(path=p)
        a, b = open_link_first ? (open_store(alias), open_store(target)) :
                                  reverse((open_store(target), open_store(alias)))
        @test a === b
        @test !ispath(target)
        x, y = write_link_first ? (a, b) : (b, a)
        x["first"] = 1
        @test y["first"] == 1
        x["second"] = 2
        y["third"] = 3
        @test deserialize(target) == Dict("first"=>1, "second"=>2, "third"=>3)
        @test islink(alias) && islink(middle) && open_store(alias) === a
        rm(alias)
        other = joinpath(dir, "other")
        symlink(other, alias)
        a["fourth"] = 4
        @test !ispath(other) && deserialize(target)["fourth"] == 4
        @test open_store(alias) !== a
    end
    dir = mktempdir()
    symlink("./b", joinpath(dir, "a"))
    symlink("./a", joinpath(dir, "b"))
    @test_throws ArgumentError TrackedDict(path=joinpath(dir, "a"))
    for make in (PersistentSet, LazyPersistentDict)
        target = joinpath(dir, string(make))
        alias = target * "-link"
        symlink(basename(target), alias)
        handle = make(alias)
        if make === PersistentSet
            push!(handle, 1)
            @test PersistentSet(target) === handle
            @test deserialize(target) == Set([1])
        else
            handle[1] = 2
            @test deserialize(target) == Dict(1=>2)
        end
        @test islink(alias)
    end
end
end

@testitem "PersistentSet handles share complete commits and retain iteration snapshots" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects, Serialization

path = joinpath(mktempdir(), "set")
s = PersistentSet(path)
@test push!(s, "a") === s
t = PersistentSet(path)
@test s === t
saved = joinpath(dirname(path), "handle")
serialize(saved, s)
@test deepcopy(s) === s
push!(t, "b")
@test deserialize(saved) === s
@test "b" in s && deserialize(path) == Set(["a", "b"])
before = read(path)
@test_throws ErrorException push!(s, Explodes())
@test read(path) == before && Set(collect(t)) == Set(["a", "b"])
first_item, cursor = iterate(s)
@test pop!(s, "a") === s
@test !("a" in t) && deserialize(path) == Set(["b"])
push!(t, "c")
@test deserialize(path) == Set(["b", "c"])
second_item, cursor = iterate(s, cursor)
@test Set([first_item, second_item]) == Set(["a", "b"])
@test iterate(s, cursor) === nothing
@sync for i in 1:32
    Threads.@spawn push!(PersistentSet(path), i)
end
@test deserialize(path) == Set(collect(s)) == Set(Any["b", "c", 1:32...])

function save_cycle(path)
    handle = PersistentSet(path)
    push!(handle, handle)
    WeakRef(handle)
end
for T in (Any, PersistentSet)
    cycle_path = joinpath(dirname(path), "cycle-$T")
    serialize(cycle_path, Set{T}())
    ref = save_cycle(cycle_path)
    GC.gc()
    @test ref.value === nothing
    cycle = PersistentSet(cycle_path)
    @test only(collect(cycle)) === cycle
    @test collect(cycle) isa Vector{T}
end
end

@testitem "LazyPersistentDict commits each typed edit once" tags=[:core] begin
using DynamicObjects, OrderedCollections, Serialization

struct Input
    conversions::Base.RefValue{Int}
end
function Base.convert(::Type{Int}, x::Input)
    x.conversions[] += 1
    x.conversions[] > 1 && error("second conversion")
    100
end
dir = mktempdir()
path = joinpath(dir, "ordered")
original = OrderedDict{String,Int}()
d = LazyPersistentDict(path, original)
x, y = Input(Ref(0)), Input(Ref(0))
@test setindex!(d, x, "z") === x
@test get!(() -> y, d, "a") === y
@test get!(() -> error("hit"), d, "a") == 100
@test x.conversions[] == y.conversions[] == 1
@test isempty(original)
@test keys(d) == ["z", "a"]
@test deserialize(path) isa typeof(original)
@test pairs(LazyPersistentDict(path, typeof(original)())) == pairs(d)
before = read(path)
@test_throws ErrorException (d["missing"] = x)
@test !haskey(d, "missing") && read(path) == before
@test delete!(d, "z") === d
@test collect(deserialize(path)) == pairs(d) == ["a"=>100]

attempts = Ref(0)
seeded = LazyPersistentDict(joinpath(dir, "seed"), original; seed! = values -> begin
    attempts[] += 1
    values["n"] = attempts[]
    attempts[] == 1 && error("seed failed")
end)
@test_throws ErrorException length(seeded)
@test seeded["n"] == 2 && isempty(original)
end

@testitem "a caught nested get! undoes only its own edits" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects, Serialization

struct RejectedKey end
Base.convert(::Type{String}, ::RejectedKey) = "seed" # not isequal, so Dict rejects it

path = joinpath(mktempdir(), "nested")
d = TrackedDict{String,Any}("seed"=>1, "nullable"=>nothing; path)
@test d["seed"] == 1
seen = Ref(0)
on_change!(() -> seen[] += 1, d)
version = tracked_version(d)
result = get!(d, "outer") do
    d["before"] = 4
    @test_throws "not a valid key for type String" get!(() -> 7, d, RejectedKey())
    @test d["seed"] == 1
    @test_throws "inner failed" get!(d, "inner") do
        d["side"] = 7
        delete!(d, "seed")
        d["before"] = 8
        get!(d, "deep") do
            pop!(d, "nullable")
            pop!(d, "side", 0)
            pop!(d)
            empty!(d)
            9
        end
        notify_change!(d)
        error("inner failed")
    end
    @test d["before"] == 4 && d["seed"] == 1
    @test get!(d, "success") do
        @test_throws "deep failure" get!(d, "failed") do
            empty!(d)
            error("deep failure")
        end
        6
    end == 6
    2
end
expected = Dict{String,Any}("seed"=>1, "nullable"=>nothing, "before"=>4, "outer"=>2, "success"=>6)
@test result == 2
@test Dict(d) == deserialize(path) == expected
@test seen[] == 1 && tracked_version(d) == version + 1
before = read(path)
@test_throws "uncaught" get!(d, "outer2") do
    get!(d, "inner2") do
        empty!(d)
        error("uncaught")
    end
end
@test_throws "serialization failed" get!(d, "outer3") do
    get!(() -> 7, d, "inner3")
    Explodes()
end
@test read(path) == before && Dict(d) == expected
@test seen[] == 1 && tracked_version(d) == version + 1
end

@testitem "restoring a nested TrackedDict reconnects it, deepcopy detaches it" tags=[:core] begin
using DynamicObjects, Serialization

function save_outer(path, child)
    parent = TrackedDict{String,Any}(; path)
    parent["children"] = (child, child)
    WeakRef(parent)
end

dir = mktempdir()
path, outer = joinpath(dir, "inner"), joinpath(dir, "outer")
child = TrackedDict{String,Int}("base"=>1; path)
@test child["base"] == 1
parent_ref = save_outer(outer, child)
direct = deepcopy(child)
child["a"] = 2
GC.gc()
@test parent_ref.value === nothing
parent = TrackedDict{String,Any}(path=outer)
x, y = parent["children"]
@test x === child && y === child
x["b"] = 3
expected = Dict("base"=>1, "a"=>2, "b"=>3)
@test Dict(child) == deserialize(path) == expected
snapshot = deepcopy(parent)
@test snapshot["children"][1] === snapshot["children"][2] !== child
snapshot["children"][1]["deep"] = 4
direct["copy"] = 5
@test deserialize(path) == Dict(child) == expected
@test !haskey(direct, "a")

# The original stream contained all five fields, including a stale snapshot.
struct LegacyHandle
    store::TrackedDict
end
function Serialization.serialize(s::Serialization.AbstractSerializer, old::LegacyHandle)
    d = old.store
    Serialization.serialize_cycle_header(s, d) && return
    file = DynamicObjects._TrackedDictFile{String,Int}(d.file.path, true, nothing, false)
    for field in (d.state, d.entries, d.mutation_depth, d.notifications, file)
        Serialization.serialize(s, field)
    end
end
old = joinpath(dir, "legacy")
serialize(old, (LegacyHandle(child), child))
child["newer"] = 6
a, b = deserialize(old)
@test a === b === child
@test a["newer"] == 6

# A cyclic graph can reconnect lazily, even after both handles have died.
function cycle_files(one, two)
    left = TrackedDict{String,Any}(path=one)
    right = TrackedDict{String,Any}(path=two)
    left["right"] = right
    right["left"] = left
    WeakRef(left), WeakRef(right)
end
one, two = joinpath(dir, "one"), joinpath(dir, "two")
refs = cycle_files(one, two)
GC.gc()
@test all(r -> r.value === nothing, refs)
left = TrackedDict{String,Any}(path=one)
@test left["right"]["left"] === left
detached = deepcopy(left)
@test detached["right"]["left"] === detached
memory = TrackedDict{String,Any}()
memory["self"] = memory
serialize(joinpath(dir, "memory"), memory)
restored = deserialize(joinpath(dir, "memory"))
@test restored["self"] === restored

# Check restart, type conflicts, unused seeds and a lost target in a clean registry.
seed_path = joinpath(dir, "unused")
serialize(joinpath(dir, "seed"), TrackedDict{String,Int}("init"=>7; path=seed_path))
@test !isfile(seed_path)
code = """
using DynamicObjects, Serialization
dir = $(repr(dir))
live = TrackedDict{String,Int}(path=joinpath(dir, "inner"))
for nested in (deserialize(joinpath(dir, "legacy")), deserialize(joinpath(dir, "outer"))["children"])
    @assert nested[1] === nested[2] === live
    @assert nested[1]["newer"] == 6
end
@assert deserialize(joinpath(dir, "seed"))["init"] == 7
"""
project = dirname(Base.active_project())
@test success(`$(Base.julia_cmd()) --startup-file=no --project=$project -e $code`)
copy_dir = mktempdir()
missing = joinpath(copy_dir, "missing")
function save_removed(path, output)
    d = TrackedDict{String,Int}(; path)
    d["gone"] = 1
    serialize(output, d)
    rm(path)
    WeakRef(d)
end
output = joinpath(copy_dir, "output")
ref = save_removed(missing, output)
GC.gc()
@test ref.value === nothing
function read_missing(output)
    d = deserialize(output)
    @test isempty(d)
    WeakRef(d)
end
missing_ref = read_missing(output)
GC.gc()
@test missing_ref.value === nothing
conflict = TrackedDict{String,String}(path=missing)
GC.@preserve conflict begin
    @test_throws ArgumentError deserialize(output)
end
end

@testitem "versioned records refresh fresh, retained and restarted requests" tags=[:core] setup=[PersistentStoreFixtures] begin
using DynamicObjects

fixture = joinpath(pkgdir(DynamicObjects), "test", "fixtures", "versioned_store.jl")
Base.include(@__MODULE__, fixture)
dir = mktempdir()
reader = VersionedOwner(dir)
@test reader.entries["a"] == 1 # create the file before probing its version
@test reader.disk_total == 1
old_path = @cache_path reader.disk_total
@test VersionedOwner(dir).disk_total == 1 && total_calls[] == 1
writer = VersionedOwner(dir)
@test writer.entries === reader.entries
@test_throws ErrorException (writer.entries["bad"] = Explodes())
unchanged = VersionedOwner(dir)
@test (@cache_path unchanged.disk_total) == old_path
@test unchanged.disk_total == 1 && total_calls[] == 1
writer.entries["b"] = 2
fresh_reader = VersionedOwner(dir)
sync!(fresh_reader)
@test fresh_reader.disk_total == 3 && total_calls[] == 2
new_path = @cache_path fresh_reader.disk_total
@test new_path != old_path
sync!(reader)
@test reader.disk_total == 3
@test (@cache_path reader.disk_total) == new_path

# TestItemRunner puts each item in a generated module. Supply the same
# identity in Main so the new process visits this exact versioned entry.
code = """
include($(repr(fixture)))
request = VersionedOwner($(repr(dir)); __hash__=$(repr(reader.__identity_hash__)))
@assert (@cache_path request.disk_total) == $(repr(new_path))
@assert request.disk_total == 3 && total_calls[] == 0
"""
project = dirname(Base.active_project())
@test success(`$(Base.julia_cmd()) --startup-file=no --project=$project -e $code`)
end
