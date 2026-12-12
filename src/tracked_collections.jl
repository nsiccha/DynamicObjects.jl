# Read the original serialized file metadata in older embedded dictionaries.
mutable struct _TrackedDictFile{K,V}
    path::String
    loaded::Bool
    pending::Union{Nothing,Dict{K,V}}
    dirty::Bool
end

# Keep a missing key as supplied. Converting it here can both repeat work
# and delete an existing key on rollback if Dict rejects that conversion.
const _UndoLog{V} = Vector{Pair{Any,Union{Nothing,Some{V}}}}

mutable struct _TrackedStore{K,V}
    const path::String
    # The seed is retired on first access. A parent can serialize the
    # reference while holding its own lock without taking the child lock.
    @atomic seed::Union{Nothing,Dict{K,V}}
    pending::Union{Nothing,Dict{K,V}}
    dirty::Bool
    undo::Union{Nothing,_UndoLog{V}}
end

"""
    TrackedDict{K,V}([pairs...]; path=nothing)
    TrackedDict([iterator]; path=nothing)

A thread-safe, application-owned dictionary whose mutations are observed by
[`sync!`](@ref). Constructors copy the supplied entries; keys and values are
held by reference, as in `Dict`.

With `path`, the dictionary is kept in that file and survives a restart. The
file is read at the first access, not at construction; the supplied entries are
the initial content, used and written to the file only when it does not exist
yet. Each change is applied to a fresh copy of the entries, which is written to
a temporary file beside `path` and renamed over it before the change becomes
visible: a write that throws (a value that cannot be serialized, a full disk)
leaves the file, the entries and the version unchanged and reaches the caller,
and a process killed mid-write leaves the previous file. Changes made inside a
`get!` initializer are written with its insertion, or discarded with it when the
initializer throws. If an outer initializer catches the exception, it can
still commit its own changes. Readers wait while a change is written, and
each change rewrites the whole file. Opening the same file again in this
process returns the live dictionary, so every holder sees every change.
Differing key or value types throw an `ArgumentError`. Writers in other processes are not
coordinated. The new file is not flushed to the device (`fsync`) before the
rename, so an operating-system crash or power loss is outside this guarantee.
Links bind to their destination at open, even before the file exists.
Reopen a retargeted link to use its new destination. A serialized file-backed
dictionary reopens that destination on restore. A missing file starts empty
unless the dictionary still had unused initial entries. Both `copy` and
`deepcopy` detach from the file. Only `deepcopy` also detaches nested dictionaries.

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
whose inputs changed. A fresh object can hit a disk cache before reading the
collection, even within one process. For disk reuse across requests, initialize
the records file first and declare a computed `@versioned` property using
`file_version(path; by=:hash)`. Prefer plain properties for cheap summaries.
Ordinary in-place edits inside a value need an explicit
[`notify_change!`](@ref); arbitrary data is not recursively inspected.
"""
mutable struct TrackedDict{K,V} <: AbstractDict{K,V}
    state::_TrackedState
    entries::Dict{K,V}
    mutation_depth::Int
    notifications::Vector{Any}
    file::Union{Nothing,_TrackedStore{K,V}}
    TrackedDict{K,V}(entries::Dict{K,V}, file::Union{Nothing,_TrackedStore{K,V}}) where {K,V} =
        new{K,V}(_TrackedState(), entries, 0, Any[], file)
end

TrackedDict{K,V}(args...; path=nothing) where {K,V} = _tracked_dict(Dict{K,V}(args...), path)
TrackedDict(args...; path=nothing) = _tracked_dict(Dict(args...), path)
_tracked_dict(entries::Dict, ::Nothing) = _tracked_dict_owned(entries)
_tracked_dict(entries::Dict, path::AbstractString) = _open_tracked_file(entries, path)
_tracked_dict_owned(entries::Dict{K,V}) where {K,V} = TrackedDict{K,V}(entries, nothing)

function _open_tracked_file(initial::Dict{K,V}, path::AbstractString) where {K,V}
    _open_store(TrackedDict{K,V}, path) do target
        TrackedDict{K,V}(initial, _TrackedStore{K,V}(target, initial, nothing, false, nothing))
    end
end

# File-backed values are references. Ordinary in-memory dictionaries keep
# Julia's field representation, including backreferences and cycles.
function Serialization.serialize(s::Serialization.AbstractSerializer, d::TrackedDict)
    file = d.file
    file === nothing && return Serialization.serialize_any(s, d)
    Serialization.serialize(s, _StoreReference{typeof(d)}(file.path, @atomic file.seed))
end

function _restore_store(::Type{TrackedDict{K,V}}, path, seed) where {K,V}
    _open_tracked_file(seed === nothing ? Dict{K,V}() : seed::Dict{K,V}, path)
end

function Serialization.deserialize(s::Serialization.AbstractSerializer, ::Type{TrackedDict{K,V}}) where {K,V}
    # The old five fields can refer back to this object before the last
    # field tells us whether it has a backing file. The temporary dictionary
    # stays detached even if encountered through a cycle in an old snapshot.
    slot = last(s.pending_refs)
    d = TrackedDict{K,V}()
    Serialization.deserialize_cycle(s, d)
    d.state = Serialization.deserialize(s)
    d.entries = Serialization.deserialize(s)
    d.mutation_depth = Serialization.deserialize(s)
    d.notifications = Serialization.deserialize(s)
    file = Serialization.deserialize(s)
    file === nothing && return d
    live = _restore_store(typeof(d), file.path, file.loaded ? nothing : d.entries)
    # Rebind the same slot to the registered writer. Let Serialization
    # manage its own backreference table (its layout changed in Julia 1.14).
    push!(s.pending_refs, slot)
    Serialization.deserialize_cycle(s, live)
    live
end

function Base.deepcopy_internal(d::TrackedDict{K,V}, seen::IdDict) where {K,V}
    haskey(seen, d) && return seen[d]
    snapshot = TrackedDict{K,V}()
    seen[d] = snapshot
    snapshot.entries = Base.deepcopy_internal(_read_tracked(copy, d), seen)
    snapshot
end

# Read the file at the first access, under the dictionary's lock. Without a file,
# the initial entries become its first content.
function _load_tracked_file!(d::TrackedDict{K,V}, file::_TrackedStore) where {K,V}
    (@atomic file.seed) === nothing && return
    _check_store_path(file.path)
    if isfile(file.path)
        stored = Serialization.deserialize(file.path)
        stored isa AbstractDict || throw(ArgumentError(
            "TrackedDict: $(file.path) holds a $(typeof(stored)), not a dictionary"))
        d.entries = Dict{K,V}(stored)
    elseif !isempty(d.entries)
        _write_store(file.path, d.entries)
    end
    @atomic file.seed = nothing
    nothing
end

# The entries a read sees: inside a mutation's `get!` initializer, the copy it is
# building.
function _current_entries(d::TrackedDict, file::_TrackedStore)
    pending = file.pending
    pending === nothing ? d.entries : pending
end

# Every read records a baseline before publishing the value to its caller.
function _read_tracked(f, d::TrackedDict)
    lock(d.state.lock) do
        file = d.file
        file === nothing || _load_tracked_file!(d, file)
        _note_observed!(d.state)
        f(file === nothing ? d.entries : _current_entries(d, file))
    end
end

_poll!(d::TrackedDict) = _note_observed!(d.state)

# With a file, `f` edits a fresh copy; the copy is written and only then becomes
# the entries. A throwing `f` or write leaves the entries as they were.
function _apply_mutation!(f, d::TrackedDict, file::_TrackedStore)
    _load_tracked_file!(d, file)
    pending = file.pending
    if pending !== nothing
        result, changed = f(pending)
        file.dirty |= changed
        return (result, false)
    end
    next = copy(d.entries)
    file.pending = next
    try
        result, changed = f(next)
        changed |= file.dirty
        if changed
            _write_store(_check_store_path(file.path), next)
            d.entries = next
        end
        (result, changed)
    finally
        file.pending = nothing
        file.dirty = false
    end
end

# The mutation and its version are one publication. Nesting is possible inside
# a get! initializer: queue those notifications until the outermost mutation
# releases the lock, including when that initializer subsequently throws.
function _mutate_tracked!(f, d::TrackedDict; observe=false)
    observers = nothing
    lock(d.state.lock)
    d.mutation_depth += 1
    try
        file = d.file
        result, changed = file === nothing ? f(d.entries) : _apply_mutation!(f, d, file)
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

_undo_log(d) = d.file === nothing ? nothing : d.file.undo

# A savepoint costs only the edits made below it. All nested initializers
# share one undo log, so a failed parent also rolls back successful children.
function _remember!(d, entries, key)
    undo = _undo_log(d)
    undo === nothing && return
    if haskey(entries, key)
        push!(undo, getkey(entries, key, key) => Some(entries[key]))
    else
        push!(undo, key => nothing)
    end
end

# Read the log from its owner when unwinding. With a local alias of the
# optional vector across the throw, Julia 1.13.5 and 1.14.0-beta2 crashed
# in length(undo) on a rejected key.
function _rollback_tracked!(file, entries, start, dirty)
    undo = something(file.undo)
    while length(undo) > start
        k, old = pop!(undo)
        old === nothing ? delete!(entries, k) : (entries[k] = something(old))
    end
    file.dirty = dirty
end

function _nested_get!(f, d::TrackedDict{K,V}, entries, key, file) where {K,V}
    outer = file.undo === nothing
    outer && (file.undo = _UndoLog{V}())
    start, dirty = length(file.undo), file.dirty
    try
        _remember!(d, entries, key)
        get!(f, entries, key)
    catch
        _rollback_tracked!(file, entries, start, dirty)
        rethrow()
    finally
        outer && (file.undo = nothing)
    end
end

function Base.get!(f::Union{Function,Type}, d::TrackedDict, key)
    _mutate_tracked!(d; observe=true) do entries
        haskey(entries, key) && return (entries[key], false)
        file = d.file
        if file !== nothing && d.mutation_depth > 1
            return (_nested_get!(f, d, entries, key, file), true)
        end
        (get!(f, entries, key), true)
    end
end
Base.get!(d::TrackedDict, key, default) = get!(() -> default, d, key)

function Base.setindex!(d::TrackedDict{K,V}, value, key) where {K,V}
    _mutate_tracked!(d) do entries
        converted = convert(V, value)
        haskey(entries, key) && entries[key] === converted && return (d, false)
        _remember!(d, entries, key)
        entries[key] = converted
        (d, true)
    end
end

function Base.delete!(d::TrackedDict, key)
    _mutate_tracked!(d) do entries
        haskey(entries, key) || return (d, false)
        _remember!(d, entries, key)
        delete!(entries, key)
        (d, true)
    end
end

function Base.empty!(d::TrackedDict)
    _mutate_tracked!(d) do entries
        isempty(entries) && return (d, false)
        undo = _undo_log(d)
        if undo !== nothing
            for (key, value) in entries
                push!(undo, key => Some(value))
            end
        end
        empty!(entries)
        (d, true)
    end
end

function Base.pop!(d::TrackedDict, key)
    _mutate_tracked!(d) do entries
        _remember!(d, entries, key)
        (pop!(entries, key), true)
    end
end
function Base.pop!(d::TrackedDict, key, default)
    _mutate_tracked!(d) do entries
        haskey(entries, key) || return (default, false)
        _remember!(d, entries, key)
        (pop!(entries, key), true)
    end
end
function Base.pop!(d::TrackedDict)
    _mutate_tracked!(d) do entries
        pair = pop!(entries)
        undo = _undo_log(d)
        undo === nothing || push!(undo, pair.first => Some(pair.second))
        (pair, true)
    end
end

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
