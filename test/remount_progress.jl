using TestItemRunner

@testmodule RemountProgressFixtures begin
using DynamicObjects, Treebars

const GATE = Ref(Channel{Nothing}(Inf))
const STARTED = Ref(Channel{Nothing}(Inf))
work(value) = (put!(STARTED[], nothing); take!(GATE[]); value)
reset!() = (GATE[] = Channel{Nothing}(Inf); STARTED[] = Channel{Nothing}(Inf); nothing)

@dynamicstruct struct RPExternal
    prefix::String
    size = length(prefix)
    broken = error("no " * prefix)
    "External work"
    slow = work(3)
end

@dynamicstruct struct RPRoot
    __prefix__ = "/"
    url = "u" * __prefix__
    broken = error("no " * __prefix__)
    "Root work"
    slow = work(1)
    "Keyed work"
    slow_at(k) = work(k)
    @struct single = begin
        size = length(__prefix__)
        broken = error("no " * __prefix__)
        "Child work"
        slow = work(2)
    end
    @struct keyed(k) = begin
        size = k + length(__prefix__)
    end
    @include own = RPExternal(__prefix__)
    @include same = RPExternal("constant")
    @include registered = RPExternal("constant")
    always_broken = error("always")
end
# What `@htmx` emits for an external `@include`: such a child is built per view.
DynamicObjects._nested_struct_type(::Type{RPRoot}, ::Val{:registered}) = RPExternal

# A root that declares its progress tree.
@dynamicstruct struct RPDeclared
    __prefix__ = "/"
    __status__ = Treebars.initialize_progress!(:state; description="request")
    "Root work"
    slow = work(1)
    @struct single = begin
        "Child work"
        slow = work(2)
    end
end

nodes(o) = length(o.__status__.children)
shows(o, label) = contains(Treebars.render_text(o.__status__), label)
end

@testitem "requests through views leave no progress on the retained object" tags=[:core] setup=[RemountProgressFixtures] begin
using DynamicObjects
const F = RemountProgressFixtures

root = F.RPRoot()
root.single.size; root.keyed(1).size; root.own.size; root.same.size; root.registered.size
before = F.nodes(root)
reads = [v -> v.url, v -> v.broken, v -> v.single, v -> v.single.size, v -> v.single.broken,
         v -> v.keyed(1).size, v -> v.own.size, v -> v.same.size, v -> v.registered.size,
         v -> v.always_broken, v -> v.own.broken, v -> v.same.broken, v -> v.registered.broken]
for (n, read) in enumerate(reads), i in 1:10
    view = remount(root; __prefix__="/$n/$i")
    try read(view) catch e; @test DynamicObjects.unwrap_error(e) isa ErrorException end
end
@test F.nodes(root) == before
# The child all views share holds one failure, not one per request.
@test F.nodes(remount(root; __prefix__="/last").same) == 1
end

@testitem "trying a failed property again replaces its progress node" tags=[:core] setup=[RemountProgressFixtures] begin
using DynamicObjects, Treebars
const F = RemountProgressFixtures

root = F.RPRoot()
for _ in 1:5
    @test_throws Exception root.always_broken
end
@test count(Treebars.is_failed, collect(root.__status__.children)) == 1
# A request keeps showing its own failure when another request tries again.
first, second = remount(root; __prefix__="/a"), remount(root; __prefix__="/b")
for view in (first, second, second)
    @test_throws Exception view.always_broken
end
for tree in (first.__status__, second.__status__)
    @test count(Treebars.is_failed, collect(tree.children)) == 1
end
end

@testitem "a view reports progress on its own tree" tags=[:core] setup=[RemountProgressFixtures] begin
using DynamicObjects, Treebars
const F = RemountProgressFixtures

root = F.RPRoot()
root.same.size
view, other = remount(root; __prefix__="/a"), remount(root; __prefix__="/b")
@test view.__status__ === view.__status__
@test view.__status__ !== root.__status__
@test view.__status__ !== other.__status__
# Its children hang under it, also one that shares the retained child's work.
for v in (view, other), child in (v.single, v.keyed(1), v.own, v.registered)
    @test child.__status__.parent === v.__status__
end
# A child that all views share shows in each view's tree.
@test view.same === other.same
@test view.same.__status__ in view.__status__.children
@test other.same.__status__ in other.__status__.children
# A caller can say where a view reports.
node = Treebars.initialize_progress!(:state; description="job")
@test remount(root; __prefix__="/a", __status__=node).__status__ === node
# An object built without progress has none in its views.
silent = remount(F.RPRoot(; __status__=nothing); __prefix__="/a")
@test silent.__status__ === nothing
@test silent.single.__status__ === nothing
@test silent.single.size == 2
end

@testitem "every request waiting for shared work shows it" tags=[:core] setup=[RemountProgressFixtures] begin
using DynamicObjects
const F = RemountProgressFixtures

cases = [(F.RPRoot, v -> v.slow, "Root work", 1), (F.RPRoot, v -> v.slow_at(4), "Keyed work", 4),
         (F.RPRoot, v -> v.single.slow, "Child work", 2), (F.RPRoot, v -> v.same.slow, "External work", 3),
         (F.RPRoot, v -> v.registered.slow, "External work", 3),
         (F.RPDeclared, v -> v.slow, "Root work", 1), (F.RPDeclared, v -> v.single.slow, "Child work", 2)]
for (T, read, label, value) in cases
    F.reset!()
    root = T()
    T === F.RPRoot && (root.same.size; root.registered.size)
    first, second = remount(root; __prefix__="/a"), remount(root; __prefix__="/b")
    computing = Threads.@spawn read(first)
    take!(F.STARTED[])
    waiting = Threads.@spawn read(second)
    @test timedwait(() -> F.shows(second, label), 20; pollint=0.01) === :ok
    @test F.shows(first, label)
    @test !F.shows(root, label)
    put!(F.GATE[], nothing)
    @test fetch(computing) == fetch(waiting) == value
    @test !F.shows(first, label) && !F.shows(second, label)
    @test isempty(F.STARTED[])
end
end
