using TestItemRunner

# Exercise rejected declarations without installing types or methods.
@testmodule DeclarationErrors begin
using DynamicObjects
export expansion_error

expansion_error(source::AbstractString) =
    expansion_error(Meta.parseall(source; filename="pair.jl").args[end])

function expansion_error(ex)
    try
        macroexpand(@__MODULE__, ex)
        nothing
    catch e
        e isa LoadError ? e.error : e
    end
end
end
