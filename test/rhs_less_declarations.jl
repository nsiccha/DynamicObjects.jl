using TestItemRunner

# A call form declared without a body, `transform(i)` on its own line, is a
# constructor input that records its argument list. Ported from `e9d4345`
# (23 July, never on canonical), with the reflection fixes found beside it.

@testmodule RhsLessFixtures begin
using DynamicObjects
export RhsLessFixture, MarkedRhsLessFixture, ShadowingFixture, SignatureFixture

# `transform(i)` and `lookup(…)` have no body: the implementations are passed
# in at construction. Sibling bodies read them as they read any property,
# including through DO's own progress and fetch markers.
@dynamicstruct struct RhsLessFixture
    scale = 10
    transform(i)
    lookup(key::Symbol; fallback::Int=0)
    doubled = transform(scale)
    looked = lookup(:a; fallback=scale)
    indexed_reader(j) = transform(j) + scale
    @PROGRESS marked = transform(scale) + 1
    @fetch! forwarded = transform(scale)
    @struct child(k) = begin
        offset = transform(k) + scale
    end
end

# The shape a consumer's marker leaves behind: rhs-less, indexed, and carrying a
# marker DO does not own (here HTMXObjects' `@include`), captured for the
# consumer that mounts it.
@dynamicstruct struct MarkedRhsLessFixture
    root::Symbol
    @include mount(key::Symbol)
    @include plain
end

# An indexed property WITH a body still shadows a same-named sibling with its
# own index; guarding the rhs-less path must not touch that.
@dynamicstruct struct ShadowingFixture
    scale = 10
    scaled(scale) = scale
    unscaled(i) = scale + i
end

@dynamicstruct struct SignatureFixture
    a::Int
    b = a + 1
    nullary() = a
    lookup(key::Symbol; fallback::Int=0) = fallback
    splat(xs...; kw...) = length(xs)
end
end

@testitem "an rhs-less call form is a constructor input" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

info = metafirst(RhsLessFixture, :transform)
@test info.indexed
@test collect(info.indices) == [:i]
@test info.rhs === nothing
@test DynamicObjects.isfixed(info)
# No body was walked, so neither set exists: the state of every fixed field.
@test info.locals === nothing
@test info.dependson === nothing

# Positional, in declaration order, like any other fixed field.
o = RhsLessFixture(i -> 2i, (key; fallback=0) -> fallback)
@test o.transform(3) == 6
@test o.lookup(:a; fallback=4) == 4
@test o.scale == 10
# Sibling bodies call it as written, through every rewrite DO applies.
@test o.doubled == 20
@test o.looked == 10
@test o.indexed_reader(5) == 20
@test o.marked == 21
@test o.forwarded == 20
@test o.child(3).offset == 16
@test :transform in metafirst(RhsLessFixture, :doubled).dependson
@test issubset([:doubled, :indexed_reader, :marked, :forwarded], dependents(RhsLessFixture, :transform))
end

@testitem "readers of the object handle an rhs-less call form" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

o = RhsLessFixture(i -> 2i, (key; fallback=0) -> fallback)
@test compute_targets(o, [(; property=:transform, args=(3,)), :doubled]) == [6, 20]
context = (; scope=:request, key="", retention=nothing)
@test execute_materialization(context, o, :transform, 3) == 6
@test execute_materialization(context, o, :lookup, :a; fallback=4) == 4
@test execute_materialization(context, o, o, :lookup, PropertyCall(:b; fallback=5)) == 5
@test_throws "constructor input" execute_materialization(context, o, :transform, 3; fetch=identity)
@test sync!(o) == Symbol[]
clear_mem_caches!(o)
@test o.transform(1) == 2
@test o.doubled == 20
@test remake(o; transform=i -> 3i).doubled == 30
@test remake(o; scale=3).doubled == 6
@test remount(o; scale=4).doubled == 8

graph = declaration_graph(RhsLessFixture)
selected = declaration_selection(graph, [declaration_node_id(graph, RhsLessFixture, :doubled)])
@test declaration_node_id(graph, RhsLessFixture, :transform) in [node.id for node in selected.nodes]
@test occursin("fields: transform, lookup", sprint(print_structure, RhsLessFixture))
end

@testitem "an rhs-less call form reaches the descriptors" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

signature = property_signature(RhsLessFixture, :lookup)
@test only(signature.positional).name === :key
@test only(signature.kwargs) == (; name=:fallback, type=Int, required=false, default=0, vararg=false)

descriptor = property_descriptor(RhsLessFixture, :lookup)
@test descriptor.fixed
@test descriptor.indexed
@test descriptor.role === :input
@test descriptor.dependencies == Symbol[]

source = property_source_info(RhsLessFixture, :lookup)
@test source.dependson == Symbol[]
@test source.rhs_string == "(no rhs — forwarded/typed property)"
@test source.signature == "lookup(key::Symbol; fallback::Int = 0)"
end

@testitem "property_source_info reads a fixed field" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

# Every fixed field keeps `dependson = nothing`; this threw a MethodError on
# `iterate(::Nothing)` for any plain `a::Int`, not only for call forms.
source = property_source_info(SignatureFixture, :a)
@test source.dependson == Symbol[]
@test source.signature == "a::Int"
@test property_source_info(MarkedRhsLessFixture, :root).dependson == Symbol[]
@test property_source_info(SignatureFixture, :b).dependson == [:a]
end

@testitem "property_source_info renders the declared call" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

# The keyword block printed as a raw `$(Expr(:parameters, …))` before.
@test property_source_info(SignatureFixture, :lookup).signature == "lookup(key::Symbol; fallback::Int = 0)"
@test property_source_info(SignatureFixture, :splat).signature == "splat(xs...; kw...)"
# A call form without arguments is still called, `o.nullary()`.
@test property_source_info(SignatureFixture, :nullary).signature == "nullary()"
@test property_source_info(SignatureFixture, :b).signature == "b"
end

@testitem "a marker DynamicObjects does not own survives without a body" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

info = metafirst(MarkedRhsLessFixture, :mount)
@test Symbol("@include") in info.macros
@test info.indexed
@test collect(info.indices) == [:(key::Symbol)]
@test info.rhs === nothing
@test Symbol("@include") in metafirst(MarkedRhsLessFixture, :plain).macros

o = MarkedRhsLessFixture(:r, key -> key, 1)
@test (o.root, o.mount(:x), o.plain) == (:r, :x, 1)
end

@testitem "DynamicObjects' own body-acting markers are refused without a body" tags=[:core] setup=[DeclarationErrors] begin
using DynamicObjects

# Each changes how a body is computed, cached, queued or stored, so on a
# declaration without one it would be silently inert.
for marker in ("@cached", "@mmap", "@fresh", "@queued", "@state",
               "@progress", "@PROGRESS", "@fetch!", "@dynamic_progress")
    declaration = Expr(:macrocall, Symbol(marker), LineNumberNode(1), :(transform(i)))
    err = expansion_error(:(@dynamicstruct struct NoBody
        scale = 10
        $declaration
    end))
    message = err === nothing ? "" : sprint(showerror, err)
    @test occursin("`transform` has no right-hand side, so $marker has nothing to act on", message)
end
# A non-indexed field is refused the same way.
err = expansion_error(:(@dynamicstruct struct NoBodyField
    @cached tag::Symbol
end))
@test occursin("`tag` has no right-hand side, so @cached", sprint(showerror, err))
# `@struct` and `@options` keep their own, earlier errors for the bodiless form.
@test occursin("@struct: expected", sprint(showerror, expansion_error(:(@dynamicstruct struct NoBodyChild
    @struct child(k)
end))))
@test occursin("@options", sprint(showerror, expansion_error(:(@dynamicstruct struct NoBodyOptions
    @options parameter
end))))
# `@versioned` is DO's own but means something on a field: a cache-version
# dimension. It keeps working.
@test expansion_error(:(@dynamicstruct struct VersionedField
    @versioned tag::Symbol
    scale = 10
end)) === nothing
end

@testitem "indexed properties with a body still shadow siblings" tags=[:core] setup=[RhsLessFixtures] begin
using DynamicObjects

o = ShadowingFixture()
# The index shadows the sibling of the same name...
@test o.scaled(3) == 3
# ...while an unshadowed sibling still resolves through `__self__`.
@test o.unscaled(3) == 13
@test metafirst(ShadowingFixture, :scaled).dependson == Set{Symbol}()
@test metafirst(ShadowingFixture, :unscaled).dependson == Set([:scale])
end
