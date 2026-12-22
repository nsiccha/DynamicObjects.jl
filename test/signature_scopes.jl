using TestItemRunner

# Signatures follow Julia's own scoping wherever `@dynamicstruct` walks one: a call
# form's indices, a member method, a local method, a lambda. A default sees the
# arguments before it; any other name in it resolves like a name in the body. A type
# parameter is local however its bounds are written.
@testmodule SignatureScopeFixtures begin
using DynamicObjects
export CallFormDefaults, member_defaults, LocalDefaults, TypeParameterScopes,
    member_two_bounds, member_lower_bound, DefaultReads

@dynamicstruct struct CallFormDefaults
    x::Int
    positional(k, n=x) = k + n
    own_name(; x=x) = x
    chained(; x=1, b=x) = (x, b)
    after_index(x; b=x) = (x, b)
    member_defaults(__self__, k, n=x; z=n + x) = (k, n, z)
end

@dynamicstruct struct LocalDefaults
    x::Int
    method = begin
        h(v, w=x; z=w + x) = (v, w, z)
        h(2)
    end
    shadowed = begin
        h(x, w=x) = (x, w)
        h(2)
    end
    longform = begin
        function h(v, w=x)
            (v, w)
        end
        h(2)
    end
    anonymous = begin
        h = function (v, w=x; z=x)
            (v, w, z)
        end
        h(2)
    end
    lambda = begin
        h = (v::Int, w=x) -> (v, w)
        h(2)
    end
    keyword_lambda = begin
        h = (v; w=x) -> (v, w)
        (h(2), h(2; w=3))
    end
    let_method = let h(v, w=x) = (v, w)
        h(2)
    end
    annotated = begin
        h(@nospecialize(v)) = v + x
        h(2)
    end
end

@dynamicstruct struct TypeParameterScopes
    T = "property"
    two_bounds = begin
        h(v::T) where {Int<:T<:Real} = T
        h(2)
    end
    lower_bound = begin
        h(v::Vector{T}) where {T>:Int} = T
        h(Any[2])
    end
    member_two_bounds(__self__, v::T) where {Int<:T<:Real} = T
    member_lower_bound(__self__, v::Vector{T}) where {T>:Int} = T
end

@dynamicstruct struct DefaultReads
    x::Int
    base = "/a"
    box = Ref(0)
    fit(; seed=x) = seed
    path(leaf, prefix=base) = prefix * leaf
    level(; at=box[]) = at
    fitted = fit()
    page = path("/leaf")
    leveled = level()
end
end

@testitem "call-form and member-method defaults see the arguments before them" tags=[:core] setup=[SignatureScopeFixtures] begin
    o = CallFormDefaults(5)
    @test o.positional(1) == 6
    @test o.positional(1, 2) == 3
    @test o.own_name() == 5
    @test o.own_name(; x=2) == 2
    @test o.chained() == (1, 1)
    @test o.chained(; x=7) == (7, 7)
    @test o.after_index(7) == (7, 7)
    @test member_defaults(o, 1) == (1, 5, 10)
    @test member_defaults(o, 1, 2; z=3) == (1, 2, 3)
end

@testitem "local-method and lambda defaults resolve properties" tags=[:core] setup=[SignatureScopeFixtures] begin
    o = LocalDefaults(5)
    @test o.method == (2, 5, 10)
    @test o.shadowed == (2, 2)
    @test o.longform == (2, 5)
    @test o.anonymous == (2, 5, 5)
    @test o.lambda == (2, 5)
    @test o.keyword_lambda == ((2, 5), (2, 3))
    @test o.let_method == (2, 5)
    @test o.annotated == 7
end

@testitem "a bounded type parameter shadows a property of its name" tags=[:core] setup=[SignatureScopeFixtures] begin
    o = TypeParameterScopes()
    @test o.two_bounds === Int
    @test o.lower_bound === Any
    @test member_two_bounds(o, 2) === Int
    @test member_lower_bound(o, Any[2]) === Any
    @test o.T == "property"
end

@testitem "a property read by an argument default is a dependency" tags=[:core] setup=[SignatureScopeFixtures] begin
    using DynamicObjects
    @test DynamicObjects.metafirst(DefaultReads, :fit).dependson == Set([:x])
    @test DynamicObjects.dependents(DefaultReads, :base) == [:page, :path]

    o = DefaultReads(1)
    @test (o.fitted, o.page, o.leveled) == (1, "/a/leaf", 0)

    changed = remake(o; x=2)
    @test (changed.fit(), changed.fitted) == (2, 2)

    view = remount(o; base="/b")
    @test (view.path("/leaf"), view.page) == ("/b/leaf", "/b/leaf")
    @test (o.path("/leaf"), o.page) == ("/a/leaf", "/a/leaf")

    o.box[] = 3
    DynamicObjects.clear_cache!(o, :box)
    o.box[] = 4
    @test (o.level(), o.leveled) == (4, 4)
end
