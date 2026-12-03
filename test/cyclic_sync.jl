using TestItemRunner

@testmodule CyclicSyncFixtures begin
using DynamicObjects
export Siblings, RingNode, read_number
read_number(path) = parse(Int, read(path, String))
@dynamicstruct struct Siblings
    dir::String
    @struct a(k) = begin
        src = TrackedFile(joinpath(dir, "a$k"); read=read_number, version=:hash)
        val = read(src)
        other = b(k).val
    end
    @struct b(k) = begin
        src = TrackedFile(joinpath(dir, "b$k"); read=read_number, version=:hash)
        val = read(src)
        other = a(k).val
    end
end
@dynamicstruct struct RingNode
    source::TrackedFile
    links::TrackedDict{Symbol,Any}
    context = "retained"
    value = read(source)
    other = links[:next].value
    label = string(context, ":", other)
end
end

@testitem "an object held by a collection still observes that same collection" setup=[CyclicSyncFixtures] tags=[:core] begin
mktempdir() do dir
    paths = [joinpath(dir, string(i)) for i in 1:3]
    foreach(i -> write(paths[i], string(i)), eachindex(paths))
    links = TrackedDict{Symbol,Any}()
    a = RingNode(TrackedFile(paths[1]; read=read_number, version=:hash), links)
    b = RingNode(TrackedFile(paths[2]; read=read_number, version=:hash), links)
    c = RingNode(TrackedFile(paths[3]; read=read_number, version=:hash), TrackedDict{Symbol,Any}())
    links[:held] = b
    links[:next] = b
    @test (a.other, b.other) == (2, 2)
    sync!(a)
    @test (a.other, b.other) == (2, 2)
    links[:next] = c
    sync!(a)
    @test (a.other, b.other) == (3, 3)
    after = object_version.((a, b, c))
    @test isempty(sync!(b))
    @test isempty(sync!(a))
    @test object_version.((a, b, c)) == after
end
end

@testitem "one sync settles sibling cycles from any entry point" setup=[CyclicSyncFixtures] tags=[:core] begin
for reverse_read in (false, true), root in (:parent, :a, :b)
    mktempdir() do dir
        write(joinpath(dir, "a1"), "1")
        write(joinpath(dir, "b1"), "1")
        s = Siblings(dir; __status__=nothing)
        reverse_read ? (s.b(1).other, s.a(1).other) : (s.a(1).other, s.b(1).other)
        target = root === :parent ? s : getproperty(s, root)(1)
        sync!(target)
        @test (s.a(1).other, s.b(1).other) == (1, 1)
        before = object_version.((s, s.a(1), s.b(1)))
        write(joinpath(dir, "a1"), "2")
        write(joinpath(dir, "b1"), "20")
        sync!(target)
        @test (s.a(1).other, s.b(1).other) == (20, 2)
        after = object_version.((s, s.a(1), s.b(1)))
        @test all(after .<= before .+ 1)
        @test isempty(sync!(target))
        @test object_version.((s, s.a(1), s.b(1))) == after
        @test (s.a(1).other, s.b(1).other) == (20, 2)
    end
end
end

@testitem "cyclic collection observations and remount copies settle together" setup=[CyclicSyncFixtures] tags=[:core] begin
mktempdir() do dir
    paths = [joinpath(dir, string(i)) for i in 1:4]
    foreach(path -> write(path, "1"), paths)
    nodes = [RingNode(TrackedFile(path; read=read_number, version=:hash),
        TrackedDict{Symbol,Any}(); __status__=nothing) for path in paths]
    for i in eachindex(nodes)
        nodes[i].links[:next] = nodes[mod1(i + 1, length(nodes))]
    end
    @test getproperty.(nodes, :other) == ones(Int, 4)
    view = remount(nodes[2]; context="view")
    @test view.label == "view:1"
    sync!(view)
    getproperty.(nodes, :other)
    before = object_version.(nodes)
    write(paths[3], "30")
    dropped = sync!(view)
    @test :label in dropped
    @test view.label == "view:30"
    @test getproperty.(nodes, :other) == [1, 30, 1, 1]
    @test object_version.(nodes) == before .+ 1
    after = object_version.(nodes)
    @test isempty(sync!(view))
    @test object_version.(nodes) == after
    # Concurrent requests share the sync lock; a stable cycle never re-notifies.
    jobs = [Threads.@spawn sync!(node) for node in nodes]
    @test all(isempty, fetch.(jobs))
    @test object_version.(nodes) == after
end
end
