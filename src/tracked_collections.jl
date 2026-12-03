"""
    TrackedDict{K,V}([pairs...])
    TrackedDict([iterator])

A thread-safe, application-owned dictionary whose mutations are observed by
[`sync!`](@ref). Constructors copy the supplied entries; keys and values are
held by reference, as in `Dict`.

`get!(make_value, dict, key)` checks and initializes under one lock: racing
callers for a missing key run one successful initializer and receive the same
stored value. A throwing initializer inserts nothing. Initializers serialize
with all accesses to this dictionary; they must not wait for another task that
needs it. Ordinary hits do not change the version.

Insertion, replacement, deletion and nonempty `empty!` advance
[`tracked_version`](@ref). Assigning the identical value (`===`) to an existing
key, deleting an absent key and emptying an empty dictionary are no-ops.
[`on_change!`](@ref) observers run after the mutation, outside the lock.

Iteration, `pairs`, `keys`, `values` and `copy` each take a shallow snapshot
under the lock. A snapshot is independent of later membership changes; the
objects it holds are shared. Separate reads are separate snapshots.

Values stay strongly retained until explicitly removed or this dictionary's
lifetime ends. Removal does not cancel work or invalidate other references.
Keep the owning object across requests. Declare `@state entries = TrackedDict()`
if cache clears must preserve the collection. `sync!` keeps the dictionary,
syncs nested dynamic objects and tracked values, and drops derived properties
whose inputs changed. Ordinary in-place edits inside a value need an explicit
[`notify_change!`](@ref); arbitrary data is not recursively inspected.
"""
mutable struct TrackedDict{K,V} <: AbstractDict{K,V}
    state::_TrackedState
    entries::Dict{K,V}
    mutation_depth::Int
    notifications::Vector{Any}
    TrackedDict{K,V}(entries::Dict{K,V}, ::Nothing) where {K,V} =
        new{K,V}(_TrackedState(), entries, 0, Any[])
end

TrackedDict{K,V}(args...) where {K,V} = TrackedDict{K,V}(Dict{K,V}(args...), nothing)
TrackedDict(args...) = _tracked_dict_owned(Dict(args...))
_tracked_dict_owned(entries::Dict{K,V}) where {K,V} = TrackedDict{K,V}(entries, nothing)

# Every read records a baseline before publishing the value to its caller.
function _read_tracked(f, d::TrackedDict)
    lock(d.state.lock) do
        _note_observed!(d.state)
        f(d.entries)
    end
end

_poll!(d::TrackedDict) = _note_observed!(d.state)

# The mutation and its version are one publication. Nesting is possible inside
# a get! initializer: queue those notifications until the outermost mutation
# releases the lock, including when that initializer subsequently throws.
function _mutate_tracked!(f, d::TrackedDict; observe=false)
    observers = nothing
    lock(d.state.lock)
    d.mutation_depth += 1
    try
        result, changed = f(d.entries)
        if changed
            d.state.version += UInt64(1)
            append!(d.notifications, d.state.observers)
        end
        observe && _note_observed!(d.state)
        result
    finally
        d.mutation_depth -= 1
        # Detach a pending batch before callbacks can re-enter. With no pending
        # callbacks, keep the empty buffer for hits and unobserved mutations.
        if d.mutation_depth == 0 && !isempty(d.notifications)
            observers = d.notifications
            d.notifications = Any[]
        end
        unlock(d.state.lock)
        observers === nothing || _notify_observers(observers)
    end
end

Base.length(d::TrackedDict) = _read_tracked(length, d)
Base.isempty(d::TrackedDict) = _read_tracked(isempty, d)
Base.haskey(d::TrackedDict, key) = _read_tracked(entries -> haskey(entries, key), d)
Base.getindex(d::TrackedDict, key) = _read_tracked(entries -> entries[key], d)
Base.get(d::TrackedDict, key, default) = _read_tracked(entries -> get(entries, key, default), d)
function Base.get(f::Union{Function,Type}, d::TrackedDict, key)
    found, value = _read_tracked(d) do entries
        haskey(entries, key) ? (true, entries[key]) : (false, nothing)
    end
    found ? value : f()
end

function Base.get!(f::Union{Function,Type}, d::TrackedDict, key)
    _mutate_tracked!(d; observe=true) do entries
        haskey(entries, key) && return (entries[key], false)
        (get!(f, entries, key), true)
    end
end
Base.get!(d::TrackedDict, key, default) = get!(() -> default, d, key)

function Base.setindex!(d::TrackedDict{K,V}, value, key) where {K,V}
    _mutate_tracked!(d) do entries
        converted = convert(V, value)
        haskey(entries, key) && entries[key] === converted && return (d, false)
        entries[key] = converted
        (d, true)
    end
end

function Base.delete!(d::TrackedDict, key)
    _mutate_tracked!(d) do entries
        haskey(entries, key) || return (d, false)
        delete!(entries, key)
        (d, true)
    end
end

function Base.empty!(d::TrackedDict)
    _mutate_tracked!(d) do entries
        isempty(entries) && return (d, false)
        empty!(entries)
        (d, true)
    end
end

function Base.pop!(d::TrackedDict, key)
    _mutate_tracked!(d) do entries
        (pop!(entries, key), true)
    end
end
function Base.pop!(d::TrackedDict, key, default)
    _mutate_tracked!(d) do entries
        haskey(entries, key) || return (default, false)
        (pop!(entries, key), true)
    end
end
Base.pop!(d::TrackedDict) = _mutate_tracked!(entries -> (pop!(entries), true), d)

function notify_change!(d::TrackedDict)
    _mutate_tracked!(_ -> (d.state.version + UInt64(1), true), d)
end

Base.keys(d::TrackedDict) = _read_tracked(entries -> collect(keys(entries)), d)
Base.values(d::TrackedDict) = _read_tracked(entries -> collect(values(entries)), d)
Base.pairs(d::TrackedDict) = _read_tracked(collect, d)
Base.copy(d::TrackedDict) = _tracked_dict_owned(_read_tracked(copy, d))
Base.empty(d::TrackedDict, ::Type{K}, ::Type{V}) where {K,V} = TrackedDict{K,V}()

# `collect` must not preallocate from a separate length read: membership can
# change before iteration starts. The iterator state owns its one snapshot.
Base.IteratorSize(::Type{<:TrackedDict}) = Base.SizeUnknown()
Base.iterate(d::TrackedDict) = iterate(d, (pairs(d), 1))
function Base.iterate(::TrackedDict, (snapshot, index))
    index > length(snapshot) && return nothing
    (snapshot[index], (snapshot, index + 1))
end
