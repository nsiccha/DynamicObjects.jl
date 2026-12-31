using TestItemRunner

@testitem "TrackedDict operations without notifications allocate no buffer" tags=[:core] begin
    using DynamicObjects
    function noops!(d, n)
        for _ in 1:n
            get!(d, 1, 2000)
            d[1] = 1000
            delete!(d, 0)
        end
    end
    function changes!(d, n)
        for _ in 1:n
            d[1] = 2001 - d[1]
        end
    end
    d = TrackedDict{Int,Int}(1 => 1000)
    noops!(d, 2)
    changes!(d, 2)
    version = tracked_version(d)
    @test (@allocated noops!(d, 1000)) == 0
    @test tracked_version(d) == version
    @test (@allocated changes!(d, 1000)) == 0
    @test tracked_version(d) == version + 1000
    @test d[1] == 1000

    calls = Ref(0)
    on_change!(() -> calls[] += 1, d)
    noops!(d, 2)
    @test (@allocated noops!(d, 1000)) == 0
    @test calls[] == 0
    d[1] = 1001
    @test calls[] == 1
end

@testitem "queue positions with progress disabled allocate no messages" tags=[:core] begin
    using DynamicObjects
    function renumber!(item, n)
        for k in 1:n
            DynamicObjects._note_position!(item, k)
        end
        DynamicObjects._note_position!(item, 0)
    end
    item = DynamicObjects.QueuedItem(DynamicObjects.QueuedCall(() -> nothing),
                                    nothing, nothing, UInt64(0), 0)
    renumber!(item, 32) # warm the exact path before measuring allocation
    @test (@allocated renumber!(item, 32)) == 0
    @test item.note == 0
    DynamicObjects._note_position!(item, 7)
    @test item.note == 7
    @test !isready(item.work)
end

@testmodule PerformanceFixtures begin
using DynamicObjects
export AccessInference, AddressLookup, CachedReads
@dynamicstruct struct AccessInference
    input::Int
    annotated::Int = input + 1
    indexed(i::Int) = input + i
end
@dynamicstruct struct AddressLookup
    @struct child(i::Int) = begin
        value = i
    end
    @struct tagged(i::Int; tag::Symbol=:plain) = begin
        value = (i, tag)
    end
end
@dynamicstruct struct CachedReads
    input::Int
    context = :default
    value = input + 1
    selected = (context, value)
    indexed(i::Int) = value + i
end
end

@testitem "property declarations share one reflection signature" tags=[:core] setup=[PerformanceFixtures] begin
    declarations = DynamicObjects.meta(AccessInference)
    @test all(p -> typeof(p) === typeof(first(declarations)), declarations)
    fixed, annotated, indexed = last.(declarations)
    @test fixed.rhs === nothing && fixed.lhs == :(input::Int)
    @test annotated.rhs isa Expr && annotated.result_type === :Int
    @test indexed.indexed && only(indexed.indices) == :(i::Int)
end

@testitem "attaching a fragment avoids the cost of reflection" tags=[:core] setup=[PerformanceFixtures] begin
    base = declaration_graph(CachedReads)
    id = declaration_node_id(base, CachedReads, :value)
    fragment = (;namespace="example",
        nodes=[(;id="consumer", kind=:operation, label="Consumer", metadata=(;))],
        edges=[(;id="read", kind=:depends_on, from="consumer", to=id, metadata=(;))])
    function costs(graph, contribution)
        reuse = @allocated declaration_graph(graph, contribution)
        rebuild = @allocated declaration_graph(CachedReads; contributions=contribution)
        (;reuse, rebuild)
    end
    costs(base, fragment)
    measured = costs(base, fragment)
    @test measured.reuse < measured.rebuild ÷ 2
end

@testitem "constant fixed-field reads infer without constraining overrides" tags=[:core] setup=[PerformanceFixtures] begin
    read_input(o) = o.input
    o = AccessInference(1000; __status__=nothing)
    @test @inferred(read_input(o)) == 1000
    @test o.annotated == 1001
    overridden = AccessInference(1000; annotated="configured", indexed=identity)
    @test overridden.annotated == "configured"
    @test overridden.indexed(:configured) === :configured
    tasks = map(1:16) do input
        Threads.@spawn remake(o; input).annotated
    end
    @test fetch.(tasks) == collect(2:17)
    @test o.annotated == 1001
end

@testitem "ordinary cached reads do not allocate the owner" tags=[:core] setup=[PerformanceFixtures] begin
    read_value(o) = o.value
    function read_allocations(o, n)
        @allocated for _ in 1:n
            read_value(o)
        end
    end
    object = CachedReads(1000; __status__=nothing)
    @test read_value(object) == 1001
    read_allocations(object, 1) # compile the caller before measuring
    @test read_allocations(object, 1000) == 0

    overridden = CachedReads(1000; value="configured", indexed=identity, __status__=nothing)
    @test read_value(overridden) == "configured"
    @test overridden.indexed(:configured) === :configured
    view = remount(object; context=:request)
    @test read_value(view) == 1001
    @test view.selected == (:request, 1001)
    @test object.selected == (:default, 1001)
    @test view.indexed(3) == object.indexed(3) == 1004
    clear_mem_caches!(object)
    @test read_value(view) == read_value(object) == 1001
end

@testitem "calls of an indexed property that hit memory do not allocate" tags=[:core] begin
    using DynamicObjects
    @dynamicstruct struct MemoryHits
        base::Int
        item(i::Int; scale=1) = base + i * scale
        pair(i::Int, s::String) = i
        total(n::Int) = sum(item(i) for i in 1:n)
    end
    least_allocated(f, o) = (f(o); f(o); minimum(_ -> (@allocated f(o)), 1:5))
    for o in (MemoryHits(1), MemoryHits(1; __status__=nothing))
        o.total(3)
        for read in (o -> o.item(1), o -> o.item(1; scale=2), o -> o.pair(1, "a"),
                     o -> memoize!(o.item, 1), o -> memoize!(o.item, PropertyCall(1; scale=2)))
            @test least_allocated(read, o) == 0
        end
    end
end

@testitem "worker child lookup retains only the matching key" tags=[:core] setup=[PerformanceFixtures] begin
    DO = DynamicObjects
    parent = AddressLookup(; __status__=nothing)
    first_child = parent.child(1)
    other_child = AddressLookup(; __status__=nothing).child(1)
    @test DO._child_step(parent, first_child) == (:child, true, (1,), (;))
    @test DO._child_step(parent, other_child) === nothing
    @test DO._held_entry(parent.child, ((1.0,), (;))) === first_child
    @test DO._held_entry(parent.child, ((2,), (;))) === nothing
    # The least of a few runs, so an allocation on another thread cannot count.
    least_allocated(f) = minimum(_ -> (@allocated f()), 1:3)
    match_one = least_allocated(() -> DO._child_step(parent, first_child))
    miss_one = least_allocated(() -> DO._child_step(parent, other_child))
    for i in 2:256
        parent.child(i)
    end
    @test DO._child_step(parent, first_child) == (:child, true, (1,), (;))
    # A lookup allocates nothing per entry, with or without package coverage:
    # the 255 added entries must cost under a byte each. A held child is found
    # by its recorded key; a miss scans every entry regardless of the
    # dictionary's iteration order, and so does the scan's own match.
    @test least_allocated(() -> DO._child_step(parent, first_child)) - match_one < 255
    @test least_allocated(() -> DO._child_step(parent, other_child)) - miss_one < 255
    ip = parent.child
    @test DO._held_entry_key(ip, first_child) == ((1,), (;))
    @test least_allocated(() -> DO._held_entry_key(ip, first_child)) < 255
    clear_mem_caches!(parent)
    @test DO._child_step(parent, first_child) === nothing
end

@testitem "worker child addressing finds a held child by its recorded key" tags=[:core] setup=[PerformanceFixtures] begin
    DO = DynamicObjects
    parent = AddressLookup(; __status__=nothing)
    children = [parent.child(i) for i in 1:256]
    # Every held child is one keyed lookup, so addressing all of them is linear.
    @test all(DO._recorded_step(parent, c) == (:child, true, (i,), (;)) for (i, c) in enumerate(children))
    @test all(DO._child_step(parent, c) == (:child, true, (i,), (;)) for (i, c) in enumerate(children))
    # The step carries the memo key as called, keyword arguments included.
    @test DO._child_step(parent, parent.tagged(2)) == (:tagged, true, (2,), (;))
    @test DO._child_step(parent, parent.tagged(2; tag=:other)) == (:tagged, true, (2,), (tag=:other,))
    # A record is checked against the parent: another parent's child, and a
    # child its parent no longer holds, are not found by it or by the scan.
    other = AddressLookup(; __status__=nothing).child(1)
    @test DO._recorded_step(parent, other) === nothing
    @test DO._child_step(parent, other) === nothing
    clear_mem_caches!(parent)
    @test DO._recorded_step(parent, children[1]) === nothing
    @test DO._child_step(parent, children[1]) === nothing
    again = parent.child(1)
    @test again !== children[1]
    @test DO._child_step(parent, again) == (:child, true, (1,), (;))
end
