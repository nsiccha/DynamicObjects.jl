using TestItemRunner

# `print_structure`, `lint_index` and `callers_by_name` read one analysis of the
# declarations below a root type (`_TypeTree`).
@testmodule StructureFixtures begin
using DynamicObjects
export StructureRoot, TypedMembers, ArgumentShapes, shorts

@dynamicstruct struct StructureData
    source::String
    tables(name) = string(source, name)
    @struct config = begin
        depth = 1
        label = "a"
        nested(key) = tables(key)
    end
    @struct wide = begin
        first_part = 1
        second_part = 2
    end
end

@dynamicstruct struct StructureRoot
    root_dir::String
    __appdata__::StructureData = StructureData(root_dir)
    title = "t"
    αβ_first = 1
    αβ_second = 2
    @struct report(posterior_name) = begin
        summary(chain) = string(chain, posterior_name)
        table = summary(__parent__.title)
        other = summary(__parent__.title)
        depth = __appdata__.config.depth
    end
    @struct single = begin
        lonely = 1
    end
    quoted = :(report("quoted"))
    page(; body=report("x").table) = body
    bracket = report["x"]
end

# A property typed with something that has no definite field names.
@dynamicstruct struct TypedMembers
    size::Int
    pair::Tuple{Int,Int} = (1, 2)
    maybe::Union{Nothing,Int} = nothing
    items::AbstractVector = [1]
    port::Int = 8080
    scaled(factor) = factor * size
    result = scaled(2)
end

@dynamicstruct struct ArgumentShapes
    size::Int
    fit(first_arg, second_arg=1) = first_arg + second_arg + size
    tagged(::Val{:a}, name) = string(name, size)
    @cached thin(xs, scale=1) = identity(xs, scale)
    called = tagged(Val(:a), __self__.size)
    again = tagged(Val(:a), __self__.size)
end

shorts(T, prop) = [m.short for (_, entry) in lint_index(T) for m in entry.msgs if m.prop === prop]
end

@testitem "the structure of a tree renders with its lints" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    text = sprint(print_structure, StructureRoot)
    @test occursin("StructureRoot", text)
    @test occursin("report(posterior_name)", text)
    @test occursin("config", text)
    @test !occursin("__parent__.title =", text)
    @test sprint(print_structure, StructureRoot) == text
    html = sprint(show, MIME"text/html"(), DynamicObjects.structure(StructureRoot))
    @test startswith(html, "<pre class=\"do-structure\">")
end

@testitem "lints follow calls through the tree" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    @test any(contains("`chain` always passed `StructureRoot.title`"), shorts(StructureRoot, :summary))
    @test any(contains("use `o.report(...)`"), shorts(StructureRoot, :bracket))
    @test any(contains("singleton: only one user property `lonely`"), shorts(StructureRoot, nothing))
    @test any(contains("`αβ_*` siblings"), shorts(StructureRoot, nothing))
    @test any(contains("only referenced from `StructureRoot_report_inline`'s subtree"), shorts(StructureRoot, :config))
end

@testitem "a call is found in an argument default and not in quoted code" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    @test [(caller, args) for (_, caller, args) in callers_by_name(:report, StructureRoot)] == [(:page, Any["x"])]
    @test [caller for (_, caller, _) in callers_by_name(:tables, StructureRoot)] == [:nested]
    @test isempty(callers_by_name(:absent, StructureRoot))
end

@testitem "the tree lists its types in declaration order" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    children = tree_children_map(StructureRoot)
    @test first.(children[StructureRoot]) == [:__appdata__, :report, :single]
    @test lookup_type(StructureRoot, "StructureRoot_report_inline") === last(children[StructureRoot][2])
    @test lookup_type(StructureRoot, "Absent") === nothing
end

@testitem "a typed property of any type renders and is linted" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    text = @test_logs sprint(print_structure, TypedMembers)
    for name in ("pair", "maybe", "items", "port", "scaled(factor)")
        @test occursin(name, text)
    end
    @test @test_logs(lint_index(TypedMembers)) isa Dict
    @test lookup_type(TypedMembers, "Int64") === Int64
end

@testitem "lints read every positional argument" tags=[:core] setup=[StructureFixtures] begin
    using DynamicObjects
    # The anonymous `::Val{:a}` keeps its position, so `name` is the constant one.
    @test any(contains("redundant arg: `name` always passed `ArgumentShapes.size`"), shorts(ArgumentShapes, :tagged))
    @test any(contains("cryptic arg name(s): `xs`"), shorts(ArgumentShapes, :thin))
    @test any(contains("thin @cached wrapper"), shorts(ArgumentShapes, :thin))
    @test DynamicObjects._positional_names(DynamicObjects.metafirst(ArgumentShapes, :fit).indices) == [:first_arg, :second_arg]
end
