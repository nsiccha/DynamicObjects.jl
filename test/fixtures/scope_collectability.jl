module ScopeCollectability
using DynamicObjects, Test, Serialization

@dynamicstruct struct Temporary
    input::Vector{UInt8}
    buffer = fill(0x03, 1024^2)
    indexed(key) = fill(0x04, 1024)
end

# Return only weak observations, and leave the allocating frame before GC.
# The indexed key contains its own owner: weakening only the value or store
# while a global claim still owns this key cannot pass this case.
@noinline function temporary()
    o = Temporary(fill(0x01, 1024^2); __status__=nothing)
    value = o.buffer
    o.indexed(o)
    (WeakRef(getfield(o, :cache).cache.cache), WeakRef(o.input), WeakRef(value))
end
function survivors(refs)
    GC.gc(true)
    GC.gc(true)
    map(i -> count(r -> r[i].value !== nothing, refs), 1:3)
end

@testset "scope ownership follows cache reachability" begin
    @test survivors([temporary() for _ in 1:8]) == [0, 0, 0]
    live = Temporary(UInt8[1]; __status__=nothing)
    result = with_compute_scope() do
        value = live.buffer
        @test survivors([temporary() for _ in 1:8]) == [0, 0, 0]
        # Queued/deferred jobs also give their enclosing scope a claim.
        DynamicObjects._in_compute_work() do
            @test survivors([temporary() for _ in 1:8]) == [0, 0, 0]
        end
        @test live.buffer === value
        value
    end
    @test result == fill(0x03, 1024^2)
    @test materialization_state(live, :buffer) === :unmaterialized

    # The long report must not replace retained values with an ever-growing
    # list of dead bookkeeping records. Each batch is collected before the next.
    with_compute_scope() do
        for _ in 1:8
            @test survivors([temporary() for _ in 1:8]) == [0, 0, 0]
        end
        scope = DynamicObjects._COMPUTE_SCOPE[]
        @test sum(length, values(scope.entries); init=0) <= 16
    end
end

@testset "clearing a live cache drops obsolete scoped keys and values" begin
    @noinline function indexed_input(o)
        key = fill(0x05, 1024)
        value = o.indexed(key)
        (WeakRef(key), WeakRef(value))
    end
    o = Temporary(UInt8[1]; __status__=nothing)
    with_compute_scope() do
        refs = indexed_input(o)
        DynamicObjects.clear_cache!(o, :indexed)
        GC.gc(true); GC.gc(true)
        @test all(r -> r.value === nothing, refs)
    end
end

@testset "serialized caches keep aliases and omit process-local scope claims" begin
    roundtrip(x) = (io = IOBuffer(); serialize(io, x); seekstart(io); deserialize(io))
    store = DynamicObjects._MemoValues(Dict{Symbol,Any}())
    store[:self] = store
    restored, alias = roundtrip((store, store))
    @test restored === alias === restored[:self]
    @test restored.scopes === nothing
    o = Temporary(UInt8[1]; __status__=nothing)
    restored = with_compute_scope() do
        o.buffer
        copy = roundtrip(o)
        @test getfield(copy, :cache).cache.cache.scopes === nothing
        copy
    end
    @test restored.buffer == fill(0x03, 1024^2)
    @test materialization_state(o, :buffer) === :unmaterialized
end
end
