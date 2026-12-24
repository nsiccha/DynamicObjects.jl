using TestItemRunner

@testmodule RemountSharedChildFixtures begin
using DynamicObjects

const CALLS = Dict{String,Int}()
const LOCK = ReentrantLock()
bump(key) = lock(() -> (CALLS[key] = get(CALLS, key, 0) + 1), LOCK)
reset!() = lock(() -> empty!(CALLS), LOCK)
calls(key) = lock(() -> get(CALLS, key, 0), LOCK)

user_of(child) = child.__parent__.user

@dynamicstruct struct SCGrand
    tag::String
    who = tag * __parent__.arg
    deep = tag * __parent__.__parent__.user
end

# None of these child types declares `__parent__`: the including struct passes it.
@dynamicstruct struct SCKid
    arg::String
    __cache_base__ = CACHE
    scale = 1
    size = (bump("size"); length(arg))
    fit = (bump("fit"); scale * sum(__parent__.data))
    at(k) = (bump("at"); __parent__.data[k])
    @cached stored = (bump("stored"); sum(__parent__.data))
    label = arg * ":" * __parent__.user
    mapped = only(asyncmap(_ -> arg * ":" * __parent__.user, 1:1))
    broken = error("broken " * arg)
    greet(word) = word * __parent__.user
    through = user_of(__self__)
    derived = label * "!"
    @struct inner = begin
        two = (bump("two"); 2)
        name = __parent__.label
    end
    @include grand = SCGrand("g")
end
const CACHE = mktempdir()

@dynamicstruct struct SCRoot
    user = "nobody"
    data = [1, 2, 3]
    @include kid = SCKid("c")
    @include scaled = SCKid("c"; scale = 10)
    @include registered = SCKid("r")
    keyed(k) = SCKid(string(k); __parent__ = __self__)
    alias = kid
    title = "title " * kid.label
    total = (bump("total"); kid.fit + 1)
end
# What `@htmx` emits for an external `@include`: such a child is built per view.
DynamicObjects._nested_struct_type(::Type{SCRoot}, ::Val{:registered}) = SCKid
end

@testitem "an included child reads request data from its parent in every view" tags=[:core] setup=[RemountSharedChildFixtures] begin
using DynamicObjects
const F = RemountSharedChildFixtures

reads = ["label" => (v -> v.kid.label, u -> "c:$u"), "indexed" => (v -> v.kid.greet("hi "), u -> "hi $u"),
         "handed-out self" => (v -> v.kid.through, u -> u), "derived" => (v -> v.kid.derived, u -> "c:$(u)!"),
         "inside asyncmap" => (v -> v.kid.mapped, u -> "c:$u"),
         "inline child" => (v -> v.kid.inner.name, u -> "c:$u"), "grandchild" => (v -> v.kid.grand.deep, u -> "g$u"),
         "indexed child" => (v -> v.keyed(1).label, u -> "1:$u"), "same child, other name" => (v -> v.alias.label, u -> "c:$u"),
         "parent property" => (v -> v.title, u -> "title c:$u"), "registered child" => (v -> v.registered.label, u -> "r:$u")]
for primed in (false, true), (_, (read, expected)) in reads
    root = F.SCRoot()
    # The retained object may have built and read the child first.
    primed && @test read(root) == expected("nobody")
    views = [remount(root; user) for user in ("ann", "bob")]
    @test read.(views) == expected.(["ann", "bob"])
    @test read.(views) == expected.(["ann", "bob"])
    @test read(remount(root; user="cy")) == expected("cy")
end
end

@testitem "views share the work of an included child that reads no request data" tags=[:core] setup=[RemountSharedChildFixtures] begin
using DynamicObjects
const F = RemountSharedChildFixtures

F.reset!()
root = F.SCRoot()
for user in ("ann", "bob", "cy")
    view = remount(root; user)
    @test view.kid.label == "c:$user"
    @test (view.kid.size, view.kid.fit, view.kid.at(2), view.kid.stored) == (1, 6, 2, 6)
    @test (view.kid.inner.two, view.kid.grand.who, view.total) == (2, "gc", 7)
    @test view.scaled.fit == 60
    # Its own view of the child, the same one on every read.
    @test view.kid === view.kid === view.alias
    @test view.kid.__parent__ === view
    @test view.keyed(1) === view.keyed(1)
end
@test all(==(1), F.calls.(["size", "at", "stored", "two", "total"]))
@test F.calls("fit") == 2   # `kid` and `scaled`
# Tasks of one request that read the child at once get the same view of it.
view = remount(root; user="eve")
kids = fetch.([Threads.@spawn((view.kid, view.keyed(1))) for _ in 1:16])
@test all(==((view.kid, view.keyed(1))), kids)
@test length(view.__status__.children) == 1
# A new process would find the value on disk.
fresh = remount(F.SCRoot(); user="dan")
@test fresh.kid.stored == 6
@test F.calls("stored") == 1
end

@testitem "an included child polls and clears like the retained one" tags=[:core] setup=[RemountSharedChildFixtures] begin
using DynamicObjects
const F = RemountSharedChildFixtures

settle(x) = x isa Pending ? fetch(x) : x
root = F.SCRoot()
for user in ("ann", "bob")
    view = remount(root; user)
    @test settle(fetchproperty((v, _) -> v, view.kid, :label)) == "c:$user"
    @test settle(fetchindex((v, _) -> v, view.kid.greet, "hi ")) == "hi $user"
    @test settle(fetchindex((v, _) -> v, view.keyed, 1)).label == "1:$user"
    @test settle(fetchproperty((v, _) -> v, view, :kid)) === view.kid
    # Listed children are the view's own too.
    @test [child.label for (_, child) in cached_entries(view.keyed)] == ["1:$user"]
    @test only(entries(view.keyed)).value === view.keyed(1)
end
F.reset!()
view, other = remount(root; user="ann"), remount(root; user="bob")
@test view.kid.fit == other.kid.fit == 6
DynamicObjects.clear_cache!(view.kid, :fit)
@test view.kid.fit == other.kid.fit == 6
@test F.calls("fit") == 2
append!(root.data, [4])
DynamicObjects.clear_cache!(root, :data)
@test view.kid.fit == other.kid.fit == 6
@test F.calls("fit") == 3
@test view.kid.label == "c:ann"
# A failure of the child's own is thrown as it is, not computed again for the view.
@test_throws "broken c" view.kid.broken
clear_mem_caches!(root)
@test remount(root; user="cy").kid.label == "c:cy"
end
