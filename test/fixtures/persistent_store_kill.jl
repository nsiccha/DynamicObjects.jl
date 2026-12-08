# Child process for test/persistent_stores.jl: start a PersistentSet write, signal
# that it is under way, and stall inside it until the parent kills this process.
using DynamicObjects, Serialization

path, ready = ARGS

struct Stalls end
function Serialization.serialize(s::Serialization.AbstractSerializer, ::Stalls)
    # Larger than an IOStream's buffer, so these bytes reach the file being written.
    Serialization.serialize(s, repeat("x", 1_000_000))
    touch(ready)
    sleep(3600)
end

push!(PersistentSet(path), Stalls())
