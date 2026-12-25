using TestItemRunner

# todo 0u7l80s: an input is a Julia field, and a read takes the field first. A body
# declared under an input's name was accepted and could never run.

@testmodule InputAndBodyFixtures begin
using DynamicObjects
export OptionsBeside, SameNameBodies, ChildOwnName, expansion_error

# `@options` declares the values of an input. It is stored under `__options__`.
@dynamicstruct struct OptionsBeside
    study::Symbol
    @options study = [:north, :south]
    label = string(study)
end

@dynamicstruct struct SameNameBodies
    x::Int
    y(k::Int) = x + k
    y(k::String) = string(k, x)
end

# A child may reuse a name that its parent declares either way.
@dynamicstruct struct ChildOwnName
    x::Int
    y = x + 1
    @struct child(k) = begin
        x = 10k
        y(j) = x + j
    end
end

# The error `@dynamicstruct` raises while expanding `source`, or `nothing`.
function expansion_error(source)
    try
        macroexpand(@__MODULE__, Meta.parseall(source; filename="pair.jl").args[end])
        nothing
    catch e
        e isa LoadError ? e.error : e
    end
end
end

@testitem "a body under an input's name is refused with both lines" tags=[:core] setup=[InputAndBodyFixtures] begin
# (body, name, line of the input, line of the body)
refused = (
    ("x\nx(k) = 10k", "x", 2, 3),
    ("x(k) = 10k\nx", "x", 3, 2),
    ("x::Int\nx = 5", "x", 2, 3),
    ("x(k)\nx(k) = 10k", "x", 2, 3),
    ("x(k::Int)\nother = 1\nx(k::String) = k", "x", 2, 4),
    ("pair\nx\n(; x) = pair", "x", 3, 4),
    ("x\nx, y = (1, 2)", "x", 2, 3),
    ("x\n@cached x(k) = 10k", "x", 2, 3),
    ("x\n@struct x(k) = begin\n    z = k\nend", "x", 2, 3),
)
for (body, name, input, computed) in refused
    err = expansion_error("@dynamicstruct struct Refused\n$body\nend")
    @test err isa ErrorException
    err isa ErrorException || continue
    @test occursin("Refused: `$name` is declared twice", err.msg)
    @test occursin("input (near pair.jl:$input)", err.msg)
    @test occursin("value (near pair.jl:$computed)", err.msg)
end
# The arguments of the short form are inputs as well.
err = expansion_error("@dynamicstruct Short(x::Int) = begin\n    x = 5\nend")
@test err isa ErrorException &&
    occursin("`x` is declared twice, once as a constructor input (in the signature)", err.msg)
end

@testitem "an index argument of a child cannot also be its input" tags=[:core] setup=[InputAndBodyFixtures] begin
err = expansion_error("""
@dynamicstruct struct Outer
    @struct entry(k) = begin
        k::Int
        z = k
    end
end""")
@test err isa ErrorException && occursin("`k` is declared twice", err.msg) &&
    occursin("value (in the signature)", err.msg)
end

# HTMXObjects puts `__req__ = …` and other defaults in front of a struct body.
@testitem "an input wins over a default that a surrounding macro adds" tags=[:core] setup=[InputAndBodyFixtures] begin
using DynamicObjects
macro with_default(ex)
    pushfirst!(ex.args[3].args, :(__appdata__ = nothing))
    esc(:(@dynamicstruct $ex))
end
@with_default struct Supplied
    __appdata__::Int
    doubled = 2 * __appdata__
end
@test (Supplied(3).__appdata__, Supplied(3).doubled) == (3, 6)
# Julia 1.14 gives such a default the line of the statement behind it, as if it stood there.
for body in ("__appdata__ = nothing; __appdata__::Int", "__appdata__::Int\n__appdata__ = nothing")
    @test expansion_error("@dynamicstruct struct Lined\n$body\nend") === nothing
end
end

@testitem "declarations that only look like such a pair stay accepted" tags=[:core] setup=[InputAndBodyFixtures] begin
using DynamicObjects
o = OptionsBeside(:north)
@test (o.study, o.label) == (:north, "north")
@test DynamicObjects.property_options(o, :study) == [:north, :south]
s = SameNameBodies(1)
@test (s.y(2), s.y("a")) == (3, "a1")
p = ChildOwnName(1)
@test (p.x, p.y, p.child(2).x, p.child(2).y(3)) == (1, 2, 20, 23)
end
