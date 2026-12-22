using TestItemRunner

# The progress and cache markers rewrite the calls and property reads a body
# evaluates. A method signature, an assignment target, a macro's name and quoted code
# are not evaluations, so every marker leaves them as written.
@testmodule BodyRewriterFixtures begin
using DynamicObjects
using DynamicObjects: Treebars
export FetchBody, ProgressBody, AllProgressBody, DynamicProgressBody, Slot, body_results

mutable struct Slot
    v::Any
end

# The same body under each marker that rewrites it.
macro marked_struct(name, marker)
    mark(def) = Expr(:macrocall, marker, __source__, def)
    esc(quote
        @dynamicstruct struct $name
            x::Int
            step(k) = k + x
            $(mark(:(short = begin
                h(v, w=x) = v + w + step(1)
                h(2)
            end)))
            $(mark(:(long = begin
                function h(v; w=x)
                    v + w + step(1)
                end
                h(2; w=3)
            end)))
            $(mark(:(lambda = begin
                h = (v::Int, w=x) -> v + w + step(1)
                h(2)
            end)))
            $(mark(:(targets = begin
                slot = Slot(0)
                slot.v = step(1)
                slot.v += x
                list = Slot([0, 0])
                list.v[1] = step(2)
                list.v[step(0)] += 1
                list.v .+= 1
                pair = Slot(0)
                (slot.v, (pair.v, rest...)) = (slot.v + 1, (step(3), 8, 9))
                (slot.v, list.v, pair.v, rest)
            end)))
            $(mark(:(macros = begin
                values = [1, 2, 3]
                part = Base.@views values[1:step(1)]
                Treebars.@progress "phase" for i in 1:1
                    step(i)
                end
                (sum(part), :(slot.v = step(1)))
            end)))
            $(mark(:(nested = let a = step(1)
                let b = a + step(1)
                    total = 0
                    for i in 1:b, j in 1:step(0)
                        total += i * j
                    end
                    total
                end
            end)))
        end
    end)
end
@marked_struct FetchBody var"@fetch!"
@marked_struct ProgressBody var"@progress"
@marked_struct AllProgressBody var"@PROGRESS"
@marked_struct DynamicProgressBody var"@dynamic_progress"
end

@testitem "body rewriters leave signatures, targets and macro names alone" tags=[:core] setup=[BodyRewriterFixtures] begin
    for T in (FetchBody, ProgressBody, AllProgressBody, DynamicProgressBody)
        @testset "$T" begin
            o = T(1)
            @test o.short == 5
            @test o.long == 7
            @test o.lambda == 5
            @test o.targets == (4, [5, 1], 4, (8, 9))
            @test o.macros == (3, :(slot.v = step(1)))
            @test o.nested == 10
        end
    end
end

@testitem "call-site markers leave signatures and targets alone" tags=[:core] setup=[BodyRewriterFixtures] begin
    using DynamicObjects
    memo = @memo! begin
        h(v, w=1) = v + w
        h(2)
    end
    @test memo == 3
    uncached = @fresh begin
        function h(v)
            v + 1
        end
        h(2)
    end
    @test uncached == 3
    slot = Slot(1)
    progress = nothing
    @test (@fetch! progress begin
        slot.v = 5
        slot.v += 1
        slot.v
    end) == 6
end

@testitem "stacked markers still reach the indexed property" tags=[:core] begin
    using DynamicObjects
    # `@memo!` / `@fresh` expand after the enclosing marker and keep their meaning.
    for marker in (Symbol("@dynamic_progress"), Symbol("@fetch!"), Symbol("@PROGRESS"), Symbol("@progress"))
        T = gensym(:Stacked)
        body = Expr(:macrocall, marker, LineNumberNode(1, :none),
            :(both = ((@memo! draw(1)), (@fresh draw(1)), draw(1; k=2), map(v -> draw(v), [1, 1]))))
        @eval @dynamicstruct struct $T
            calls = Ref(0)
            draw(n; k=0) = (calls[] += 1; n + k)
            $body
        end
        o = Base.invokelatest(getfield(@__MODULE__, T))
        @test Base.invokelatest(getproperty, o, :both) == (1, 1, 3, [1, 1])
    end
end
