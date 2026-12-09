# The file behind a `TrackedDict(...; path)`. `pending` is the copy an outer mutation
# is building; a mutation from inside its `get!` initializer edits that copy and sets
# `dirty`, so the outer mutation writes and publishes both.
mutable struct _TrackedDictFile{K,V}
    path::String
    loaded::Bool
    pending::Union{Nothing,Dict{K,V}}
    dirty::Bool
end
_TrackedDictFile{K,V}(path::AbstractString) where {K,V} =
    _TrackedDictFile{K,V}(abspath(path), false, nothing, false)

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
initializer throws. Readers wait while a
change is written, and each change rewrites the whole file. Constructing a
dictionary for a file whose dictionary is still reachable in this process
returns that dictionary, so every holder sees every change; differing key or
value types throw an `ArgumentError`. Writers in other processes are not
coordinated. The new file is not flushed to the device (`fsync`) before the
rename, so an operating-system crash or power loss is outside this guarantee.
`copy` returns an in-memory dictionary.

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
    file::Union{Nothing,_TrackedDictFile{K,V}}
    TrackedDict{K,V}(entries::Dict{K,V}, file::Union{Nothing,_TrackedDictFile{K,V}}) where {K,V} =
        new{K,V}(_TrackedState(), entries, 0, Any[], file)
end

TrackedDict{K,V}(args...; path=nothing) where {K,V} = _tracked_dict(Dict{K,V}(args...), path)
TrackedDict(args...; path=nothing) = _tracked_dict(Dict(args...), path)
_tracked_dict(entries::Dict, ::Nothing) = _tracked_dict_owned(entries)
_tracked_dict(entries::Dict, path::AbstractString) = _open_tracked_file(entries, path)
_tracked_dict_owned(entries::Dict{K,V}) where {K,V} = TrackedDict{K,V}(entries, nothing)

# One live dictionary per file in this process, so that holders constructed
# separately (one per request) never overwrite each other's changes. Weak: a
# dictionary nothing holds any more is collected, and the next construction reads
# the file again, which holds every change.
const _TRACKED_DICT_FILES = Dict{String,WeakRef}()
const _TRACKED_DICT_FILES_LOCK = ReentrantLock()

# The file's real path, the same before and after the file and its directories
# exist: the longest existing ancestor is resolved and the rest appended.
function _tracked_file_key(path::AbstractString)
    p = normpath(abspath(path))
    rest = String[]
    while !ispath(p) && dirname(p) != p
        pushfirst!(rest, basename(p))
        p = dirname(p)
    end
    joinpath(realpath(p), rest...)
end

function _open_tracked_file(initial::Dict{K,V}, path::AbstractString) where {K,V}
    key = _tracked_file_key(path)
    lock(_TRACKED_DICT_FILES_LOCK) do
        live = get(_TRACKED_DICT_FILES, key, WeakRef()).value
        if live !== nothing
            live isa TrackedDict{K,V} || throw(ArgumentError(
                "TrackedDict: $path is already open in this process as a " *
                "$(typeof(live)), not a TrackedDict{$K,$V}"))
            return live
        end
        filter!(entry -> entry.second.value !== nothing, _TRACKED_DICT_FILES)
        d = TrackedDict{K,V}(initial, _TrackedDictFile{K,V}(path))
        _TRACKED_DICT_FILES[key] = WeakRef(d)
        d
    end
end

function _save_tracked_file(path::AbstractString, entries)
    dir = dirname(path)
    isempty(dir) || mkpath(dir)
    _persist_store(path, entries)
end

# Read the file at the first access, under the dictionary's lock. Without a file,
# the initial entries become its first content.
function _load_tracked_file!(d::TrackedDict{K,V}, file::_TrackedDictFile) where {K,V}
    file.loaded && return
    if isfile(file.path)
        stored = Serialization.deserialize(file.path)
        stored isa AbstractDict || throw(ArgumentError(
            "TrackedDict: $(file.path) holds a $(typeof(stored)), not a dictionary"))
        d.entries = Dict{K,V}(stored)
    elseif !isempty(d.entries)
        _save_tracked_file(file.path, d.entries)
    end
    file.loaded = true
    nothing
end

# The entries a read sees: inside a mutation's `get!` initializer, the copy it is
# building.
function _current_entries(d::TrackedDict, file::_TrackedDictFile)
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
function _apply_mutation!(f, d::TrackedDict, file::_TrackedDictFile)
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
            _save_tracked_file(file.path, next)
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
