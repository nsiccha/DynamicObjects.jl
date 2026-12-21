using TestItemRunner

# A child reads its parent's properties: an inline `@struct` child through the
# names it forwards (`content` below is the child's own copy of the parent's), and
# any child through `__parent__.name`. `sync!` and `clear_cache!` drop what the
# children an object holds read of a property they drop, and what each child
# derived from it; before, the parent recomputed while every child kept its first
# copy for good (snag `inline-child-kee-8949a0ed`).

@testmodule ParentReadFixtures begin
using DynamicObjects
export ReadParent, ReadHolder, ReadSub, ReadSubDestructured, ReadSubOverridden,
    ReadVersioned, ReadGroup, OtherHolder, PR_CALLS, PR_CACHE_BASE

const PR_CALLS = Dict{Any,Int}()
_pr!(key) = (PR_CALLS[key] = get(PR_CALLS, key, 0) + 1)
const PR_CACHE_BASE = Ref("")

@dynamicstruct struct ReadParent
    path::String
    request = "retained"
    tracked = TrackedFile(path; read = p -> read(p, String))
    content = read(tracked)
    label = request * ":" * content
    other = "o"
    fit(k::Symbol) = string(content, "-fit-", k)
    @struct child(k::Symbol) = begin
        @state visits = Ref(0)
        seen = (_pr!((:seen, k)); content * string(k))
        stable = (_pr!((:stable, k)); other * string(k))
        via_fit = fit(k) * "!"
        explicit = __parent__.content * "|"
        requested = (__parent__.content, __parent__.request)
        via_label = uppercase(__parent__.label)
        size = length(read(__parent__.tracked))
        @struct leaf = begin
            deep = seen * "."
        end
    end
    @struct single = begin
        seen = (_pr!(:single); content * "!")
    end
    table = [child(k).leaf.deep for k in (:x, :y)]
end

# Children that are not inline: an `@include`d struct reading its parent through
# a destructure, one whose read is overridden at construction, and children held
# in an array.
@dynamicstruct struct ReadSub
    (; content) = __parent__
    seen = content * "/sub"
end

@dynamicstruct struct OtherHolder
    child::ReadSub
    total = child.seen * "!"
end

@dynamicstruct struct ReadSubDestructured
    (; content) = __self__.__parent__
    seen = content * "/destructured"
end

@dynamicstruct struct ReadSubOverridden
    (; content) = __parent__
    seen = content * "/overridden"
end

@dynamicstruct struct ReadHolder
    path::String
    tracked = TrackedFile(path; read = p -> read(p, String))
    content = read(tracked)
    @include sub = ReadSub()
    @include destructured = ReadSubDestructured()
    @include overridden = ReadSubOverridden(; content = "fixed")
    subs = [ReadSub(; __parent__ = __self__) for _ in 1:2]
    total = join((sub.seen, destructured.seen, overridden.seen, subs[2].seen), " ")
end

@dynamicstruct struct ReadGroup
    group::Function
    source::Base.RefValue{String}
    content = source[]
    kids = group(ReadSub(; __parent__=__self__), ReadSub(; __parent__=__self__))
    total = (_pr!(:total); join(sort!([k.seen for k in values(kids)]), ","))
end

# A versioned parent: its children's disk entries live under its cache path.
@dynamicstruct struct ReadVersioned
    path::String
    __cache_base__ = PR_CACHE_BASE[]
    tracked = TrackedFile(path; read = p -> read(p, String))
    @versioned content_version = file_version(path; by = :hash)
    content = read(tracked)
    @struct child(k::Symbol) = begin
        @cached payload = (_pr!((:payload, k)); content * string(k))
    end
end
end

@testitem "sync! drops what inline children read of a changed parent property" setup=[ParentReadFixtures] begin
using DynamicObjects

path = tempname(); write(path, "a")
empty!(PR_CALLS)
p = ReadParent(path)
x = p.child(:x)
@test (x.seen, x.stable, x.via_fit, x.explicit, x.size) == ("ax", "ox", "a-fit-x!", "a|", 1)
@test p.single.seen == "a!"
@test p.table == ["ax.", "ay."]
x.visits[] = 3
@test sync!(p) == Symbol[]

write(path, "bb"); notify_change!(p.tracked)
# The parent's `table` derives from the children, so it drops in the same call.
@test sync!(p) == [:content, :fit, :table]
@test p.child(:x) === x                      # the child itself is kept
@test x.content == "bb"                      # its forwarded copy is not
@test (x.seen, x.via_fit, x.explicit, x.size) == ("bbx", "bb-fit-x!", "bb|", 2)
@test p.single.seen == "bb!"
@test p.table == ["bbx.", "bby."]
# What no dropped property reaches is kept, `@state` included.
@test x.stable == "ox"
@test PR_CALLS[(:stable, :x)] == 1
@test PR_CALLS[(:seen, :x)] == 2
@test x.visits[] == 3
# Nothing is dropped twice.
@test sync!(p) == Symbol[]
@test PR_CALLS[(:seen, :x)] == 2
end

@testitem "sync! reaches an inline child created by a change observer" setup=[ParentReadFixtures] begin
using DynamicObjects

mktempdir() do dir
    path = joinpath(dir, "input")
    write(path, "old")
    tracked = TrackedFile(path; read = p -> read(p, String), version = :hash)
    p = ReadParent(path; tracked)
    @test p.content == "old"
    sync!(p)
    observed = Ref("")
    on_change!(() -> (observed[] = p.child(:late).seen), tracked)
    write(path, "new")
    @test :content in sync!(p)
    @test observed[] == "oldlate" # created during the poll, before invalidation
    @test p.child(:late).seen == "newlate"
    versions = object_version.((p, p.child(:late)))
    @test isempty(sync!(p))
    @test object_version.((p, p.child(:late))) == versions
end
end

@testitem "clear_cache! reaches what inline children read of the cleared property" setup=[ParentReadFixtures] begin
using DynamicObjects

path = tempname(); write(path, "a")
empty!(PR_CALLS)
p = ReadParent(path)
x = p.child(:x)
@test p.table == ["ax.", "ay."] && x.stable == "ox" && p.single.seen == "a!"
@test DynamicObjects.clear_cache!(p, :content) == [:content, :table]
@test p.table == ["ax.", "ay."] && p.single.seen == "a!"
# Recomputed from the cleared property, not served from the children's copies.
@test PR_CALLS[(:seen, :x)] == 2 && PR_CALLS[:single] == 2
@test PR_CALLS[(:stable, :x)] == 1
@test object_version(x) > 1                  # holders of the child see it move
@test sync!(p) == Symbol[]
@test PR_CALLS[(:seen, :x)] == 2
end

@testitem "sync! reaches children read through __parent__, destructures and arrays" setup=[ParentReadFixtures] begin
using DynamicObjects

path = tempname(); write(path, "a")
h = ReadHolder(path)
@test h.total == "a/sub a/destructured fixed/overridden a/sub"
write(path, "bb"); notify_change!(h.tracked)
@test sync!(h) == [:content, :total]
# An override at construction is an input, not a read of the parent.
@test h.total == "bb/sub bb/destructured fixed/overridden bb/sub"
@test h.overridden.content == "fixed"
end

@testitem "a targeted parent clear accounts for the children in a container exactly once" setup=[ParentReadFixtures] begin
using DynamicObjects

for group in ((a, b) -> [a, b], tuple, (a, b) -> Dict(:a => a, :b => b)), warm in (false, true)
    empty!(PR_CALLS)
    source = Ref("a")
    p = ReadGroup(group, source)
    @test p.total == "a/sub,a/sub"
    warm && sync!(p)
    for next in ("b", "c")
        source[] = next
        DynamicObjects.clear_cache!(p, :content)
        @test p.total == "$next/sub,$next/sub"
    end
    @test isempty(sync!(p))
    @test p.total == "c/sub,c/sub"
    @test isempty(sync!(p))
    @test PR_CALLS[:total] == 3

    # A separate change before the next sync must still reach the holder.
    DynamicObjects.clear_cache!(p, :content)
    @test p.total == "c/sub,c/sub"
    DynamicObjects.clear_cache!(first(values(p.kids)), :seen)
    @test sync!(p) == [:total]
    @test p.total == "c/sub,c/sub"
    @test PR_CALLS[:total] == 5
    @test isempty(sync!(p))
end
end

@testitem "a separately held child follows its parent without syncing the parent through a back-reference" setup=[ParentReadFixtures] begin
using DynamicObjects

for clear in (clear_mem_caches!, p -> DynamicObjects.clear_cache!(p, :content), sync!)
    path = tempname()
    write(path, "a")
    p = ReadParent(path)
    h = OtherHolder(ReadSub(; __parent__=p))
    @test h.total == "a/sub!"
    sync!(h)
    write(path, "bb")
    notify_change!(p.tracked)
    @test isempty(sync!(h)) # the parent is outside this walk
    clear(p)
    @test h.child.seen == "bb/sub"
    @test sync!(h) == [:total]
    @test h.total == "bb/sub!"
    @test isempty(sync!(h))
end
end

@testitem "a parent does not retain readers after their holder or request ends" setup=[ParentReadFixtures] begin
using DynamicObjects

Base.@noinline function read_and_release(p)
    c = ReadSub(; __parent__=p, __status__=nothing)
    c.seen
    view = remount(p; request="temporary")
    view.child(:x).requested
    (WeakRef(getfield(c, :cache).cache.cache), WeakRef(DynamicObjects._requester_token(view)))
end
path = tempname()
write(path, "a")
p = ReadParent(path; __status__=nothing)
refs = read_and_release(p)
GC.gc(true)
GC.gc(true)
@test all(ref -> ref.value === nothing, refs)
@test p.content == "a"
end

@testitem "a parent clear refreshes live children while a dead reader awaits cleanup" setup=[ParentReadFixtures] begin
using DynamicObjects

Base.@noinline read_once(p) = ReadSub(; __parent__=p, __status__=nothing).seen
source = Ref("a")
p = ReadGroup(tuple, source; __status__=nothing)
live = ReadSub(; __parent__=p, __status__=nothing)
@test live.seen == "a/sub"
# A lock defers finalizers on this thread. A weak key can disappear before
# the dictionary's cleanup runs, just as it can during invalidation.
lock(ReentrantLock()) do
    @test read_once(p) == "a/sub"
    source[] = "b"
    GC.gc(true)
    DynamicObjects.clear_cache!(p, :content)
end
@test live.seen == "b/sub"
end

@testitem "a child's cache path follows its parent's re-keyed version" setup=[ParentReadFixtures] begin
using DynamicObjects

PR_CACHE_BASE[] = mktempdir()
path = tempname(); write(path, "a")
empty!(PR_CALLS)
p = ReadVersioned(path; __hold_recent_version__ = false)
x = p.child(:x)
@test x.payload == "ax"
old_dir = x.__cache_path__
@test startswith(old_dir, p.__cache_path__)

write(path, "bb"); notify_change!(p.tracked)
@test sync!(p) == [:content, :content_version]
@test x.payload == "bbx"
# Stored under the new version: the old version's entry still holds the old value.
@test x.__cache_path__ != old_dir
@test startswith(x.__cache_path__, p.__cache_path__)
@test PR_CALLS[(:payload, :x)] == 2

@test isfile(DynamicObjects.get_cache_path(x, :payload))

# The old content again: the old version holds no entry computed from the new one.
write(path, "a")
again = ReadVersioned(path; __hold_recent_version__ = false)
@test again.child(:x).payload == "ax"
end

@testitem "sync! through a remount view refreshes children read through the view" setup=[ParentReadFixtures] begin
using DynamicObjects

path = tempname(); write(path, "a")
p = ReadParent(path)
view = remount(p; request = "r1")
@test view.child(:x).seen == "ax"
@test view.table == ["ax.", "ay."]
write(path, "bb"); notify_change!(p.tracked)
@test :table in sync!(view)
@test view.child(:x).seen == "bbx"
@test remount(p; request = "r2").table == ["bbx.", "bby."]
@test p.child(:x).seen == "bbx"
end

@testitem "a view kept across a sync! of another view computes no shared work from stale copies" setup=[ParentReadFixtures] begin
using DynamicObjects

path = tempname(); write(path, "a")
p = ReadParent(path)
old = remount(p; request = "old")
@test old.child(:x).seen == "ax"           # its child view copied `content`
held = old.child(:x)
@test held.explicit == "a|"
@test held.requested == ("a", "old")
@test held.via_label == "OLD:A"
held.visits[] = 3
write(path, "bb"); notify_change!(p.tracked)
new = remount(p; request = "new")
@test :content in sync!(new)
# The old view was not synced: its child view re-reads the forwarded name
# through its parent instead of recomputing the shared `seen` from its copy.
@test old.child(:x).seen == "bbx"
@test held.explicit == "bb|"
@test held.requested == ("bb", "old")
@test held.via_label == "OLD:BB"
@test held.visits[] == 3
@test new.child(:x).requested == ("bb", "new")
@test remount(p; request="fresh").child(:x).requested == ("bb", "fresh")
@test new.child(:x).seen == "bbx"
@test p.child(:x).seen == "bbx"
end
