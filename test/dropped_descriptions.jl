using TestItemRunner

# A description belongs to the declaration after it. One that another description or the
# end of the body follows is dropped, and the expansion warns with the place it was
# written (snag docstring-follow-d837869e). Julia's parser leaves the strings of a
# `struct … end` body alone, and wraps those of a `begin … end` body in `@doc`, so both
# kinds of body are covered.

@testitem "a description that another description follows is reported" tags=[:core] begin
    source = """
    @dynamicstruct struct MovedAway
        x::Int
        \"\"\"
        Text written for `first_one`.

        More of it.
        \"\"\"

        \"\"\"Text of `second_one`.\"\"\"
        second_one = x + 1
        first_one = x
    end
    """
    @test_logs (:warn, r"MovedAway: no declaration follows the description at moved\.jl:3, .*\"Text written for `first_one`\.\"") include_string(
        @__MODULE__, source, "moved.jl")
    # The struct is defined, and the other description stays with its own property.
    o = MovedAway(1)
    @test (o.first_one, o.second_one) == (1, 2)
    @test DynamicObjects._property_description(o, Val(:second_one)) == "Text of `second_one`."
    @test DynamicObjects.metafirst(MovedAway, :first_one).doc === nothing
end

@testitem "each dropped description is reported at its own line" tags=[:core] begin
    source = """
    @dynamicstruct struct SeveralDropped
        x::Int
        "one"
        "two \$(x)"
        "three"
        y = x
        "four"
    end
    """
    @test_logs((:warn, r"several\.jl:3, .*\"one\""), (:warn, r"several\.jl:4, .*two"),
               (:warn, r"several\.jl:7, .*\"four\""),
               include_string(@__MODULE__, source, "several.jl"))
    @test DynamicObjects._property_description(SeveralDropped(1), Val(:y)) == "three"
end

@testitem "a dropped description in a begin body is reported" tags=[:core] begin
    source = """
    @dynamicstruct ShortForm(x::Int) = begin
        "short dropped"

        "kept"
        y = x
        @struct child = begin
            "child dropped"

            "child kept"
            z = y + 1
            "child last"
        end
        "short last"
    end
    """
    # The inline child is expanded after its parent's own body is read.
    @test_logs((:warn, r"ShortForm: .*short\.jl:2, .*\"short dropped\""),
               (:warn, r"ShortForm: .*short\.jl:13, .*\"short last\""),
               (:warn, r"child_inline: .*short\.jl:7, .*\"child dropped\""),
               (:warn, r"child_inline: .*short\.jl:11, .*\"child last\""),
               include_string(@__MODULE__, source, "short.jl"))
    o = ShortForm(1)
    @test DynamicObjects._property_description(o, Val(:y)) == "kept"
    @test o.child.z == 2
    @test DynamicObjects._property_description(o.child, Val(:z)) == "child kept"
end

@testitem "a description with a declaration after it is not reported" tags=[:core] begin
    source = """
    "The type's own text."
    @dynamicstruct struct AllAttached
        "a fixed field"
        x::Int
        "separated by a blank line"

        # and a comment
        y = x
        "an indexed property"
        f(i) = x + i
        "a marked property"
        @cached z = x
        "a destructuring declaration"
        (a, b) = (x, y)
        "a member method"
        total(__self__) = x + y
        "an inline child"
        @struct child = begin
            "inside it"
            w = x
        end
        undocumented = x
    end
    """
    @test_logs include_string(@__MODULE__, source, "attached.jl")
    @test DynamicObjects._property_description(AllAttached(1), Val(:y)) == "separated by a blank line"
end
