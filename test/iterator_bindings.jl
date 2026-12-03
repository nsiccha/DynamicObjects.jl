using TestItemRunner

@testmodule IteratorBindingFixtures begin
using DynamicObjects
export LoopBindings

@dynamicstruct struct LoopBindings
    values
    weights = 2 .* values
    i = 99
    rows = [(; values=x, weights=2x) for x in values]
    self_range = begin
        result = Int[]
        for values in values
            push!(result, values)
        end
        (result, values)
    end
    sequential = begin
        result = Tuple{Int,Int}[]
        for i in values, values in 1:i
            push!(result, (i, values))
        end
        (result, values, i)
    end
    destructured = begin
        result = Int[]
        for (values, weights) in zip(values, weights)
            push!(result, values + weights)
        end
        result
    end
    named = begin
        result = Int[]
        for (; values, weights) in rows
            push!(result, values + weights)
        end
        result
    end
    nested = begin
        result = Int[]
        for values in values
            for values in 1:values
                push!(result, values)
            end
        end
        result
    end
    argument_range(values) = begin
        result = Int[]
        for values in values
            push!(result, values)
        end
        result
    end
    generator = [(i, j) for i in values for j in 1:i]
    filtered = [(i, j) for i in values for j in 1:i if isodd(j)]
    rectangular = [(i, j) for i in values, j in 1:i]
end
end

@testitem "for ranges bind iterator names in order" tags=[:core] setup=[IteratorBindingFixtures] begin
    for n in (0, 1, 7, 33)
        values = collect(1:n)
        object = LoopBindings(values; __status__=nothing)
        pairs = [(i, j) for i in values for j in 1:i]
        @test object.self_range == (values, values)
        @test object.self_range[2] === values
        @test object.sequential == (pairs, values, 99)
        @test object.destructured == 3 .* values
        @test object.named == 3 .* values
        @test object.nested == [j for i in values for j in 1:i]
        @test object.argument_range(values) == values
        @test values == collect(1:n)
    end
end

@testitem "loop binding dependencies follow lexical reads" tags=[:core] setup=[IteratorBindingFixtures] begin
    dependencies(name) = Set(DynamicObjects.metafirst(LoopBindings, name).dependson)
    @test dependencies(:self_range) == Set((:values,))
    @test dependencies(:sequential) == Set((:values, :i))
    @test dependencies(:destructured) == Set((:values, :weights))
    @test dependencies(:named) == Set((:rows,))
    @test dependencies(:nested) == Set((:values,))
    @test isempty(dependencies(:argument_range))
    original = LoopBindings([1, 2]; __status__=nothing)
    @test original.nested == [1, 1, 2]
    changed = remake(original; values=[3])
    @test changed.nested == [1, 2, 3]
    @test original.nested == [1, 1, 2]
end

@testitem "comprehension range scopes remain distinct from for loops" tags=[:core] setup=[IteratorBindingFixtures] begin
    values = [1, 3, 5]
    object = LoopBindings(values; i=4, __status__=nothing)
    @test object.generator == [(i, j) for i in values for j in 1:i]
    @test object.filtered == [(i, j) for i in values for j in 1:i if isodd(j)]
    outer_i = 4
    @test object.rectangular == [(i, j) for i in values, j in 1:outer_i]
    @test Set(DynamicObjects.metafirst(LoopBindings, :generator).dependson) == Set((:values,))
    @test Set(DynamicObjects.metafirst(LoopBindings, :rectangular).dependson) == Set((:values, :i))
end
