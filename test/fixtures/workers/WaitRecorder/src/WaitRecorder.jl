# A layer that records DynamicObjects' wait stretches the way a report renderer's timing
# scope does: it registers one observer and one carried scoped value in `__init__`, so both
# exist in every process that loads it, a queue worker included, and it writes one file per
# stretch into the directory of the scope in force, nothing outside one.
module WaitRecorder
using DynamicObjects

const DIR = DynamicObjects.ScopedValues.ScopedValue{Union{Nothing,String}}(nothing)

function record(outcome::Symbol, started::Float64, ended::Float64)
    dir = DIR[]
    dir === nothing && return nothing
    write(tempname(dir; cleanup=false), join((outcome, getpid(), started, ended), '\t'))
    nothing
end

# `(outcome, pid, started, ended)` for each stretch recorded in `dir`, oldest first.
function records(dir::AbstractString)
    rows = map(readdir(dir; join=true)) do path
        outcome, pid, started, ended = split(read(path, String), '\t')
        (; outcome=Symbol(outcome), pid=parse(Int, pid), started=parse(Float64, started),
           ended=parse(Float64, ended))
    end
    # A clock tick can contain a zero-length stretch followed by another one.
    # Resolve tied starts by their ends rather than by random temporary names.
    sort!(rows; by=r -> (r.started, r.ended))
end

function __init__()
    DynamicObjects.carry_to_worker!(@__MODULE__, :DIR)
    DynamicObjects.observe_waits!(record)
end
end
