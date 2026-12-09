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
path = joinpath(dir, "set.sjl")
s = PersistentSet(path)
push!(s, "a")
push!(s, "b")
before = read(path)
@test_throws ErrorException push!(s, Explodes())
@test read(path) == before
@test Set(collect(s)) == Set(["a", "b"])
@test Set(collect(PersistentSet(path))) == Set(["a", "b"])
# pop! writes the set without the item, here one that fails to serialize.
bad = PersistentSet(ReentrantLock(), path, Set{Any}(["a", Explodes()]))
@test_throws ErrorException pop!(bad, "a")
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
@test Set(collect(PersistentSet(path))) == Set(["a", "b"])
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
