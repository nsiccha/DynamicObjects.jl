using TestItemRunner

# One reading of "which properties does this statement declare" decides what an inline
# child forwards from its parent and what it declares itself, for every shape a
# declaration has.
@testmodule DeclaredNameFixtures begin
using DynamicObjects
export NameParent, DestructuredNames, OptionNames, ParentDefault

@dynamicstruct struct NameParent
    x::Int
    fit(k) = x + k
    a = 7
    b = 8
    c = 9
    Bare = 10
    render = 11
    kept = 12
    @struct kid = begin
        fit(k)::Int = 100 * k
        (a, (b, unused)) = (1, (2, 3))
        (; c) = (; c=3)
        struct Bare
            inner = 4
            other = 5
        end
        render(__self__) = 6
        total = fit(1) + a + b + c + Bare.inner + render(__self__) + kept
    end
end

@dynamicstruct struct DestructuredNames
    config::Any
    (; a::Int, renamed <= b, left_ <= (c, d)) = config
    (first_item, (second_item::Int, third_item)) = (a, (renamed, left_c))
    ((; e), f) = (config, left_d)
end

@dynamicstruct struct OptionNames
    base = 1
    @options level = [1, 2]
    fit(level) = level
    @struct kid = begin
        @options base = [1, 2]
        shifted = base + 1
        doubled = 2 * base
    end
end

@dynamicstruct struct ParentDefault
    source = Ref("a")
    url = source[]
    @struct kid = begin
        link(; base=__parent__.url) = base * "!"
        page = link()
    end
end
end

@testitem "an inline child's own declarations are not forwarded over" tags=[:core] setup=[DeclaredNameFixtures] begin
    using DynamicObjects
    parent = NameParent(1)
    @test parent.kid.total == 100 + 1 + 2 + 3 + 4 + 6 + 12
    @test parent.fit(1) == 2
    names = first.(DynamicObjects.meta(typeof(parent.kid)))
    @test allunique(names)
    @test :kept in names
    @test :render ∉ names    # a member method is no property
end

@testitem "destructured declarations name every property" tags=[:core] setup=[DeclaredNameFixtures, DeclarationErrors] begin
    o = DestructuredNames((a=1, b=2, c=3, d=4, e=5))
    @test (o.a, o.renamed, o.left_c, o.left_d) == (1, 2, 3, 4)
    @test (o.first_item, o.second_item, o.third_item) == (1, 2, 3)
    @test (o.e, o.f) == (5, 4)
    err = expansion_error(:(@dynamicstruct struct SlurpedNames
        config::Any
        (; a, rest...) = config
    end))
    @test err isa ErrorException && occursin("unsupported destructuring element", err.msg)
end

@testitem "@options declares no property to forward or to shadow" tags=[:core] setup=[DeclaredNameFixtures] begin
    using DynamicObjects
    kid = OptionNames().kid
    @test (kid.shifted, kid.doubled) == (2, 2)
    @test :level ∉ first.(DynamicObjects.meta(typeof(kid)))
end

@testitem "a child's argument default is a read of its parent" tags=[:core] setup=[DeclaredNameFixtures] begin
    using DynamicObjects
    o = ParentDefault()
    kid = o.kid
    @test kid.page == "a!"
    DynamicObjects.clear_cache!(o, :source)
    o.source[] = "b"
    @test (kid.link(), kid.page) == ("b!", "b!")
end
