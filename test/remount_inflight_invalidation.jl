using TestItemRunner

@testmodule RemountInflightFixtures begin
using DynamicObjects
export RemountInflight

function snapshot(owner, content, started, release)
    put!(started, content)
    content == "old" && wait(release)
    content
end

@dynamicstruct struct RemountInflight
    path::String
    started::Channel{String}
    release::Base.Event
    request = nothing
    tracked = TrackedFile(path; read = p -> read(p, String))
    bare = snapshot(__self__, read(tracked), started, release)
    indexed(i::Int) = snapshot(__self__, read(tracked), started, release) * string(i)
end
end

@testitem "property invalidation retracts unsettled opaque remount work" setup=[RemountInflightFixtures] begin
using DynamicObjects
shapes = (
    (; name=:bare, access=o -> o.bare,
       poll=o -> fetchproperty((value, status) -> value, o, :bare), old="old", new="new"),
    (; name=:indexed, access=o -> o.indexed(1),
       poll=o -> fetchindex((value, status) -> value, o.indexed, 1), old="old1", new="new1"),
)
for shape in shapes, through_view in (false, true), tracked_sync in (false, true)
    mktemp() do path, io
        write(io, "old"); flush(io)
        started = Channel{String}(Inf)
        release = Base.Event()
        source = RemountInflight(path, started, release; __status__=nothing)
        view = remount(source; request=:first)
        computer = Threads.@spawn shape.access(view)
        waiter = nothing
        try
            ready = timedwait(() -> isready(started), 20) === :ok
            @test ready
            ready || error("the original computation did not reach its gate")
            @test take!(started) == "old"
            handle = shape.poll(remount(source; request=:poll))
            @test handle isa Pending
            write(path, "new"); notify_change!(source.tracked)
            target = through_view ? view : source
            tracked_sync ? sync!(target) : DynamicObjects.clear_cache!(target, shape.name)
            # Fetch the old poll while the original computation remains blocked.
            # It must resolve a post-invalidation value, also in a namespace whose
            # value dictionary was empty when invalidation ran.
            waiter = Threads.@spawn fetch(handle)
            ready = timedwait(() -> istaskdone(waiter), 20) === :ok
            @test ready
            @test !istaskdone(computer)
            if ready
                @test fetch(waiter) == shape.new
                @test take!(started) == "new"
                @test shape.access(remount(source; request=:later)) == shape.new
            end
        finally
            notify(release)
        end
        @test fetch(computer) == shape.old
        waiter === nothing || @test fetch(waiter) == shape.new
        @test shape.access(view) == shape.new
    end
end
end

@testitem "property invalidation drops opaque remount failures" setup=[RemountInflightFixtures] begin
using DynamicObjects
# A failure lives in `errors`, not the settled-value dictionary. An explicit
# clear must remove it even for a reader that normally replays failed work.
mktemp() do path, io
    write(io, "new"); flush(io)
    source = RemountInflight(path, Channel{String}(Inf), Base.Event(); __status__=nothing)
    view = remount(source; request=:first)
    ip = view.indexed
    key = DynamicObjects._memo_key((1,), (;))
    @test_throws ErrorException get!(_ -> error("earlier failure"), ip.cache, key)
    DynamicObjects.clear_cache!(source, :indexed)
    @test memoize!(ip, 1; retry_failed=false) == "new1"
    namespace = getfield(view, :cache).cache.namespace
    @test_throws ErrorException get!(_ -> error("earlier failure"), namespace.cache, :bare)
    DynamicObjects.clear_cache!(source, :bare)
    @test !haskey(namespace.cache.errors, :bare)
    @test DynamicObjects._opaque_bare!(view, view, :bare, nothing) == "new"
    @test isempty(namespace.cache.errors)
end
end
