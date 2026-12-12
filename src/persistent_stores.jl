# --- Persistent stores ---
#
# `PersistentSet`, `LazyPersistentDict` and `SharedFileTracker` keep their data in one
# serialized file and rewrite the whole file on every change, as `@persist` rewrites a
# mutated cache entry. Unlike a computed disk-cache entry, such a file has no recompute
# path: a torn write loses the data and makes the next load throw (snag
# `persistentset-re-d5536a91`). Each change therefore writes the store's next content
# through `_atomic_write` and applies it in memory only once the file is in place.

# Raises when the wrapped stream takes fewer bytes than asked. A write larger than an
# IOStream's buffer goes straight to the file, and on a full disk it can return normally
# having written nothing (a 1 MiB array on Linux did); `Serialization` ignores the count,
# so without this check a truncated store file would be renamed into place.
struct _CheckedWrites{T<:IO} <: IO
    io::T
end
_wrote(got, want) = got == want ? got :
    error("incomplete write: the stream took $got of $want bytes (is the disk full?)")
Base.write(w::_CheckedWrites, b::UInt8) = _wrote(write(w.io, b), 1)
Base.unsafe_write(w::_CheckedWrites, p::Ptr{UInt8}, n::UInt) = _wrote(unsafe_write(w.io, p, n), n)

# The bytes `Serialization.serialize(path, data)` writes, checked complete once closed.
function _save_store_file(path::AbstractString, data)
    n = open(path, "w") do io
        Serialization.serialize(_CheckedWrites(io), data)
        position(io)
    end
    filesize(path) == n ||
        error("incomplete write to $path: wrote $n bytes, but the file holds $(filesize(path))")
    nothing
end

# Resolve links even before the target exists. Resolve the parent before
# applying ".." or interpreting a relative link. realpath handles the full
# existing prefix, including the platform's spelling of the root.
_store_path(path::AbstractString) = _resolve_store(joinpath(pwd(), path), Set{String}())

function _resolve_store(path, links)
    if islink(path)
        # Canonicalize the name itself so "./link" cannot hide a cycle.
        path = joinpath(realpath(dirname(path)), basename(path))
        path in links && throw(ArgumentError("symlink loop in store path $path"))
        push!(links, path)
        return _resolve_store(joinpath(dirname(path), readlink(path)), links)
    end
    ispath(path) && return realpath(path)
    parent = dirname(path)
    parent == path && return realpath(path) # report an inaccessible root
    target = normpath(joinpath(_resolve_store(parent, links), basename(path)))
    islink(target) ? _resolve_store(target, links) : target
end

# Both the registry and each open handle use the destination, never the
# spelling supplied by a caller. A handle must not silently follow a new link
# installed in place of its bound destination.
function _check_store_path(target)
    _store_path(target) == target || throw(ArgumentError(
        "store destination $target has changed through a symlink, reopen the store"))
    target
end

const _OPEN_STORES = Dict{String,WeakRef}()
const _OPEN_STORES_LOCK = ReentrantLock()
const _NEXT_STORE_SWEEP = Ref(64)

function _open_store(create, ::Type{T}, path) where T
    target = _store_path(path)
    lock(_OPEN_STORES_LOCK) do
        ref = get(_OPEN_STORES, target, nothing)
        live = ref === nothing ? nothing : ref.value
        if live !== nothing
            live isa T || throw(ArgumentError(
                "$path is already open in this process as a $(typeof(live)), expected $T"))
            return live
        end
        # Amortize cleanup across opens, even with many live stores.
        if length(_OPEN_STORES) >= _NEXT_STORE_SWEEP[]
            filter!(entry -> entry.second.value !== nothing, _OPEN_STORES)
            _NEXT_STORE_SWEEP[] = max(64, 2 * length(_OPEN_STORES))
        end
        store = create(target)
        _OPEN_STORES[target] = WeakRef(store)
        store
    end
end

# Serialize handles under a distinct type. Older readers cannot mistake a
# reference for a snapshot of the fields of the original mutable object.
struct _StoreReference{T}
    path::String
    seed::Union{Nothing,Dict}
end

function Serialization.deserialize(s::Serialization.AbstractSerializer, ::Type{_StoreReference{T}}) where T
    path = Serialization.deserialize(s)
    seed = Serialization.deserialize(s)
    _restore_store(T, path, seed)
end

_persist_store(path::AbstractString, data) = _write_store(_store_path(path), data)

function _write_store(target, data)
    mkpath(dirname(target))
    mode = isfile(target) ? filemode(target) & 0o7777 : nothing
    _atomic_write(target) do tmp
        _save_store_file(tmp, data)
        mode === nothing || chmod(tmp, mode)
    end
    nothing
end

# --- PersistentSet ---

"""
    PersistentSet(path)

A thread-safe `Set` that persists to disk via `Serialization`. Loads existing
data from `path` on construction, or starts empty if the file doesn't exist.
Opening the same destination again in this process shares the live set and
lock. Restoring a saved handle or using `deepcopy` also shares that set.
Use `collect` for an independent snapshot. Iteration retains the membership
at its first step. Other processes' writes are uncoordinated. Reopen a
retargeted link to use its new destination.

Each `push!` and `pop!` writes the whole set to a temporary file beside `path`
and renames it over `path`, so the file always holds a complete set: a process
that crashes or is killed mid-write, or a disk that fills, leaves the previous
content in place. A write that throws leaves both the file and the in-memory
set unchanged. A symlinked `path` is written at its target, and the file keeps
its permission bits. The new file is not flushed to the device (`fsync`) before
the rename, so an operating-system crash or power loss is outside this guarantee.
"""
mutable struct PersistentSet{P<:AbstractString,S<:AbstractSet}
    const lock::ReentrantLock
    const path::P
    data::S
end

# Only a recursive reference needs a shell before we know the set's type.
# Its serialized handle supplies that type. Protected by _OPEN_STORES_LOCK.
const _READING_SETS = Set{String}()
PersistentSet(path) = _open_set(path, Set{Any})
function _open_set(path, ::Type{S}) where S
    _open_store(PersistentSet, path) do target
        if target in _READING_SETS || !isfile(target)
            return PersistentSet(ReentrantLock(), target, S())
        end
        push!(_READING_SETS, target)
        try
            data = Serialization.deserialize(target)
            data isa AbstractSet || throw(ArgumentError("PersistentSet: $target does not hold a set"))
            ref = get(_OPEN_STORES, target, nothing)
            shell = ref === nothing ? nothing : ref.value
            shell === nothing && return PersistentSet(ReentrantLock(), target, data)
            shell.data = data::typeof(shell.data)
            shell
        finally
            delete!(_READING_SETS, target)
            delete!(_OPEN_STORES, target)
        end
    end
end

Serialization.serialize(s::Serialization.AbstractSerializer, set::PersistentSet) =
    Serialization.serialize(s, _StoreReference{typeof(set)}(set.path, nothing))
_restore_store(::Type{PersistentSet{P,S}}, path, _) where {P,S} = _open_set(path, S)
Base.deepcopy_internal(set::PersistentSet, ::IdDict) = set

# The old, immutable handle was serialized as a lock, a path and a snapshot.
function Serialization.deserialize(s::Serialization.AbstractSerializer, ::Type{PersistentSet{P,S}}) where {P,S}
    Serialization.deserialize(s)
    path = Serialization.deserialize(s)
    Serialization.deserialize(s)
    _open_set(path, S)
end

function _edit_set!(edit!, s::PersistentSet{P,S}, item) where {P,S}
    @lock s.lock begin
        edit! === push! && item in s.data && return s
        next = copy(s.data)::S
        edit!(next, item)
        _write_store(_check_store_path(s.path), next)
        s.data = next
    end
    s
end
Base.push!(s::PersistentSet, item) = _edit_set!(push!, s, item)
Base.pop!(s::PersistentSet, item) = _edit_set!(pop!, s, item)
Base.in(item, s::PersistentSet) = @lock s.lock item in s.data
Base.length(s::PersistentSet) = @lock s.lock length(s.data)
Base.collect(s::PersistentSet) = @lock s.lock collect(s.data)
# Published sets are never edited again. Keep iterating the same one.
Base.iterate(s::PersistentSet) = _iterate_set(@lock s.lock s.data)
Base.iterate(::PersistentSet, (data, state)) = _iterate_set(data, state)
function _iterate_set(data, state...)
    result = iterate(data, state...)
    result === nothing && return nothing
    item, next = result
    (item, (data, next))
end
Base.show(io::IO, s::PersistentSet) = print(io, "PersistentSet(", length(s), " items, ", s.path, ")")

# --- LazyPersistentDict ---

"""
    LazyPersistentDict{D<:AbstractDict}(path[, empty_data]; seed!)

Threadsafe dict backed by `Serialization.serialize`/`deserialize`. The backing
file path is resolved lazily via a callable `path` so the constructor
itself is precompile-safe (no `mkpath`, no file I/O). The on-disk file is
loaded on the first operation (double-checked under the lock), and the
optional `seed!(data)` callback runs once after load if the dict is empty.
Mutations persist to disk synchronously under the lock.

Each mutation writes the whole dict to a temporary file beside the backing file
and renames it over that file, as [`PersistentSet`](@ref) does: a crash, kill
or full disk mid-write leaves the previous content, and a write that throws
leaves both the file and the in-memory dict unchanged.

`path` may be an `AbstractString` (fixed path) or a 0-arg function returning
a `String`. The first successful load binds the resolved destination.
Pass an ordered backing dict (e.g. `OrderedDict{K,V}()`) to preserve insertion
order. The constructor argument supplies initial contents
and the dictionary type. Read through the wrapper to see subsequent changes.
Each write publishes the exact staged dictionary after persistence succeeds.
"""
mutable struct LazyPersistentDict{D<:AbstractDict}
    path_fn::Function
    data::D
    seed!::Function
    lock::ReentrantLock
    loaded::Bool
end

_no_seed!(_) = nothing

_path_fn(path::AbstractString) = (let p = String(path); () -> p end)
_path_fn(path) = path

function LazyPersistentDict(path, empty_data::D = Dict{Any,Any}();
        seed! = _no_seed!) where {D<:AbstractDict}
    LazyPersistentDict{D}(_path_fn(path), empty_data, seed!, ReentrantLock(), false)
end

# Stage loads and seeding too. A failing merge, seed callback or write leaves
# both the caller's dictionary and the next attempt's starting point alone.
function _ensure_loaded!(d::LazyPersistentDict{D}) where D
    @lock d.lock begin
        d.loaded && return
        target = _store_path(d.path_fn())
        next = if isfile(target)
            loaded = Serialization.deserialize(target)
            loaded isa D ? loaded : merge!(copy(d.data)::D, loaded)
        else
            copy(d.data)::D
        end
        if isempty(next)
            d.seed!(next)
            isempty(next) || _write_store(target, next)
        end
        d.path_fn = _path_fn(target)
        d.data = next
        d.loaded = true
    end
end

# The type check precedes the write. Never replay a conversion, hash or
# dictionary operation after committing the file.
function _publish_dict!(d::LazyPersistentDict{D}, next::D) where D
    _write_store(_check_store_path(d.path_fn()), next)
    d.data = next
end

Base.keys(d::LazyPersistentDict) = (_ensure_loaded!(d); @lock d.lock collect(keys(d.data)))
Base.values(d::LazyPersistentDict) = (_ensure_loaded!(d); @lock d.lock collect(values(d.data)))
Base.pairs(d::LazyPersistentDict) = (_ensure_loaded!(d); @lock d.lock collect(pairs(d.data)))
Base.length(d::LazyPersistentDict) = (_ensure_loaded!(d); @lock d.lock length(d.data))
Base.isempty(d::LazyPersistentDict) = (_ensure_loaded!(d); @lock d.lock isempty(d.data))
Base.haskey(d::LazyPersistentDict, k) = (_ensure_loaded!(d); @lock d.lock haskey(d.data, k))
Base.getindex(d::LazyPersistentDict, k) = (_ensure_loaded!(d); @lock d.lock d.data[k])
Base.get(d::LazyPersistentDict, k, default) = (_ensure_loaded!(d); @lock d.lock get(d.data, k, default))

function Base.iterate(d::LazyPersistentDict, st=nothing)
    if st === nothing
        _ensure_loaded!(d)
        snap = @lock d.lock collect(pairs(d.data))
        rv = iterate(snap)
        rv === nothing && return nothing
        (pair, idx) = rv
        return (pair, (snap, idx))
    end
    (snap, idx) = st
    rv = iterate(snap, idx)
    rv === nothing && return nothing
    (pair, next_idx) = rv
    (pair, (snap, next_idx))
end
Base.IteratorSize(::Type{<:LazyPersistentDict}) = Base.HasLength()
Base.eltype(::Type{LazyPersistentDict{D}}) where {D<:AbstractDict} = eltype(D)

function Base.setindex!(d::LazyPersistentDict, v, k)
    _ensure_loaded!(d)
    @lock d.lock begin
        next = copy(d.data)
        next[k] = v
        _publish_dict!(d, next)
    end
    v
end

function Base.delete!(d::LazyPersistentDict, k)
    _ensure_loaded!(d)
    @lock d.lock begin
        next = copy(d.data)
        delete!(next, k)
        _publish_dict!(d, next)
    end
    d
end

function Base.get!(f::Function, d::LazyPersistentDict, k)
    _ensure_loaded!(d)
    @lock d.lock begin
        haskey(d.data, k) && return d.data[k]
        rv = f()
        next = copy(d.data)
        next[k] = rv
        _publish_dict!(d, next)
        rv
    end
end
