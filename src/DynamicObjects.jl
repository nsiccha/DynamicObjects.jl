"""
    DynamicObjects

Define objects with lazily computed properties using [`@dynamicstruct`](@ref).
Scalar and indexed properties share dependency tracking, memory caching, and
optional disk storage.
"""
module DynamicObjects
export @dynamicstruct, @cache_status, @is_cached, @cache_path, @clear_cache!, invalidate!, @persist, @memo!, @fresh, fresh, @fetch!, @dynamic_progress, memoize!, PropertyCall, maybememoize!, maybefresh, maybefetchindex!, maybefetchproperty!, maybeprogress!, noprogress, remake, remount, file_version, fetchindex, fetchindex!, fetchproperty, fetchproperty!, getstatus, PropertyComputationError, unwrap_error, entries, cached_entries, clear_all_caches!, clear_mem_caches!, clear_disk_caches!, mem_cache_entries, prune_mem_caches!, PersistentSet, LazyPersistentDict, KeyTracker, SharedFileTracker, NoKeyTracker, key_tracker, record!, load_keys, Pending, Deferred, DeferredCompute, ComputeAbandoned, BackgroundCache

using OrderedCollections: OrderedDict

export memo_retention_stats
export with_cache_entry

import SHA, Serialization, Mmap, Treebars, ScopedValues, Malt
using FileWatching.Pidfile: mkpidlock

# Project.toml requires Treebars 0.1.8 or later in the 0.1 series. The three
# features checked below first shipped together under version 0.1.1 (`14068fa`).
# Keep these checks for environments loading an older, already resolved Manifest.
#
# Every unmarked property body is wrapped in `Treebars.@progress_scope` (decision `0r44qxt`).
# Treebars has it from `bdf76d5`.
isdefined(Treebars, Symbol("@progress_scope")) || error(
    "DynamicObjects needs Treebars 0.1.1 or later; it uses `Treebars.@progress_scope` (Treebars " *
    "`bdf76d5`). The loaded Treebars, $(pathof(Treebars)), has none: update it.")
# A property read in an `@progress` label is threaded through `__progress__` like any other
# (`_implied_progress_rewrite`). Treebars binds it in labels from `3282255`; no symbol marks
# that, so check that the expansion leaves no bare `__progress__` behind.
let mentions(ex) = ex === :__progress__ || (ex isa Expr && any(mentions, ex.args))
    mentions(macroexpand(Treebars, :(@progress_scope nothing begin @progress "$(__progress__)"; nothing end))) && error(
        "DynamicObjects needs Treebars 0.1.1 or later; it relies on Treebars binding " *
        "`__progress__` in `@progress` labels (Treebars `3282255`). Without it a property read in " *
        "a phase label fails with `UndefVarError: __progress__`. The loaded Treebars, " *
        "$(pathof(Treebars)), leaves it unbound: update it.")
end
# The notes DO writes into progress nodes (`progress_notes`) are written in the language of the
# page that renders them. Treebars has `treebar_notes` from `753f826`.
isdefined(Treebars, :treebar_notes) || error(
    "DynamicObjects needs Treebars 0.1.1 or later; it uses `Treebars.treebar_notes` (Treebars " *
    "`753f826`). The loaded Treebars, $(pathof(Treebars)), has none: update it.")

struct DiskCacheLocks
    lock::ReentrantLock
    locks::Dict{String, ReentrantLock}
end
DiskCacheLocks() = DiskCacheLocks(ReentrantLock(), Dict{String, ReentrantLock}())
get_path_lock!(d::DiskCacheLocks, path::String) = lock(d.lock) do
    get!(() -> ReentrantLock(), d.locks, path)
end

# Ordinary properties promoted by the governed executor share one process-local
# per-path lock registry. Explicit @cached/@mmap properties keep their generated
# per-property registries; this fallback exists so automatic storage does not
# require a declaration-site marker merely to obtain safe write coordination.
const _AUTOMATIC_MATERIALIZATION_DISK_LOCKS = DiskCacheLocks()

# The bytes DO's digests hash: `x` serialized, under the header Julia 1.10 writes.
# A serialized stream opens with an 8-byte header ("JL" after a tag byte, then the
# writer's serialization-format version: 24 on Julia 1.10, 30 on 1.12 and 1.13, 31 on
# 1.14). Everything after it encodes plain data byte-identically on all of these, so
# hashing the header as written moved every digest, and with it every cache directory,
# whenever the Julia minor version changed (snag `canonical-hash-d-dfe422b5`). Pinning
# the version byte to 1.10's keeps every digest a 1.10 process computes and gives later
# Julia versions the same ones. These bytes are only hashed and compared, never
# deserialized. `test/canonical_hash.jl` pins golden digests on every CI Julia, so a
# Julia that changes the body encoding of a covered type fails there.
const _SERIALIZED_VERSION_BYTE = 4
const _DIGEST_SERIALIZATION_VERSION = 0x18
_serialized_bytes(x) = begin
    b = IOBuffer()
    Serialization.serialize(b, x)
    bytes = take!(b)
    bytes[2] == UInt8('J') && bytes[3] == UInt8('L') || error(
        "DynamicObjects: this Julia ($VERSION) writes a serialization header DynamicObjects " *
        "does not know (bytes $(bytes2hex(bytes[1:min(end, 8)]))), so its digests cannot be " *
        "made to match other Julia versions. Report it to DynamicObjects.")
    bytes[_SERIALIZED_VERSION_BYTE] = _DIGEST_SERIALIZATION_VERSION
    bytes
end
persistent_hash(x) = bytes2hex(SHA.sha1(_serialized_bytes(x)))

# --- Disk format extension point (D1) ---
#
# `save` / `load` are the format-agnostic disk-cache (de)serialization seam.
# The `@dynamicstruct` disk-cache read/write path dispatches both on a `Val`
# format token so it never hardcodes `Serialization`. The macro emits the
# token per property via `_disk_format` (default `Val(:serial)`; `Val(:mmap)`
# for `@mmap` properties). Public + overloadable by qualified name — register
# a new format with `DynamicObjects.save(::Val{:myfmt}, …)` /
# `DynamicObjects.load(::Val{:myfmt}, …)`. Not exported (the bare names `save`
# / `load` collide with too many packages).
#
# `load`'s third argument is an eltype hint: a `Type` when the property carried
# a `::T` annotation (type-stable fast path), or `nothing` for the
# self-describing cold path.
save(fmt::Val, path::AbstractString, x) = error("no `save` method for format $fmt")
load(fmt::Val, path::AbstractString) = load(fmt, path, nothing)
load(fmt::Val, path::AbstractString, ::Any) = error("no `load` method for format $fmt")

save(::Val{:serial}, path::AbstractString, x) = Serialization.serialize(path, x)
load(::Val{:serial}, path::AbstractString, ::Any) = Serialization.deserialize(path)

# Serialize to a sibling file, then atomically replace the destination. Julia's
# mv(force=true) first unlinks the destination, which a reader in another worker can see.
_atomic_save(fmt::Val, path::AbstractString, x, guard=nothing) =
    _atomic_write(tmp -> save(fmt, tmp, x), path, guard)

# `write_tmp(tmp)` writes the complete new content to a fresh sibling of `path`;
# only once it returns is that file renamed over `path`, so a writer that throws
# or dies leaves `path` as it was. A bare file name lives in the working
# directory, which `tempname` must be given as ".".
function _atomic_write(write_tmp, path::AbstractString, guard=nothing)
    dir = dirname(path)
    tmp = tempname(isempty(dir) ? "." : dir; cleanup=false)
    published = false
    try
        write_tmp(tmp)
        published = _publish_cache_file(tmp, path, guard)
    finally
        published || rm(tmp; force=true)
    end
end

# Retraction and publication share the latch lock only for the rename.
_publish_cache_file(tmp, path, ::Nothing) = _replace_cache_file(tmp, path)
function _publish_cache_file(tmp, path, guard)
    lock(guard.cache.lock) do
        _publishable(guard) && _replace_cache_file(tmp, path)
    end
end

# Julia's mv can fall back to copying and recursively removing the source.
# Both publication and retirement require a single filesystem rename.
_rename_cache_path(src, dst) = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), src, dst)
function _replace_cache_file(tmp, path)
    err = _rename_cache_path(tmp, path)
    err < 0 && Base.uv_error("renaming the written file to $path", err)
    true
end

# --- `Val{:mmap}` format (D2-v2, D3, layout) ---
#
# Single-file layout `[header][payload]`:
#   magic   :: 4×UInt8  = b"DOMM"
#   version :: UInt8    = _MMAP_VERSION
#   tag     :: UInt8    = index into _MMAP_ELTYPE_TAGS
#   ndims   :: UInt8
#   dims    :: ndims × Int64
#   payload :: raw column-major isbits bytes
# `load` reads the header, then `Mmap.mmap`s the payload READONLY at the header
# offset — Julia page-aligns the mapping internally, so any header size works.
# The mapping is opened from a read-only stream, so the returned bare
# `Array{T,N}` is backed by a PROT_READ region: mutations fault (D3).
const _MMAP_MAGIC = (UInt8('D'), UInt8('O'), UInt8('M'), UInt8('M'))
const _MMAP_VERSION = UInt8(2)
const _MMAP_ALIGN = 16
# Upper bound on the `ndims` byte accepted from a header. Guards a single corrupt
# byte turning into a 255-element `dims` read and a nonsense payload length.
const _MMAP_MAXDIMS = 32
# Stable integer tags (1-based index) for the isbits numeric eltypes the
# self-describing (un-annotated) load path supports. Append-only — never
# reorder, or existing files mis-decode. The annotated path uses the `::T`
# eltype directly and only needs the registry to write a header tag.
const _MMAP_ELTYPE_TAGS = (
    Float64, Float32, Float16,
    Int8, Int16, Int32, Int64, Int128,
    UInt8, UInt16, UInt32, UInt64, UInt128,
    Bool, ComplexF32, ComplexF64,
)
_mmap_tag_of(::Type{T}) where {T} = let i = findfirst(==(T), _MMAP_ELTYPE_TAGS)
    i === nothing && error("@mmap: eltype $T is not in the supported isbits numeric registry $(_MMAP_ELTYPE_TAGS). Annotate with a registered eltype or register a custom `save`/`load` format.")
    UInt8(i)
end
_mmap_eltype_of(tag::UInt8) = let i = Int(tag)
    (1 <= i <= length(_MMAP_ELTYPE_TAGS)) || error("@mmap: unknown eltype tag $i in header (max $(length(_MMAP_ELTYPE_TAGS))). File written by a newer DynamicObjects?")
    _MMAP_ELTYPE_TAGS[i]
end

function _mmap_prepare_array(x::AbstractArray)
    A = x isa Array ? x : Array(x)   # ensure dense column-major isbits payload
    isbitstype(eltype(A)) || error("@mmap: array eltype $(eltype(A)) is not isbits; only isbits arrays can be memory-mapped.")
    ndims(A) <= _MMAP_MAXDIMS || error("@mmap: array ndims $(ndims(A)) exceeds the supported maximum $_MMAP_MAXDIMS.")
    A, _mmap_tag_of(eltype(A))
end

function _mmap_write_array(io::IO, A::Array, tag::UInt8)
    start = position(io)
    write(io, _MMAP_MAGIC...)
    write(io, _MMAP_VERSION)
    write(io, tag)
    write(io, UInt8(ndims(A)))
    for d in size(A); write(io, Int64(d)); end
    position(io) == start + 7 + 8ndims(A) || error("@mmap: incomplete numeric header write.")
    pad = mod(-position(io), _MMAP_ALIGN)
    write(io, zeros(UInt8, pad))
    offset = position(io)
    len = sizeof(A)
    write(io, A) == len || error("@mmap: incomplete numeric payload write (expected $len bytes).")
    position(io) == offset + len || error("@mmap: incomplete numeric payload write.")
    (offset, len)
end

"""
    DynamicObjects.save(Val(:mmap), io::IO, array::AbstractArray)

Write a self-describing DOMM numeric array block at `position(io)` and leave
`io` open at its end. Return the dense array written, without mutating the input.
Supports the same numeric element types as the path overload, including empty
and zero-dimensional arrays. Payload alignment is relative to the whole stream.

Composite mmap formats can record the starting and ending positions of each
block and reuse [`load`](@ref). This overload flushes and checks the block write;
the enclosing format must also validate its complete file after closing its
writer. When implementing `save(Val(:mmap), path, container)`, DO supplies an
unpublished temporary path and atomically publishes it only after `save` returns.
"""
function save(::Val{:mmap}, io::IO, x::AbstractArray)
    A, tag = _mmap_prepare_array(x)
    offset, len = _mmap_write_array(io, A, tag)
    flush(io)
    io isa IOStream && _mmap_check_complete(io, "numeric block", offset, len)
    A
end

function save(::Val{:mmap}, path::AbstractString, x::AbstractArray)
    A, tag = _mmap_prepare_array(x)
    offset, len = open(path, "w") do io
        _mmap_write_array(io, A, tag)
    end
    # `IOStream.write` may return normally after a short write on a full disk
    # (observed on macOS). Validate after `close` has flushed the stream, before
    # `_atomic_save` renames this temp file over the cache entry. On failure,
    # `_atomic_save` removes the temp and leaves no header-only cache poison.
    _mmap_check_written_complete(path, offset, len)
    A
end
# Reached when the property's VALUE is neither an `AbstractArray` nor a type some
# extension has claimed (`DataFrame`, via `DataFramesArrowExt`). Note the gate is
# the runtime value, not the `::T` annotation — `_disk_eltype` only steers `load`.
# The wrap-on-read escape hatch is the one every non-array wrapper wants
# (`TreeData`, `AxisArray`, …): mmap the dense backing array, rebuild the wrapper
# in a plain sibling — the wrapper is views + labels, so it costs nothing.
save(::Val{:mmap}, path::AbstractString, x) = error("""
    @mmap: no `save` method for a property value of type $(typeof(x)).
    Supported payloads: an `AbstractArray` with eltype in $(_MMAP_ELTYPE_TAGS), \
    or a type an extension claims (`DataFrame` — needs `using Arrow, DataFrames`).
    For any other wrapper type, `@mmap` the dense backing array and rebuild the \
    wrapper in a plain sibling property:
        @mmap raw(i)::Matrix{Float64} = <compute>
        wrapped(i) = Wrapper(raw(i), <labels>)
    Or give the type its own format by defining `DynamicObjects.save(::Val{:mmap}, \
    ::AbstractString, ::$(nameof(typeof(x))))` + the matching `load`.""")

# Read + validate the header; return (eltype_tag::UInt8, ndims::Int, dims::Vector{Int}, offset::Int).
function _mmap_read_header(io::IO)
    magic = ntuple(_ -> read(io, UInt8), 4)
    magic == _MMAP_MAGIC || error("@mmap: bad magic $(magic) — not a DynamicObjects mmap file.")
    ver = read(io, UInt8)
    ver == _MMAP_VERSION || error("@mmap: file version $ver ≠ current v$(_MMAP_VERSION) — delete the cached file and re-run.")
    tag = read(io, UInt8)
    nd = Int(read(io, UInt8))
    0 <= nd <= _MMAP_MAXDIMS || error("@mmap: header ndims $nd outside 0:$_MMAP_MAXDIMS — corrupt header.")
    dims = [Int(read(io, Int64)) for _ in 1:nd]
    all(>=(0), dims) || error("@mmap: header dims $dims contain a negative extent — corrupt header.")
    offset = position(io) + mod(-position(io), _MMAP_ALIGN)
    (tag, nd, dims, offset)
end

# Payload byte count named by the header, overflow-checked: a corrupt `dims` must
# not wrap into a small `len` that then passes the truncation check below.
function _mmap_payload_bytes(::Type{ET}, dims::Vector{Int}, path) where {ET}
    n = 1
    for d in dims
        n, ovf = Base.Checked.mul_with_overflow(n, d)
        ovf && error("@mmap: element count overflows for dims $dims in $path — corrupt header.")
    end
    len, ovf = Base.Checked.mul_with_overflow(n, sizeof(ET))
    ovf && error("@mmap: payload size overflows for dims $dims of $ET in $path — corrupt header.")
    len
end

# `Mmap.mmap` maps BEYOND EOF. A file whose header is intact but whose payload is
# short (the disk filled mid-write, an external truncation, a writer that died)
# maps cleanly, and then touching a page past EOF raises SIGBUS — a signal, not an
# exception. The disk-cache `catch`-and-recompute below never runs and the process
# dies. So prove the payload is fully present BEFORE mapping: a short file becomes
# a catchable error that the cache layer heals by `rm` + recompute.
#
# Julia's `Mmap.mmap` happens to reject this too (it tries to grow the file and a
# read-only stream throws), but that is incidental — it depends on the stream's
# permissions, not on the payload actually being there. Check it ourselves.
function _mmap_check_complete(io::IO, path, offset::Int, len::Int)
    fsz = filesize(io)
    need = _mmap_payload_end(offset, len, path)
    fsz >= need && return nothing
    error("@mmap: $path is truncated — need $need bytes (header offset $offset + payload $len) but the file holds $fsz. A partial cache file; it will be deleted and recomputed.")
end

function _mmap_payload_end(offset::Int, len::Int, path)
    need, ovf = Base.Checked.add_with_overflow(offset, len)
    ovf && error("@mmap: payload end overflows in $path — corrupt header.")
    need
end

# Validate a newly-written mmap file after the write stream has been closed.
# This is distinct from `_mmap_check_complete`, which validates a cache hit:
# here `path` is `_atomic_save`'s unique temp file, and throwing prevents the
# subsequent atomic rename from publishing a partial cache entry.
function _mmap_check_written_complete(path, offset::Int, len::Int)
    fsz = filesize(path)
    need = offset + len
    fsz == need && return nothing
    error("@mmap: incomplete write to $path — expected exactly $need bytes (header offset $offset + payload $len) but the file holds $fsz. The temporary file will be discarded; no partial cache entry will be published.")
end

# Annotated fast path: the property's `::T` array type is known → type-stable.
function _mmap_array_type(::Type{A}, tag, nd, path) where {A<:AbstractArray}
    ET, N = eltype(A), ndims(A)
    nd == N || error("@mmap: header ndims $nd ≠ annotated ndims $N for $path.")
    _mmap_eltype_of(tag) === ET || error("@mmap: header eltype $(_mmap_eltype_of(tag)) ≠ annotated eltype $ET for $path.")
    Array{ET,N}
end
_mmap_array_type(::Nothing, tag, nd, path) = Array{_mmap_eltype_of(tag),nd}

function _mmap_load_array(io::IOStream, path, annotation; end_offset::Integer=filesize(io))
    0 <= position(io) <= end_offset <= filesize(io) ||
        throw(ArgumentError("@mmap: invalid numeric block bounds for $path."))
    tag, nd, dims, offset = _mmap_read_header(io)
    A = _mmap_array_type(annotation, tag, nd, path)
    len = _mmap_payload_bytes(eltype(A), dims, path)
    _mmap_check_complete(io, path, offset, len)
    stop = _mmap_payload_end(offset, len, path)
    stop <= end_offset || error("@mmap: numeric block in $path exceeds end_offset $end_offset (needs $stop bytes).")
    result = Mmap.mmap(io, A, Tuple(dims), offset)
    seek(io, stop)
    result
end

"""
    DynamicObjects.load(Val(:mmap), io::IOStream, annotation=nothing; end_offset=filesize(io))

Read a DOMM numeric array block from `position(io)` and memory-map its payload.
`io` must be a read-only file stream. Leave it open at the block's end; the array
remains valid after the caller closes the stream. An optional array type checks
the stored element type and number of dimensions; `nothing` reads them from the
header. Only numeric DOMM blocks are supported by the stream overload.

Set `end_offset` to the exclusive end of an embedded block so a corrupt header
cannot map bytes belonging to the next block. Header dimensions, byte-count
overflow, file truncation and this enclosing boundary are checked before mapping.
"""
function load(::Val{:mmap}, io::IOStream, ::Type{A}; end_offset::Integer=filesize(io)) where {A<:AbstractArray}
    iswritable(io) && throw(ArgumentError("@mmap: load requires a read-only file stream."))
    _mmap_load_array(io, "numeric block", A; end_offset)
end
function load(::Val{:mmap}, io::IOStream, ::Nothing=nothing; end_offset::Integer=filesize(io))
    iswritable(io) && throw(ArgumentError("@mmap: load requires a read-only file stream."))
    _mmap_load_array(io, "numeric block", nothing; end_offset)
end

function load(::Val{:mmap}, path::AbstractString, ::Type{A}) where {A<:AbstractArray}
    io = open(path, "r")
    try
        _mmap_load_array(io, path, A)
    finally
        close(io)   # mapping survives the fd close
    end
end

# Mirror of the `save` fallback above, and the exact wall that message walks you
# into: it says "define `save` … + the matching `load`", and if you define only
# the first half the generic `load(::Val, …, ::Any)` answers with `no `load`
# method for format Val{:mmap}()` — naming neither the type, nor the file, nor
# the remedy. Reached whenever a `@mmap` property's `::T` annotation names a type
# no `load` method claims.
load(::Val{:mmap}, path::AbstractString, ::Type{T}) where {T} = error("""
    @mmap: no `load` method for the annotated type $T (reading $path).
    `$T` is neither an `AbstractArray` nor a type an extension claims. If it should \
    be the latter, load that extension first (`DataFrame` needs `using Arrow, DataFrames`).
    Otherwise define BOTH halves of the format — a `save` without its `load` writes a \
    file nothing can read back:
        DynamicObjects.save(::Val{:mmap}, ::AbstractString, ::$T)
        DynamicObjects.load(::Val{:mmap}, ::AbstractString, ::Type{$T})
    Or drop the annotation and `@mmap` the dense backing array instead.""")

# `@mmap p::T` — reject an annotation `@mmap` cannot honour (D7).
#
# `save` densifies via `Array(x)` and the annotated `load` consumes `T` for its
# `eltype` and `ndims` only, then always returns a bare `Array{ET,N}`. So a
# concrete wrapper annotation (`MyArray{Float64,2}`, a `SubArray` type, …) is a
# promise DO cannot keep: the property is *declared* one type and *delivers*
# another, with nothing warning. That is `dev` §1's silent-swallow class, so
# refuse the declaration instead of quietly rewriting its meaning.
#
# The predicate is exactly "can the value DO returns satisfy the annotation?" —
# `Array{eltype(T),ndims(T)} <: T`. It admits `Matrix{Float64}` (which *is*
# `Array{Float64,2}`) and an abstract supertype like `AbstractMatrix{Float64}`
# (a `Matrix` is one, so nothing is violated), and rejects wrappers.
#
# Only CONCRETE annotations make a promise that can be broken; a non-concrete one
# (`AbstractArray`, `Array{Float64}`) pins no shape. Non-`AbstractArray`
# annotations belong to an extension (`DataFrame`) and are not checked here — an
# unclaimed one still fails loudly at `save`/`load` above.
#
# Emitted by `@dynamicstruct` as a top-level call, so it fires when the struct is
# DEFINED — before any property computes. (Not literally at macro-expansion: the
# annotation is an expression there, and the type it names may not exist yet.)
_check_mmap_annotation(type::Symbol, name::Symbol, ::Type{T}) where {T} = begin
    (T <: AbstractArray && isconcretetype(T)) || return nothing
    ET, N = eltype(T), ndims(T)
    Array{ET,N} <: T && return nothing
    error("""
        @mmap $type.$name::$T — `@mmap` cannot deliver this type.
        A memory-mapped property always loads back as a bare `Array{$ET,$N}`: `save`
        densifies the value via `Array(x)`, and the annotation supplies only eltype
        and ndims. Declaring `::$T` would be silently violated on every read.
        Annotate the dense array, and rebuild the wrapper in a plain sibling:
            @mmap raw::Array{$ET,$N} = <compute>
            $name = $(nameof(T))(raw, <labels>)""")
end
# A non-`AbstractArray` annotation, or anything that is not a type at all.
_check_mmap_annotation(::Symbol, ::Symbol, ::Any) = nothing

# Self-describing cold path for DO's own `DOMM` container: no annotation →
# eltype + ndims come from the header (type-unstable return, accepted per
# D2-v2).
function _mmap_load_domm(path::AbstractString)
    io = open(path, "r")
    try
        _mmap_load_array(io, path, nothing)
    finally
        close(io)
    end
end

# --- `@mmap` container registry (annotation-optional loads) ---
#
# With a `::T` annotation the load routes on the type. Without one the third
# argument is `nothing` and the FILE has to say what it holds: DO's own `DOMM`
# array container, or a foreign one an extension owns (`ARROW1`, for the
# `DataFrame` path in `DataFramesArrowExt`). So the un-annotated load sniffs the
# leading magic bytes and routes on them — which is what makes `@mmap df = …`
# work without `::DataFrame`.
#
# The registry holds only the FOREIGN containers. `DOMM` is built in and is also
# the fallback, so a file nothing claims still hits `_mmap_read_header`'s
# bad-magic error, which the disk cache heals by `rm` + recompute.
#
# Extensions register from their `__init__` — a `push!` at module top level runs
# during precompilation and would not survive into the loading process:
#
#     DynamicObjects.register_mmap_container!(collect(UInt8, b"ARROW1"),
#         path -> DynamicObjects.load(Val(:mmap), path, DataFrame))
#
# Registration is idempotent per magic (re-registering replaces the loader), so
# a re-run `__init__` cannot grow the table.
const _MMAP_CONTAINERS = Vector{Tuple{Vector{UInt8},Any}}()

_has_prefix(head::AbstractVector{UInt8}, magic) =
    length(head) >= length(magic) && all(i -> head[i] === UInt8(magic[i]), eachindex(magic))

function register_mmap_container!(magic::AbstractVector{UInt8}, loader)
    m = collect(UInt8, magic)
    isempty(m) && error("register_mmap_container!: magic must be non-empty.")
    _has_prefix(m, _MMAP_MAGIC) &&
        error("register_mmap_container!: magic $m starts with DynamicObjects' own DOMM magic — a container that shadows the built-in array format can never be reached.")
    i = findfirst(e -> first(e) == m, _MMAP_CONTAINERS)
    isnothing(i) ? push!(_MMAP_CONTAINERS, (m, loader)) : (_MMAP_CONTAINERS[i] = (m, loader))
    nothing
end

# Leading bytes needed to tell the containers apart.
_mmap_sniff_length() =
    max(length(_MMAP_MAGIC), maximum(length(first(e)) for e in _MMAP_CONTAINERS; init=0))

function load(::Val{:mmap}, path::AbstractString, ::Nothing)
    head = open(io -> read(io, _mmap_sniff_length()), path, "r")
    if !_has_prefix(head, _MMAP_MAGIC)
        for (magic, loader) in _MMAP_CONTAINERS
            _has_prefix(head, magic) && return loader(path)
        end
    end
    _mmap_load_domm(path)
end

# Per-property disk-format / eltype-hint slots. `@dynamicstruct` emits an
# override for each `@mmap` property; everything else uses these defaults.
_disk_format(o, ::Val) = Val(:serial)
_disk_eltype(o, ::Val) = nothing

# Automatic mmap needs a format that reloads the value's exact type. DO's own
# format does for a plain `Array` of a supported eltype. Any other type
# qualifies by defining its own path-level `save(::Val{:mmap}, ::AbstractString,
# ::T)` (TreeArrays' `TreeData`, the DataFrames extension's `DataFrame`), so a
# format package needs no second declaration. DO's generic `AbstractArray`
# writer does not count: it densifies via `Array(x)` and reloads a bare
# `Array{ET,N}`, so promoting a wrapper or lazy view (`SubArray`, a pooled view
# over other arrays) would silently hand the caller a different type — the same
# broken promise `_check_mmap_annotation` refuses for an explicit `@mmap`. The
# untyped fallback refuses outright. The round-trip type check on write backs
# all of this up; anything ineligible serializes, which keeps its type.
_automatic_mmap_eligible(value) = _has_own_mmap_save(typeof(value))
_automatic_mmap_eligible(value::Array) =
    isbitstype(eltype(value)) && eltype(value) in _MMAP_ELTYPE_TAGS

# A format may discover an unsupported value only while encoding it. Return
# false with nothing published to use serialization. Write errors must throw.
_try_save_automatic_mmap(path, value) = _atomic_save(Val(:mmap), path, value)

function _has_own_mmap_save(::Type{T}) where {T}
    method = try
        which(save, Tuple{Val{:mmap},String,T})
    catch
        return false   # no unique method (ambiguity): no usable format
    end
    method.sig != Tuple{typeof(save),Val{:mmap},AbstractString,AbstractArray} &&
        method.sig != Tuple{typeof(save),Val{:mmap},AbstractString,Any}
end

iscached(o, ::Val) = false
cache_version(o, ::Val) = nothing
compute_property(o, ::Val{:__hash_fields__}) =
    _with_identity_inputs(o, ntuple(Base.Fix1(getfield, o), fieldcount(typeof(o))-1))
compute_property(o, ::Val{:__hash__}) = canonical_hash((typeof(o), o.__hash_fields__))

# An object's default identity covers what it was constructed from: its fixed
# fields AND the constructor keywords its properties read — the `__parent__` an
# `@include` or inline child is mounted under, and overrides of computed
# defaults (snag `include-child-em-c6b53d27`, decision `0e4o8w2`). Before, only
# fixed fields counted, so an `@include`d child reading its parent, or two
# objects differing only in an override, shared one disk cache and served each
# other's entries. `@dynamicstruct` emits the per-type names (sorted): the
# non-indexed properties some body reads (every one when a body hands `__self__`
# to other code), plus `__parent__` when read — never a fixed field, `@state`,
# `@versioned` or another `__…__` name. A type that declares `__hash_fields__`
# or `__hash__` emits none: its override is its identity.
_identity_input_names(::Type) = ()
# The supplied inputs, as a `NamedTuple` in emitted (sorted) order; a `nothing`
# parent is no parent. A remount view shares its retained object's identity, so
# identity reads that object's seed, never the view's rebound context.
function _identity_inputs(o)
    names = _identity_input_names(typeof(o))
    isempty(names) && return (;)
    seed = _identity_seed(getfield(o, :cache))
    picked = Pair{Symbol,Any}[]
    for name in names
        haskey(seed, name) || continue
        value = seed[name]
        name === :__parent__ && value === nothing && continue
        push!(picked, name => value)
    end
    (; picked...)
end
_identity_seed(pc) = _identity_seed(pc.cache, pc.seed)
_identity_seed(_, seed) = seed
# Objects built without inputs keep the exact tuple they always had, so their
# disk keys do not move.
_with_identity_inputs(o, fields::Tuple) = let inputs = _identity_inputs(o)
    isempty(inputs) ? fields : (fields..., inputs)
end
# Replacement keeps unaffected values byte-identical. Dict/Set iteration order is
# not content: a serialization roundtrip can reorder them. Their tokens retain
# the original container type and sort on serialized keys, never on Base.hash.
# The per-walk identity table preserves aliases and terminates container cycles;
# all placeholders and sorting buffers belong to the walk, never to the input.
struct _HashDict{T}
    entries::Vector{Pair{Any,Any}}
end
struct _HashSet{T}
    elements::Vector{Any}
end
struct _HashArray{T,N}
    elements::Array{Any,N}
end
struct _HashPair{T}
    first::Any
    second::Any
end

_hash_replace(x) = x
_hash_replace(x::Union{Tuple,NamedTuple,Pair,Array,Dict,Set}) = _hash_replace(x, IdDict())
# Per-type one-argument methods are emitted by @dynamicstruct and supplied by the
# DataFrames extension. Walk their replacements too (e.g. a Dict-valued column).
function _hash_replace(x, seen)
    y = _hash_replace(x)
    y === x ? x : _hash_replace(y, seen)
end
_hash_replace(x::Tuple, seen) = map(v -> _hash_replace(v, seen), x)
_hash_replace(x::NamedTuple, seen) = map(v -> _hash_replace(v, seen), x)
function _hash_replace(x::Pair, seen)
    a, b = _hash_replace(x.first, seen), _hash_replace(x.second, seen)
    a === x.first && b === x.second ? x : _HashPair{typeof(x)}(a, b)
end
function _hash_replace(x::Array{T,N}, seen) where {T,N}
    (isbitstype(T) || T <: Union{AbstractString,Symbol,Type}) && return x
    haskey(seen, x) && return seen[x]
    elements = Array{Any,N}(undef, size(x))
    token = _HashArray{typeof(x),N}(elements)
    seen[x] = token
    changed = false
    for i in eachindex(x)
        isassigned(x, i) || continue
        elements[i] = _hash_replace(x[i], seen)
        changed |= elements[i] !== x[i]
    end
    seen[x] = changed ? token : x
end

# Serialize each sort key once. Equal canonical keys are possible (two distinct
# DO instances can have one __hash__); break just those ties by the value bytes.
# Sorting every entire key/value pair would repeatedly serialize large values.
function _sort_hash_entries!(entries)
    keys = map(p -> _serialized_bytes(p.first), entries)
    order = sortperm(keys)
    entries[:] = entries[order]
    keys = keys[order]
    i = 1
    while i <= length(entries)
        j = i
        while j < length(entries) && keys[j + 1] == keys[i]
            j += 1
        end
        if j > i
            values = [_serialized_bytes(entries[k].second) for k in i:j]
            entries[i:j] = entries[i:j][sortperm(values)]
        end
        i = j + 1
    end
    entries
end
function _hash_replace(x::Dict, seen)
    haskey(seen, x) && return seen[x]
    entries = Vector{Pair{Any,Any}}(undef, length(x))
    token = _HashDict{typeof(x)}(entries)
    seen[x] = token
    for (i, (k, v)) in enumerate(x)
        entries[i] = _hash_replace(k, seen) => _hash_replace(v, seen)
    end
    _sort_hash_entries!(entries)
    token
end
function _hash_replace(x::Set, seen)
    haskey(seen, x) && return seen[x]
    elements = Vector{Any}(undef, length(x))
    token = _HashSet{typeof(x)}(elements)
    seen[x] = token
    for (i, v) in enumerate(x)
        elements[i] = _hash_replace(v, seen)
    end
    keys = map(_serialized_bytes, elements)
    elements[:] = elements[sortperm(keys)]
    token
end

"""
    DynamicObjects.canonical_hash(x)::String

The content digest DynamicObjects uses for cache identity: a SHA-1 hex string of `x`,
serialized after supported nested `@dynamicstruct` values are replaced by their own
`__hash__` (and, with DataFrames and Arrow loaded, every `DataFrame` by its column names
and columns). It names an object's cache directory and keys its disk-cache entries, so
equal content gives the same digest in every process, however much an object has memoized.

Every default `__hash__` is `canonical_hash((typeof(o), o.__hash_fields__))`, and the
default `__hash_fields__` is what the object was constructed from: its fixed fields, plus
(as a trailing `NamedTuple`) the constructor keywords its properties read — the
`__parent__` it is mounted under and overrides of computed defaults. To choose what an
object's identity covers, override `__hash_fields__`; to also mix in constants such
as a cache-format version, override `__hash__` through `canonical_hash`:

```julia
@dynamicstruct struct Draws
    stan_code
    draws
    stripped_code = replace(stan_code, r"\\s+" => "")
    __hash__ = DynamicObjects.canonical_hash((typeof(__self__), REPLAY_VERSION, (stripped_code, draws)))
end
```

Replacement recurses through `Tuple`, `NamedTuple`, `Pair`, dense `Array`, `Dict` and `Set`.
Dict entries and Set elements are order-independent; their concrete types and scalar
value types remain part of identity. Other containers, array wrappers and arbitrary
structs are serialized as written; sparse or lazy arrays are never densified here.
Repeated references are retained, so alias structure can affect a digest. Order-independent
hashing of cyclic container graphs is not promised.

A digest is the same on every Julia version from 1.10 on: on 1.10 it is the digest
DynamicObjects computed before it made this promise, and later Julia versions compute that
same digest (see `CHANGELOG.md`). This holds for strings, numbers, symbols, chars, `nothing`, `missing`, arrays,
ranges, tuples, named tuples, pairs, Dicts, Sets, types, structs defined in packages,
`@dynamicstruct` objects and DataFrames, and for containers of these. Two kinds of value
are excluded: anonymous functions and closures, whose serialized form holds their code,
and a Dict or Set inside a value that is serialized as written (an arbitrary struct, an
array wrapper), because its iteration order changed in Julia 1.13.

Since 0.5.9, identities containing Dicts/Sets or newly replaced nested values change once:
their old disk entries miss and remain on disk until explicitly cleared. Plain scalar
and numeric array values keep their existing digests. This also lets a worker reconstruct
a Dict-bearing object and publish at the same cache path its requester reads.
"""
canonical_hash(x) = persistent_hash(_hash_replace(x, IdDict()))

# ── @versioned: identity/version split of the disk-cache path ───────────────
# A `@versioned name::T` fixed field is the *version dimension*: excluded from
# the object's cache IDENTITY and instead selecting a per-version subdir, so a
# versioned object caches under `base/<identity>/<version>/…`. All versions of
# one logical object share the identity dir (this is what lets "hold only the
# most recent" prune stale siblings); a fresh version cache-misses cleanly.
# Non-versioned types keep the byte-identical `base/<__hash__>/` layout via the
# fast path below. The per-type `has_versioned_fields` / `_identity_hash_fields`
# / `_identity_hash` / `_version_hash_fields` overrides are emitted by
# @dynamicstruct ONLY when a `@versioned` field is declared, so every existing
# struct is unaffected. A versioned type that declares `__hash__` or
# `__hash_fields__` gets `_identity_hash(o) = o.__hash__`: its override chooses
# what identity covers, as for every type (snag `cache-a-versione-5429048f`).
has_versioned_fields(::Type) = false
_identity_hash_fields(o) = o.__hash_fields__   # non-versioned: identity = all fixed fields
# A `__hash__` or `__hash_fields__` passed to the constructor overrides identity as a
# declared one does, on every shape of type: that is how a consumer reads an entry stored
# under an earlier key (snag `constructor-hash-d738b3b5`). Without this, a versioned type
# with no declaration read the keyword back from `o.__hash__` but cached under the fields,
# so such an object read, wrote and cleared the entries of its current identity.
function _identity_overridden(o)
    seed = _identity_seed(getfield(o, :cache))
    haskey(seed, :__hash__) || haskey(seed, :__hash_fields__)
end
_identity_hash(o) = _identity_overridden(o) ? o.__hash__ : canonical_hash((typeof(o), _identity_hash_fields(o)))
_version_hash_fields(o) = ()                   # non-versioned: no version segment
compute_property(o, ::Val{:__identity_hash__}) = _identity_hash(o)
compute_property(o, ::Val{:__version_tag__}) = begin
    vhf = _version_hash_fields(o)
    isempty(vhf) ? "" : canonical_hash(vhf)
end
compute_property(o, ::Val{:__cache_base__}) = "cache"
compute_property(o, ::Val{:__cache_path__}) =
    has_versioned_fields(typeof(o)) ?
        joinpath(o.__cache_base__, o.__identity_hash__, o.__version_tag__) :
        joinpath(o.__cache_base__, o.__hash__)

include("version_retention.jl")

"""
    file_version(path; by=:mtime) -> String

Probe a file's current state, for use as a `@versioned` field's value. This is
the "DO derives the version" half of the file-backed pattern: compute it AT THE
CALL SITE (no per-access I/O) and pass it to the constructor / `remake` at the
mutation boundary. `by` trades cost against precision:

- `:mtime` — modification time (one `stat`, cheapest; coarse: misses a
  content-preserving rewrite, and a `git checkout` bumps mtimes).
- `:hash`  — a stable hash of the file bytes (reads the whole file; exact).
- `:git`   — the file's git blob id (`git hash-object`; exact, cheap for tracked
  files), falling back to `:hash` if git is unavailable.

Returns `""` for a missing file, so a not-yet-created file has a stable version.
"""
function file_version(path; by::Symbol = :mtime)
    isfile(path) || return ""
    if by === :mtime
        string(mtime(path))
    elseif by === :hash
        persistent_hash(read(path))
    elseif by === :git
        try
            strip(read(`git hash-object $path`, String))
        catch
            persistent_hash(read(path))
        end
    else
        error("file_version: unknown probe `by=$by` — use :mtime, :hash, or :git.")
    end
end
# Progress tracking defaults IN (2026-07-09, decision 2f84ap): every DO that
# doesn't declare `__status__` gets its own `:state` root, so `htmx_render`
# never meets a `nothing` tree and no app has to remember the boilerplate.
#
# `description=""` is Treebars' sentinel for a *structural* node, NOT a
# missing one: `_is_bare_wrapper` (empty description + empty message + no
# counter) with no explicit `displayed=` makes `_renders_self` false, so the
# root emits nothing and its children hoist a level. `description=nothing`
# is NOT an option — `StateProgress.description::String`, so it throws.
# The type name was considered and rejected: it always renders a row, and
# "PKPDDraws" means nothing to the humans reading the progress tree.
#
# Like every `x = y` in a struct body, this is an OVERRIDEABLE DEFAULT: a
# constructor kwarg seeds the PropertyCache and wins. So `MyApp()` gets a root,
# `MyApp(; __status__ = nothing)` gets none, and `@include kid = Child()` hands
# the child the parent's substatus — an override, not a violation of whatever
# `Child` declares. Silence a subtree at the point of use, e.g.
# `@include kid = Child(; __status__ = nothing)`; a bare `__status__ = nothing`
# in a struct body is that struct's *standalone* default.
compute_property(o, ::Val{:__status__}) = Treebars.initialize_progress!(:state; description="")
compute_property(o, ::Val{:__strict__}) = true
compute_property(o, ::Val{:__substatus__}, name, args::Vararg{Any,N}; kwargs...) where {N} =
    _default_substatus(o.__status__, o, name, args...; kwargs...)
_default_substatus(status, o, name, args::Vararg{Any,N}; kwargs...) where {N} = nothing

# ── Magic-property deprecations (2026-07-07, decision 2canrl) ──────────────
# The data-side auto-properties were renamed to the dunder namespace and
# __cache_type__ was removed (single threadsafe cache). ONE registry drives
# BOTH the runtime access-shim (generated just below) AND the parse-time
# declaration error (in `dynamicstruct`), so the two can't drift. Remove the
# whole block once every consumer has migrated off the old names.
const _RENAMED_MAGIC = (;
    hash        = :__hash__,
    hash_fields = :__hash_fields__,
    cache_base  = :__cache_base__,
    cache_path  = :__cache_path__,
)
const _REMOVED_MAGIC = (;
    __cache_type__ = "the cache is always threadsafe (`ThreadsafeDict`) now — drop it",
)
for (old, new) in pairs(_RENAMED_MAGIC)
    msg = "`$old` was renamed to `$new` (2026-07-07, decision 2canrl); use `$new`."
    @eval compute_property(o, ::Val{$(QuoteNode(old))}) = error($msg)
end
for (old, why) in pairs(_REMOVED_MAGIC)
    msg = "`$old` was removed (2026-07-07, decision 2canrl); $why."
    @eval compute_property(o, ::Val{$(QuoteNode(old))}) = error($msg)
end

# ── Magic properties resolvable as BARE references inside a body ───────────
# So a property body may write `__hash__` (not `__self__.__hash__`) and have it
# resolved like a sibling property. The injected data-side auto-properties are
# otherwise absent from a struct's `prop_names`, so `walk_rhs` would leave a
# bare `__hash__` as a free variable. An external struct mounted with
# `@include` receives its parent as a constructor keyword without declaring it,
# so a bare `__parent__` (e.g. `__hash_fields__ = (__parent__,)`) was an
# `UndefVarError` (snag `include-child-em-c6b53d27`); inline children declare
# it anyway. NOT here: `__status__`/`__substatus__` (`__status__` is threaded
# as a kwarg-local and must STAY the local, never `__self__.__status__`;
# `__substatus__` is an indexed call, not a value).
const _BAREREF_MAGIC = Set{Symbol}([
    :__hash__, :__hash_fields__, :__cache_base__, :__cache_path__, :__strict__,
    :__parent__,
])

# Substatus lifecycle hooks — the generic methods are no-ops so DO stays
# correct with progress disabled (`__status__===nothing`); the
# `::Treebars.ProgressNode` specializations below forward to Treebars'
# lifecycle. Called from ThreadsafeDict's spawn wrapper around `f(s)` to give
# the substatus the `with_progress` init/run/finalize symmetry it otherwise
# lacks.
_finalize_substatus!(s) = nothing
_finalize_substatus!(::Nothing) = nothing
_fail_substatus!(s, e) = nothing
_fail_substatus!(::Nothing, e) = nothing
# Start a substatus created pending (`__pending__=true`) when its computation begins.
_start_substatus!(s) = nothing
# Running message of a substatus (a queued computation's "queued · #k").
_note_substatus!(s, text) = nothing

# Disk-load reporting hook — the generic method is a no-op; the
# `::Treebars.ProgressNode` specialization below sets the substatus message to
# "from disk: <size>". Called from `_computeproperty` just before
# `Serialization.deserialize` when the cache is `:ready` so the user sees
# something flash up for big-file loads instead of a silent stall.
_report_disk_load!(s, cache_path, size_bytes) = nothing
_report_disk_load!(::Nothing, _, _) = nothing

# ── Treebars-backed progress (folded from the former weak-dep TreebarsExt;
# Treebars is now a hard dep, decision w0rn26 → A). These methods light up the
# progress tree whenever a real `Treebars.ProgressNode` is threaded; with
# `__status__===nothing` the generic no-op methods above run instead. ──

# Docstring section separators (snag property-progres-3d8a7460, user-resolved
# 2026-09-23): a line of 3+ dashes splits summary from details, a line of 3+
# equals splits the progress part from the OpenAPI part. Surrounding whitespace
# is tolerated (source-indented docstrings, CRLF). The 3+ runs are deliberate:
# any long run works, so there is no magic dash count to remember — the
# resolving comment's `--------------` / `=================` are instances.
# Julia `?` help rendering of these lines is explicitly not a concern (same
# resolution); every structured consumer splits first, so the delimiters never
# reach a renderer.
const _SUMMARY_SEP = r"^\s*-{3,}\s*$"
const _OPENAPI_SEP = r"^\s*={3,}\s*$"

# Split a docstring into its (summary, details, openapi) sections. The FIRST
# `===` line ends the progress part (everything below feeds OpenAPI/schema
# only, never progress); the FIRST `---` line *within the progress part* ends
# the summary (everything between feeds the expanded progress details, once
# Treebars renders them). `---` below `===` is OpenAPI content, not a summary
# split. `explicit_summary` reports whether a `---` split fired — the label
# policy below needs it. All parts are stripped; absent parts are `""`.
function _docstring_sections(doc::AbstractString)
    lines = split(doc, '\n')
    api_at = findfirst(l -> occursin(_OPENAPI_SEP, l), lines)
    progress_lines = api_at === nothing ? lines : lines[1:api_at-1]
    openapi_lines = api_at === nothing ? similar(lines, 0) : lines[api_at+1:end]
    sum_at = findfirst(l -> occursin(_SUMMARY_SEP, l), progress_lines)
    summary_lines = sum_at === nothing ? progress_lines : progress_lines[1:sum_at-1]
    details_lines = sum_at === nothing ? similar(lines, 0) : progress_lines[sum_at+1:end]
    (;
        summary=strip(join(summary_lines, "\n")),
        details=strip(join(details_lines, "\n")),
        openapi=strip(join(openapi_lines, "\n")),
        explicit_summary=sum_at !== nothing,
    )
end

# Docstring summary core — the progress label for a docstring. An EXPLICIT
# summary (author delimited with `---`) is used verbatim: the author drew the
# line, so there is no further magic. Without one, the minimal magic the
# resolution accepted: the progress part's first non-blank line (which keeps
# every existing separator-less docstring rendering sanely). Single-line labels
# shed a leading ATX `#` sigil (heading-led docstrings); multi-line explicit
# summaries pass verbatim. Returns `nothing` when no usable line exists.
#
# This DIVERGES from HTMXObjects' same-named pair (HTMXObjects fa92501) by
# direction of the resolution: the poller header / semantic title / OpenAPI
# summary stay first-line until the HTMXO OpenAPI half of this contract lands,
# at which point the `===` part feeds OpenAPI description and `# Arguments`
# parsing there.
function _docstring_first_line(doc::AbstractString)
    for line in split(doc, '\n')
        stripped = strip(line)
        isempty(stripped) || return stripped
    end
    nothing
end

function _docstring_summary(description)
    description isa AbstractString || return nothing
    sec = _docstring_sections(description)
    text = sec.explicit_summary ? sec.summary : _docstring_first_line(sec.summary)
    text === nothing && return nothing
    isempty(text) && return nothing
    value = occursin('\n', text) ? text : strip(replace(text, r"^#{1,6}\s+" => ""))
    isempty(value) ? nothing : value
end

# Description of a property's substatus node: the property's docstring SUMMARY —
# the docstring is the opt-in signal for "label this in the progress tree", but
# the node shows only the summary section (snag property-progres-3d8a7460). An
# explicit `---`-delimited summary is used verbatim; without one the progress
# part's first line is the label. Everything below `===` is OpenAPI/API
# reference for schema readers, never progress. An undocumented property gets
# an empty string, which makes the Treebars node a bare wrapper the renderer
# inlines (children hoist up; no empty level). This is the
# `displayed = !isnothing(doc)` rule: undocumented properties add no labelled
# noise to the tree, documented ones do — concisely.
#
# The node's own settings are `__transient__` and `__pending__`. Every other keyword is the
# property's, whatever its name, so a setting needs a name with two underscores at both ends.
#
# `__transient__=true`, the default, detaches the node from its parent when it finishes. A
# `__substatus__` that passes `false` keeps finished nodes in the tree.
#
# `__pending__=true` creates the node pending (`·`, no clock), for a
# node made before its computation runs — DO's compute paths pass it and start the node
# (`_start_substatus!`) when the body begins, so a computation waiting for an executor or a
# job-queue slot does not look like running work. The default creates a running node.
function _default_substatus(status::Treebars.ProgressNode, o, name, args::Vararg{Any,N}; __transient__::Bool=true, __pending__=false, kwargs...) where {N}
    # Gate the label PER CALL SIGNATURE: `_is_property_documented` dispatches on
    # `args...` (one method emitted per declaration — `true` if documented,
    # `false` if not), so a property with multiple signatures resolves its OWN
    # doc-presence here — unlike the old `property_doc(metafirst(T, name))`, which
    # keyed on type+name only and always reflected the first declaration. The
    # matching `_property_description` override is likewise per-signature, so the
    # rendered label text derives from the right signature's docstring. (Structs
    # expanded by an older DO carry no overrides and hit the
    # `_is_property_documented` default, which reproduces that historic first-sig
    # gate — no regression; the per-sig fix rolls in as each struct is re-expanded.)
    #
    # Summarize AFTER `_property_description` evaluates: interpolated docstrings
    # (`$kwarg` against call-site values) can inject newlines, and the summary
    # must truncate those too. The full text stays on `_property_description`
    # for reflection (`property_doc`, descriptors, schema/OpenAPI). A docstring
    # with no usable line summaries to `nothing` → `""`, so the node inlines
    # exactly like an undocumented property's. A non-string override result
    # (exotic custom `_property_description` methods) passes through untouched,
    # preserving today's behavior for those.
    desc = if _is_property_documented(o, Val(name), args...; kwargs...)
        full = _property_description(o, Val(name), args...; kwargs...)
        full isa AbstractString ? something(_docstring_summary(full), "") : something(full, "")
    else
        ""
    end
    _substatus_node(status, desc, __transient__, __pending__)
end
# On its own because the node's type does not depend on the description's, which is often
# not inferred: `precompile_indexed_property!` infers the node from here.
_substatus_node(status, description, transient, pending) =
    pending ? Treebars.prepare_progress!(status; description, transient) :
              Treebars.initialize_progress!(status; description, transient)

# Lifecycle hooks — give DO's ThreadsafeDict-spawned substatuses the with_progress
# init/run/finalize symmetry. Success path calls finalize (which detaches transient
# nodes from the tree); failure path calls fail (which leaves failed nodes pinned
# so they stay visible until retry_failed clears them).
_finalize_substatus!(s::Treebars.ProgressNode) = Treebars.finalize_progress!(s)
_fail_substatus!(s::Treebars.ProgressNode, e) = Treebars.fail_progress!(s, e)
_note_substatus!(s::Treebars.ProgressNode, text) = Treebars.update_progress!(s, text)
_start_substatus!(s::Treebars.ProgressNode) = (Treebars.start_progress!(s); nothing)
_parent_node(_) = nothing
_parent_node(s::Treebars.ProgressNode) = s.parent
# A failed node stays in its tree until the computation is tried again there: the retry's
# node `s` takes its place, so one key never holds more than one.
_replace_failed!(_, s) = nothing
_replace_failed!(previous::Treebars.ProgressNode, s::Treebars.ProgressNode) = begin
    parent = s.parent
    parent !== nothing && previous !== s && previous.parent === parent && Treebars.is_failed(previous) &&
        pop!(parent.children, previous, nothing)
    nothing
end

"""
    DynamicObjects.progress_notes

The words DynamicObjects writes into progress nodes, in English and German: `from_disk`, the
running message of an explicit `@cached`/`@mmap` value read back from disk; `cached`, the note on a
documented property's node when a reader finds its value already in memory; and, for a
computation sent to the job queue's worker process (`configure_queue!(; workers=1)`), the two
phases it waits on before the worker runs it: `starting_worker` while the worker process starts,
and `loading_packages` while the worker loads the packages the computation needs (`{packages}`,
their names). A node is shared
by every viewer, and a computation often runs on a background task, so DynamicObjects writes a
`Treebars.TreebarNote` and each page renders it in its own language (`__lang__`, see Treebars'
`treebar_texts`). An app rewords them by passing this table to `Treebars.treebar_texts`, e.g.
`treebar_texts(:de, DynamicObjects.progress_notes => (from_disk = "von der Festplatte ({size})",))`.
"""
const progress_notes = Treebars.treebar_notes(
    en = (from_disk = "from disk: {size}", cached = "(cached)",
          starting_worker = "Starting the worker process",
          loading_packages = "Loading packages: {packages}"),
    de = (from_disk = "aus dem Zwischenspeicher ({size})", cached = "(zwischengespeichert)",
          starting_worker = "Rechenprozess wird gestartet",
          loading_packages = "Pakete werden geladen: {packages}"))

# Disk-load reporting — set the substatus message to "from disk: <size>" so
# big-file loads show up in the tree instead of stalling silently. Description
# stays as the property label; message is the running annotation Treebars
# renders alongside.
_report_disk_load!(s::Treebars.ProgressNode, cache_path, size_bytes) =
    Treebars.update_progress!(s, progress_notes(:from_disk; size = Treebars.ByteSize(size_bytes)))

"""
    PropertyCache{D}(cache)

Per-instance cache for `@dynamicstruct` properties. The generated constructor uses
a `ThreadsafeDict` to store bare property values and indexed property wrappers
by name. Each wrapper has a separate cache keyed by the call arguments.
`seed` holds the keyword arguments used to create the instance or [`remount`](@ref)
view. [`clear_mem_caches!`](@ref) drops the memoized values and restores these
inputs, preserving `__parent__`, index parameters, property overrides and
request context.
"""
struct PropertyCache{D<:AbstractDict{Symbol,Any}}
    cache::D
    seed::NamedTuple
    PropertyCache(D, c::NamedTuple) = new{D{Symbol,Any}}(D{Symbol,Any}(pairs(c)), c)
    PropertyCache(c::D) where {D<:AbstractDict{Symbol,Any}} = new{D}(c, (;))
    PropertyCache(c::D, seed::NamedTuple) where {D<:AbstractDict{Symbol,Any}} = new{D}(c, seed)
end


# Bare-prop path: forwards `substatus` so the inner `ThreadsafeDict.get!`
# creates a Treebars node + lifecycle just like it does for IPs. Closure
# takes `s` (the substatus the spawn wrapper passes) so the body can
# attach work to it. PropertyCache caches only the one-shot per-name
# IP-wrapper / first-compute result (no kwargs in the cache key);
# kwargs-keyed caching is the IP wrapper's job (`memoize!`).
Base.get!(f::Function, c::PropertyCache, key; substatus=nothing, link=nothing, kwargs...) =
    get!(f, c.cache, key; substatus, link)
Base.setindex!(c::PropertyCache, args...) = setindex!(c.cache, args...)
Base.show(io::IO, pc::PropertyCache) =
    print(io, "PropertyCache(", length(pc.cache), " properties)")

struct IndexableProperty{N,O,D<:AbstractDict}
    o::O
    cache::D
    IndexableProperty(N,o,cache=Dict()) = new{N,typeof(o),typeof(cache)}(o, cache)
end
name(::IndexableProperty{N}) where {N} = N
Base.show(io::IO, ip::IndexableProperty{N}) where {N} = print(io, "IndexableProperty :", N, " (", ip.cache, ")")

"""
    PropertyCall(args...; kwargs...)

The arguments of one indexed-property call, kept apart from the options of the function
that reads it.

`object.report(; retry_failed=true)` passes every keyword to the property `report`.
[`memoize!`](@ref), [`fetchindex`](@ref), [`fetchindex!`](@ref) and
`DynamicObjects.execute_materialization` have options of their own (`fetch`, `retry_failed`,
`force`), and with loose arguments they take a keyword of that name for themselves. Pass a
`PropertyCall` in place of the arguments when the property has such a keyword, or when the
keywords come from elsewhere and could have any name:

```julia
call = PropertyCall(; retry_failed=true)         # the property's own arguments
fetchindex(f, object.report, call; retry_failed=false)   # the options of the read
getstatus(object.report, call)
invalidate!(object.report, call)
```

[`fresh`](@ref), [`getstatus`](@ref), [`invalidate!`](@ref) and [`DynamicObjects.clear_cache!`](@ref)
also accept the same call. It addresses the entry that
`object.report(args...; kwargs...)` does. All of the property's keywords belong inside the
`PropertyCall`: one next to it that is not an option throws an `ArgumentError`.

An ordinary call `object.report(call)` passes the `PropertyCall` itself as an argument.
Clear that entry with `@clear_cache! object.report(call)` or
`invalidate!(object.report, PropertyCall(call))`.
"""
struct PropertyCall{A<:Tuple,K<:NamedTuple}
    args::A
    kwargs::K
    PropertyCall{A,K}(args::A, kwargs::K) where {A<:Tuple,K<:NamedTuple} = new{A,K}(args, kwargs)
end
PropertyCall(args::Vararg{Any,N}; kwargs...) where {N} = _property_call_of(args, (; kwargs...))
_property_call_of(args::A, kwargs::K) where {A<:Tuple,K<:NamedTuple} = PropertyCall{A,K}(args, kwargs)
function Base.show(io::IO, call::PropertyCall)
    print(io, "PropertyCall(")
    join(io, (repr(x; context=io) for x in call.args), ", ")
    isempty(call.kwargs) || print(io, "; ")
    join(io, ("$k=$(repr(v; context=io))" for (k, v) in pairs(call.kwargs)), ", ")
    print(io, ")")
end

# What a named function (`memoize!`, `getstatus`, ...) was asked for: its loose arguments, or
# the one `PropertyCall` given instead of them.
_property_call(args::Tuple, kwargs::NamedTuple) = _property_call_of(args, kwargs)
function _property_call(args::Tuple{PropertyCall}, kwargs::NamedTuple)
    isempty(kwargs) || throw(ArgumentError(
        "unexpected keyword$(length(kwargs) == 1 ? "" : "s") $(join(keys(kwargs), ", ")) next to a " *
        "PropertyCall: pass the property's own keywords inside it, `PropertyCall(args...; kwargs...)`"))
    only(args)
end

# --- Memo keys ---------------------------------------------------------------------------
#
# An indexed property memoizes per `(args, kwargs)`: two calls share an entry exactly when
# their arguments are `isequal`. Hashing that tuple directly hashes every container argument
# by its full contents, and a cache miss touches the key several times (lookup, latch,
# status, publish), so a large shared argument — a context `Dict` passed to a per-row render
# helper — cost several full content hashes per call (snag `memo-key-hashing-28c8f3be`).
#
# `_MemoKey` carries the hash, computed once per call, and computes each mutable argument's
# content hash once per object: `_content_hash` remembers it by identity in a weak table, so
# later calls passing the same object pay a table lookup. Equality is unchanged (`===`, then
# `isequal`), so equal but distinct containers still share an entry. A remembered hash goes
# stale only if its object is mutated after it was passed as an argument, which do-use §0
# already rules out (and which already corrupted a content-hashed memo dict).
#
# A key iterates and indexes as the tuple `(args, kwargs)`, so `(indices, kwargs) = key`
# keeps working; public surfaces (`entries`, `cached_entries`) report `_plain_key(key)`.
struct _MemoKey{A<:Tuple,K<:NamedTuple}
    args::A
    kwargs::K
    hash::UInt
end
_memo_key(args::Tuple, kwargs::NamedTuple) =
    _MemoKey(args, kwargs, _key_hash(kwargs, _key_hash(args, 0x6d656d6f5f6b6579 % UInt)))
_memo_key(call::PropertyCall) = _memo_key(call.args, call.kwargs)
Base.hash(k::_MemoKey, h::UInt) = hash(k.hash, h)
Base.isequal(a::_MemoKey, b::_MemoKey) =
    a.hash == b.hash && _key_isequal(a.args, b.args) && _key_isequal(a.kwargs, b.kwargs)
Base.length(::_MemoKey) = 2
Base.iterate(k::_MemoKey, state::Int=1) =
    state == 1 ? (k.args, 2) : state == 2 ? (k.kwargs, 3) : nothing
Base.getindex(k::_MemoKey, i::Int) =
    i == 1 ? k.args : i == 2 ? k.kwargs : throw(BoundsError(k, i))
Base.show(io::IO, k::_MemoKey) = show(io, _plain_key(k))
_plain_key(k::_MemoKey) = (k.args, k.kwargs)
_plain_key(key) = key

# Tuples and named tuples are walked, so a container inside them is hashed once per object
# too; every other argument contributes `hash(_content_hash(x))`, uniformly, so `isequal`
# arguments of different types (a `Vector` and a range) still hash alike.
_key_hash(t::Tuple, h::UInt) = _key_hash_elements(t, hash(length(t), h))
_key_hash_elements(::Tuple{}, h::UInt) = h
_key_hash_elements(t::Tuple, h::UInt) = _key_hash_elements(Base.tail(t), _key_hash(first(t), h))
_key_hash(nt::NamedTuple, h::UInt) = _key_hash(values(nt), hash(keys(nt), h))
_key_hash(x, h::UInt) = hash(_content_hash(x), h)

_key_isequal(a::Tuple, b::Tuple) = length(a) == length(b) && _key_isequal_elements(a, b)
_key_isequal_elements(::Tuple{}, ::Tuple{}) = true
_key_isequal_elements(a::Tuple, b::Tuple) =
    _key_isequal(first(a), first(b)) && _key_isequal_elements(Base.tail(a), Base.tail(b))
_key_isequal(a::NamedTuple, b::NamedTuple) = keys(a) == keys(b) && _key_isequal(values(a), values(b))
_key_isequal(a, b) = a === b || isequal(a, b)

# `hash(x)`, remembered per mutable object. Strings and symbols compare by content (`===`
# included), so an identity table cannot help them. The table holds weak references, never
# keeps an object alive, and checks `===` before trusting an entry; dead entries are swept
# whenever it doubles.
const _CONTENT_HASHES = Dict{UInt,Tuple{WeakRef,UInt}}()
const _CONTENT_HASHES_LOCK = ReentrantLock()
const _CONTENT_HASHES_SWEEP_AT = Ref(1024)
_content_hash(x) = ismutable(x) && !(x isa Union{AbstractString,Symbol}) ? _remembered_hash(x) : hash(x)
function _remembered_hash(x)
    id = objectid(x)
    known = lock(_CONTENT_HASHES_LOCK) do
        entry = get(_CONTENT_HASHES, id, nothing)
        entry !== nothing && entry[1].value === x ? entry[2] : nothing
    end
    known === nothing || return known
    h = hash(x)   # outside the lock: a large container takes a while
    lock(_CONTENT_HASHES_LOCK) do
        _CONTENT_HASHES[id] = (WeakRef(x), h)
        if length(_CONTENT_HASHES) >= _CONTENT_HASHES_SWEEP_AT[]
            filter!(entry -> last(entry)[1].value !== nothing, _CONTENT_HASHES)
            _CONTENT_HASHES_SWEEP_AT[] = max(1024, 2 * length(_CONTENT_HASHES))
        end
    end
    h
end

# The bare call form memoizes by default (the `4c71ccf` flip), UNLESS the
# property carries the declaration-site `@fresh` marker — `_never_cache`
# (default `false`, emitted `true` per `@fresh` prop) routes it to the uncached
# `fresh` (= `_computeproperty`) instead. `name` is a type param and
# `_never_cache` returns a constant `Bool`, so the branch constant-folds.
# `Vararg{Any,N}` specializes the indexed-call pipeline on exact argument count so 2+
# positional arguments do not widen to `(arg1, Vararg{Any})`, which otherwise breaks
# inlining/precompilation across `memoize!`, `_memoize_linked!`, `fresh`, `_computeproperty`,
# `_computeproperty_body`, and `_default_substatus` (snag precompile-index-146f8706).
# Every argument is the property's own: a read option is given to a named function instead.
(ip::IndexableProperty{name})(indices::Vararg{Any,N}; kwargs...) where {name,N} =
    _call_property(ip, _property_call_of(indices, (; kwargs...)))
# A declaration without a body can hold any callable supplied at construction.
_call_property(f, call::PropertyCall) = f(call.args...; call.kwargs...)
_call_property(ip::IndexableProperty{name}, call::PropertyCall) where {name} =
    _never_cache(ip.o, Val(name)) ? _fresh(ip, call) : _memoize_linked!(nothing, ip, call)
"""
    memoize!(ip::IndexableProperty, args...; fetch=Base.fetch, retry_failed=true, kwargs...)
    memoize!(ip::IndexableProperty, call::PropertyCall; fetch=Base.fetch, retry_failed=true)

Cached call into an `IndexableProperty`'s per-key dict. Returns the cached
value if `(args, kwargs)` was seen before; otherwise computes the value
(via `_computeproperty`), stores the result, and returns it.

Calls share an entry when their arguments are `isequal`. A mutable argument is
content-hashed once per object and remembered by identity, so repeated calls
passing the same large container do not re-hash it; never mutate an argument
after passing it.

The bare call form `o.prop(args...; kwargs...)` caches by default and passes every
keyword to the property. `memoize!` is the same read with options:

- `fetch=identity` returns a [`Pending`](@ref) handle while the value is computed in the
  background, and `fetch=Deferred(executor)` starts the computation through `executor`
  (see [`Deferred`](@ref)). The default waits for the value.
- `retry_failed=false` throws a recorded failure again instead of computing afresh.

Both names are taken by `memoize!` itself. Pass a [`PropertyCall`](@ref) when the property
has a keyword of its own named `fetch` or `retry_failed`.

For the uncached (fresh) call, use [`fresh`](@ref) / [`@fresh`](@ref). For two-phase access
with the progress node, see [`fetchindex`](@ref). Inside a `@dynamicstruct` body, the
convenience macro [`@memo!`](@ref) wraps every call-site in
`maybememoize!(callee, args...; kwargs...)` so cached IPs and plain functions can share the
same syntax.
"""
@inline memoize!(ip::IndexableProperty, args::Vararg{Any,N}; fetch=Base.fetch, retry_failed=true, kwargs...) where {N} =
    _memoize_linked!(nothing, ip, _property_call(args, (; kwargs...)); fetch, retry_failed)

# The one memoized read. Its keywords are the options and `call` holds the property's own
# arguments, so neither can be mistaken for the other. A blocking computation or wait also
# shows under `link` (see `get!`), which a threaded read passes (`_call_threaded`).
#
# Every method computes through `_computeproperty`, never through the call form
# `ip(args...)`, which would come straight back here.
_memoize_linked!(link, ip::IndexableProperty{name}, call::PropertyCall; fetch=Base.fetch, retry_failed=true) where {name} =
    get!(() -> _computeproperty(ip.o, name, call.args...; call.kwargs...), ip.cache, _memo_key(call))
"""
    fresh(ip::IndexableProperty, args...; kwargs...)
    fresh(ip::IndexableProperty, call::PropertyCall)

Uncached call into an `IndexableProperty`: computes the value fresh on every
call, never reading or writing the per-key cache. This is the public, exported
opt-out from the now-default memoized call form — the mirror of [`memoize!`](@ref).

The bare call form `o.prop(args...; kwargs...)` caches by default; use
`fresh(o.prop, args...; kwargs...)` (or the call-site macro [`@fresh`](@ref))
when you specifically need to recompute and bypass the cache entirely (no read,
no store). Every keyword reaches the property.
"""
fresh(ip::IndexableProperty, args::Vararg{Any,N}; kwargs...) where {N} =
    _fresh(ip, _property_call(args, (; kwargs...)))
_fresh(ip::IndexableProperty{name}, call::PropertyCall) where {name} =
    _fresh_through(property_executor(ip.o, Val(name)),
                   _FreshCompute(ip.o, name, call.args, call.kwargs, nothing), nothing)
include("process_memory.jl")
include("memo_retention.jl")

"""
    AbstractThreadsafeDict{K,V}

Supertype for the lock-protected caches used by bare and indexed properties.
`ThreadsafeDict` and remount views share the same fields. Under `lock`, readers
coordinate through a per-key latch in `computing`. The cache records values in
`cache`, failures in `errors` and progress nodes in `status`.
"""
abstract type AbstractThreadsafeDict{K,V} <: AbstractDict{K,V} end

struct ThreadsafeDict{K,V} <: AbstractThreadsafeDict{K,V}
    lock::ReentrantLock
    cache::_MemoValues{K,V}
    status::Dict{K,Any}
    # In-flight computes. Maps an in-flight key to a `_MemoLatch` bound to `lock`.
    # The first accessor — a blocking caller computing INLINE, or a poller that spawned a
    # fire-and-forget compute — registers here; concurrent accessors see the marker and
    # either `wait` on it (blocking) or return a `Pending` handle (polling) instead of
    # recomputing → compute-at-most-once. Populated only while a compute is mid-flight;
    # the computer removes its entry + `notify`s under `lock`. We deliberately do NOT
    # retain the compute Task: the value lands in `cache`, and a failure lands in
    # `errors` (below), so the Task carries nothing we need (no value, no cancel).
    computing::Dict{K,_MemoLatch}
    # Captured exception for a compute that threw. The value never lands in `cache`, so a
    # waiter / `fetch(::Pending)` reads the failure here and rethrows it, a poll surfaces
    # `:failed`, and `retry_failed` clears it to allow a fresh compute. Replaces the former
    # "leave the failed Task in `tasks` until retry_failed clears it".
    errors::Dict{K,Any}
    ThreadsafeDict{K,V}(lk, cache, status, computing, errors) where {K,V} =
        new{K,V}(lk, cache, status, computing, errors)
    ThreadsafeDict{K,V}(@nospecialize(c)) where {K,V} = new{K,V}(ReentrantLock(), _MemoValues(Dict{K,V}(c)), Dict{K,Any}(), Dict{K,_MemoLatch}(), Dict{K,Any}())
    ThreadsafeDict() = new{Any,Any}(ReentrantLock(), _MemoValues(Dict{Any,Any}()), Dict{Any,Any}(), Dict{Any,_MemoLatch}(), Dict{Any,Any}())
end

# Julia serialization writes the five physical fields of this immutable type.
# A persisted object from 0.5.26 has a plain value Dict and condition latches.
# Wrap the same backing Dict so other restored views still share its entries.
_restore_values(d::Dict) = _MemoValues(d)
_restore_values(d::_MemoValues) = d
_restore_latches(d::Dict{K,_MemoLatch}) where K = d
function _restore_latches(d::Dict{K,Threads.Condition}) where K
    isempty(d) || throw(ArgumentError("cannot restore an in-flight cache computation from another process"))
    Dict{K,_MemoLatch}()
end
function Serialization.deserialize(s::Serialization.AbstractSerializer, ::Type{ThreadsafeDict{K,V}}) where {K,V}
    lk, values, status, computing, errors = ntuple(_ -> Serialization.deserialize(s), 5)
    ThreadsafeDict{K,V}(lk, _restore_values(values), status, _restore_latches(computing), errors)
end

# An invalidation retracts the in-flight latch of `key` from a `computing` dict, under
# the latch's lock. The retracted computation publishes nothing (`_run_cache_compute!`),
# so the latch is notified here rather than when that computation ends: waiters parked
# on it wake now, find it gone, and re-resolve — they join a computation started since,
# or start one — however long the retracted computation still runs.
function _retract!(computing::AbstractDict, key)
    cnd = get(computing, key, nothing)
    cnd === nothing && return nothing
    delete!(computing, key)
    notify(cnd)
    nothing
end
function _retract_all!(computing::AbstractDict)
    latches = collect(values(computing))
    empty!(computing)
    foreach(notify, latches)
    nothing
end

# A remounted object needs two cache namespaces under one lock: intrinsic keys
# continue to address the retained object's dictionaries, while rebound keys and
# every property derived from them address request-local dictionaries. Keeping the
# four dictionaries (values/status/computing/errors) routed by the SAME key set is
# what preserves compute-at-most-once/Pending identity for intrinsic work without
# allowing an old request's value, latch, failure, or progress node to leak.
struct MountedDict{K,V,S<:AbstractDict{K,V},L<:AbstractDict{K,V}} <: AbstractDict{K,V}
    shared::S
    overlay::L
    local_names::Set{K}
end

@inline _mounted_dict(d::MountedDict, key) = key in d.local_names ? d.overlay : d.shared
Base.getindex(d::MountedDict, key) = getindex(_mounted_dict(d, key), key)
Base.get(d::MountedDict, key, default) = get(_mounted_dict(d, key), key, default)
Base.haskey(d::MountedDict, key) = haskey(_mounted_dict(d, key), key)
Base.setindex!(d::MountedDict, value, key) = setindex!(_mounted_dict(d, key), value, key)
Base.delete!(d::MountedDict, key) = (delete!(_mounted_dict(d, key), key); d)
Base.pop!(d::MountedDict, key) = pop!(_mounted_dict(d, key), key)
Base.eltype(::Type{<:MountedDict{K,V}}) where {K,V} = Pair{K,V}
Base.length(d::MountedDict) = length(d.overlay) + count(p -> !(first(p) in d.local_names), d.shared)

function _iterate_mounted_shared(d::MountedDict, step)
    while step !== nothing
        pair, state = step
        !(first(pair) in d.local_names) && return pair, (:shared, state)
        step = iterate(d.shared, state)
    end
    nothing
end
function Base.iterate(d::MountedDict)
    step = iterate(d.overlay)
    step === nothing || return step[1], (:local, step[2])
    _iterate_mounted_shared(d, iterate(d.shared))
end
function Base.iterate(d::MountedDict, state)
    phase, inner = state
    if phase === :local
        step = iterate(d.overlay, inner)
        step === nothing || return step[1], (:local, step[2])
        return _iterate_mounted_shared(d, iterate(d.shared))
    end
    _iterate_mounted_shared(d, iterate(d.shared, inner))
end

# Opaque properties (a bare `__self__` escapes into code the static dependency
# scan cannot follow) are context-dependent only if they actually READ request
# context. Remount views that rebind the same context share one namespace per
# retained cache: an opaque property computes there once, under a guarded
# `__self__` (`_OpaqueProbe`), and its value — and its in-flight latch — serve
# every such view. A computation that reads context through the guard is
# context-dependent: its value goes to the requesting view alone and the key is
# marked `tainted`, so later views compute it view-locally as before.
struct _OpaqueNamespace
    lock::ReentrantLock
    cache::ThreadsafeDict{Symbol,Any}
    subcaches::Dict{Symbol,ThreadsafeDict}
    tainted::Set{Any}   # bare names, or `(name, (indices, kwargs))` for indexed keys
end
_OpaqueNamespace() = _OpaqueNamespace(ReentrantLock(),
    ThreadsafeDict{Symbol,Any}(Dict{Symbol,Any}()), Dict{Symbol,ThreadsafeDict}(), Set{Any}())

_ns_tainted(ns::_OpaqueNamespace, key) = lock(() -> key in ns.tainted, ns.lock)
_ns_taint!(ns::_OpaqueNamespace, key) = lock(() -> (push!(ns.tainted, key); nothing), ns.lock)
_ns_subcache(ns::_OpaqueNamespace, name::Symbol) =
    lock(() -> get!(ThreadsafeDict, ns.subcaches, name), ns.lock)
function Base.empty!(ns::_OpaqueNamespace)
    subcaches = lock(ns.lock) do
        empty!(ns.tainted)
        collect(values(ns.subcaches))
    end
    empty!(ns.cache)
    foreach(empty!, subcaches)
    ns
end

# The namespaces of a retained cache, keyed by the context set they guard, live
# in that cache's own status dictionary under a key no property name can take,
# so they are collected with it. Emptying the cache empties them in place,
# which reaches every live view holding one (`clear_mem_caches!`).
const _REMOUNT_NAMESPACES_KEY = Symbol("#remount-namespaces")

_opaque_namespace(shared::ThreadsafeDict{Symbol,Any}, context_names) = lock(shared.lock) do
    byset = get!(Dict{Any,_OpaqueNamespace}, shared.status, _REMOUNT_NAMESPACES_KEY)
    get!(_OpaqueNamespace, byset, Tuple(sort!(collect(context_names))))
end

function _empty_status!(status::AbstractDict)
    namespaces = pop!(status, _REMOUNT_NAMESPACES_KEY, nothing)
    empty!(status)
    namespaces === nothing && return status
    status[_REMOUNT_NAMESPACES_KEY] = namespaces
    foreach(empty!, values(namespaces))
    status
end

# One guarded computation of an opaque key on behalf of `requester` (a view).
# Context reads through the guard are served from the requester and taint the
# computation. Once sealed, an untainted computation's value is shared, so its
# retained `__self__` must not reach any request's context afterwards.
mutable struct _OpaqueProbe
    const lock::ReentrantLock
    const requester::Any
    const property::Symbol
    tainted::Bool
    sealed::Bool
end
_OpaqueProbe(requester, property::Symbol) = _OpaqueProbe(ReentrantLock(), requester, property, false, false)

"""
    RemountSharedContextError(property, context)

Thrown when request context `context` is read through the `__self__` that a
remount-shared opaque property retained after it finished computing. The
property read no request context while computing, so its value is shared by
every remount view; the retained `__self__` belongs to no request.
"""
struct RemountSharedContextError <: Exception
    property::Symbol
    context::Symbol
end
Base.showerror(io::IO, e::RemountSharedContextError) = print(io,
    "RemountSharedContextError: `", e.property, "` read no request context while it ",
    "computed, so remount views share its value; the `__self__` it retained cannot ",
    "read request context `", e.context, "` afterwards. Read `", e.context,
    "` while computing, or pass it as an argument.")

function _taint!(probe::_OpaqueProbe, context::Symbol)
    lock(probe.lock) do
        probe.sealed && !probe.tainted && throw(RemountSharedContextError(probe.property, context))
        probe.tainted = true
    end
    nothing
end
_seal!(probe::_OpaqueProbe) = lock(() -> (probe.sealed = true; probe.tainted), probe.lock)

# Recorded on the shared latch by a context-dependent guarded computation: every
# accessor computes the key in its own view instead, except the requesting view
# (`token`, its value overlay), which already holds the value — or, when the
# computation failed, rethrows `error`.
struct _RemountContextDependent <: Exception
    property::Symbol
    token::WeakRef
    error::Any
end
Base.showerror(io::IO, e::_RemountContextDependent) = print(io,
    "remount: `", e.property, "` read request context through an escaped `__self__`, ",
    "so each remount view computes it separately")

"""
    MountedThreadsafeDict

Internal `AbstractThreadsafeDict` view used by [`remount`](@ref). Its fields
deliberately match the abstract cache contract (`lock`, `cache`, `status`,
`computing`, `errors`), so the ordinary get/compute/Pending machinery operates
unchanged. Each field is a `MountedDict` over the retained and request-local
dictionaries. `opaque` names the view-local opaque properties that first try
the shared `namespace`; `probe` is set only on the guarded `__self__` of one
such computation. `refusing` marks a view of a child that all views share
(`_own_child`), and `children` holds this view's own views of such children.
"""
struct MountedThreadsafeDict{S<:ThreadsafeDict{Symbol,Any},O} <: AbstractThreadsafeDict{Symbol,Any}
    lock::ReentrantLock
    cache::MountedDict{Symbol,Any}
    status::MountedDict{Symbol,Any}
    computing::MountedDict{Symbol,_MemoLatch}
    errors::MountedDict{Symbol,Any}
    shared::S
    source::O
    invalidated::Set{Symbol}
    local_names::Set{Symbol}
    opaque::Set{Symbol}
    namespace::Union{Nothing,_OpaqueNamespace}
    probe::Union{Nothing,_OpaqueProbe}
    # Shared parent aliases (`_shared_parent_aliases`) => the parent name each copies.
    aliases::Dict{Symbol,Symbol}
    # The retained object's construction inputs this view keeps (`_kept_inputs`):
    # part of the view's seed, but not of the context it was created with.
    inputs::Tuple{Vararg{Symbol}}
    # The retained object refuses request context (`RemountSharedContextError`): what it
    # computes itself is shared by all views, and a view computes only what it refuses.
    refusing::Bool
    # The shared child => this view's own view of it (`_own_child`).
    children::IdDict{Any,Any}
end

function Serialization.deserialize(s::Serialization.AbstractSerializer, T::Type{<:MountedThreadsafeDict})
    fields = ntuple(_ -> Serialization.deserialize(s), fieldcount(T))
    lk, values, status, computing, errors, shared = fields
    if values.overlay isa Dict
        values = MountedDict(shared.cache, _restore_values(values.overlay), values.local_names)
        computing = MountedDict(shared.computing, _restore_latches(computing.overlay), computing.local_names)
    end
    T(lk, values, status, computing, errors, fields[6:end]...)
end

# Private inner-constructor discriminator emitted by `@dynamicstruct`. A public
# call can never collide with it, and ordinary constructors keep their existing
# signature and overrideable-default behavior.
struct _RemountToken end
const _REMOUNT_TOKEN = _RemountToken()

function MountedThreadsafeDict(shared::ThreadsafeDict{Symbol,Any}, source,
                               local_names, invalidated, seed::NamedTuple,
                               opaque=(), namespace=nothing, aliases=Dict{Symbol,Symbol}(),
                               inputs=(), refusing::Bool=false)
    names = Set{Symbol}(local_names)
    union!(names, keys(seed))
    local_cache = _MemoValues(Dict{Symbol,Any}(pairs(seed)))
    local_status = Dict{Symbol,Any}()
    local_computing = Dict{Symbol,_MemoLatch}()
    local_errors = Dict{Symbol,Any}()
    MountedThreadsafeDict(
        shared.lock,
        MountedDict(shared.cache, local_cache, names),
        MountedDict(shared.status, local_status, names),
        MountedDict(shared.computing, local_computing, names),
        MountedDict(shared.errors, local_errors, names),
        shared,
        source,
        Set{Symbol}(invalidated),
        names,
        Set{Symbol}(opaque),
        namespace,
        nothing,
        Dict{Symbol,Symbol}(aliases),
        Tuple(inputs),
        refusing,
        IdDict{Any,Any}(),
    )
end
# Where the opaque work of a view is shared: with the other views in their namespace, or
# in the retained object itself when that refuses request context.
_opaque_store(c::MountedThreadsafeDict) = c.refusing ? c.shared : c.namespace.cache

# The guarded `__self__` of one opaque computation shares the requester's
# dictionaries. Reads go through `_probe_read`, which serves context from the
# requester; any access that reaches the view-local side directly instead
# (a cache peek, an internal helper) taints the computation the same way.
_probe_dict(c::MountedThreadsafeDict, probe::_OpaqueProbe) = MountedThreadsafeDict(
    c.lock, _tainting(c.cache, probe), _tainting(c.status, probe),
    _tainting(c.computing, probe), _tainting(c.errors, probe), c.shared, c.source,
    c.invalidated, c.local_names, c.opaque, c.namespace, probe, c.aliases, c.inputs,
    c.refusing, IdDict{Any,Any}())
_tainting(d::MountedDict, probe::_OpaqueProbe) =
    MountedDict(d.shared, _TaintingDict(d.overlay, probe), d.local_names)

struct _TaintingDict{K,V,D<:AbstractDict{K,V}} <: AbstractDict{K,V}
    inner::D
    probe::_OpaqueProbe
end
_touch(d::_TaintingDict, key) = (key in _REMOUNT_STATUS_NAMES || _taint!(d.probe, key); d.inner)
_touch(d::_TaintingDict) = (_taint!(d.probe, Symbol("<view-local cache>")); d.inner)
Base.getindex(d::_TaintingDict, key) = getindex(_touch(d, key), key)
Base.get(d::_TaintingDict, key, default) = get(_touch(d, key), key, default)
Base.haskey(d::_TaintingDict, key) = haskey(_touch(d, key), key)
Base.setindex!(d::_TaintingDict, value, key) = (setindex!(_touch(d, key), value, key); d)
Base.delete!(d::_TaintingDict, key) = (delete!(_touch(d, key), key); d)
Base.pop!(d::_TaintingDict, key) = pop!(_touch(d, key), key)
Base.length(d::_TaintingDict) = length(_touch(d))
Base.iterate(d::_TaintingDict, state...) = iterate(_touch(d), state...)
Base.empty!(d::_TaintingDict) = (empty!(_touch(d)); d)

_remount_probe(o) = _remount_probe(getfield(o, :cache).cache)
_remount_probe(c::MountedThreadsafeDict) = c.probe
_remount_probe(::AbstractDict) = nothing

# An explicit store on a mounted object (the public `setproperty!` is refused)
# is always a local shadow. Computed stores bypass this method and write through
# `c.cache`, whose static routing set sends only proven-invalidated keys local
# and intrinsic keys to the retained cache.
function Base.setindex!(c::MountedThreadsafeDict, value, key::Symbol)
    lock(c.lock) do
        push!(c.local_names, key)
        c.cache.overlay[key] = value
        delete!(c.status.overlay, key)
        _retract!(c.computing.overlay, key)
        delete!(c.errors.overlay, key)
    end
    value
end

# A view's copy of a shared parent alias is current only while the parent still
# holds the very value it copied: once a `sync!` or `clear_cache!` dropped or
# replaced it, the next read re-reads it through the parent. A view kept across
# the drop then never computes shared work from its stale copy. Every read checks:
# the hit fast path (`_peek_hit`) and `get!`.
function Base.get!(f::Function, c::MountedThreadsafeDict, key; kwargs...)
    _revalidate_alias!(c, key)
    invoke(get!, Tuple{Function,AbstractThreadsafeDict,Any}, f, c, key; kwargs...)
end

function _revalidate_alias!(c::MountedThreadsafeDict, key)
    target = get(c.aliases, key, nothing)
    target === nothing || _revalidate_alias!(c, key, target)
    nothing
end

function _revalidate_alias!(c::MountedThreadsafeDict, key::Symbol, target::Symbol)
    held, parent = lock(c.lock) do
        (get(c.cache.overlay, key, _missing_sentinel), get(c.cache.overlay, :__parent__, nothing))
    end
    (held === _missing_sentinel || !_is_dynamic_object(parent)) && return nothing
    _same_value(held, _peek(parent, getfield(parent, :cache).cache, target)) && return nothing
    lock(c.lock) do
        get(c.cache.overlay, key, _missing_sentinel) === held && maybepop!(c, key)
    end
    nothing
end

Base.empty!(c::MountedThreadsafeDict) = begin
    lock(c.lock) do
        empty!(c.shared.cache); _empty_status!(c.shared.status)
        _retract_all!(c.shared.computing); empty!(c.shared.errors)
        empty!(c.cache.overlay); empty!(c.status.overlay)
        _retract_all!(c.computing.overlay); empty!(c.errors.overlay)
    end
    c
end

Base.show(io::IO, c::MountedThreadsafeDict) = lock(c.lock) do
    print(io, "MountedThreadsafeDict(", length(c.cache), " cached, ",
          length(c.computing), " running; ", length(c.local_names), " local keys)")
end

Base.length(c::AbstractThreadsafeDict) = lock(c.lock) do; length(c.cache); end
Base.haskey(c::AbstractThreadsafeDict, key) = lock(c.lock) do; haskey(c.cache, key); end
Base.get(c::AbstractThreadsafeDict, key, default) = lock(c.lock) do; get(c.cache, key, default); end
# NOTE: iteration is NOT truly thread-safe — each iterate call locks independently,
# so the dict can mutate between calls. For thread-safe iteration, use
# lock(c.lock) do ... end or entries(ip) which holds the lock for the full sweep.
Base.iterate(c::AbstractThreadsafeDict) = lock(c.lock) do; iterate(c.cache); end
Base.iterate(c::AbstractThreadsafeDict, state) = lock(c.lock) do; iterate(c.cache, state); end
Base.empty!(c::ThreadsafeDict) = (lock(c.lock) do; empty!(c.cache); _empty_status!(c.status); _retract_all!(c.computing); empty!(c.errors); end; c)
n_running(c::AbstractThreadsafeDict) = lock(c.lock) do; length(c.computing); end
Base.show(io::IO, c::ThreadsafeDict{K,V}) where {K,V} = lock(c.lock) do
    print(io, "ThreadsafeDict{", K, ",", V, "}(", length(c.cache), " cached, ", length(c.computing), " running)")
end
# `@inline`, here and on `memoize!`, answers a hit in the caller's own code, where it allocates
# nothing. A property's body can call other properties, so Julia infers this function as part of
# a recursion and calls its keyword body with boxed arguments, on a hit too.
@inline _memoize_linked!(link, ip::IndexableProperty{name,<:Any,<:AbstractThreadsafeDict}, call::PropertyCall; fetch=Base.fetch, retry_failed=true) where {name} = begin
    (;o, cache) = ip
    t0 = _trace_clock()   # traced hits include key construction and hashing
    args_key = _memo_key(call)
    fetch = _declared_fetch(fetch, o, Val(name))
    hit = _peek_hit(cache, args_key)
    if hit !== _missing_sentinel
        t0 == 0 || _trace_read!(o, name, _trace_args(call.args, call.kwargs), Val(:hit), t0)
        _link_hit!(link, cache, args_key, hit)
        return hit
    end
    # Only a miss needs the computation and progress factories. `get!` still
    # arbitrates under its lock if another caller publishes after this peek.
    get!(_indexed_compute(o, Val(name), args_key), cache, args_key;
         fetch, substatus=_indexed_substatus_f(o, Val(name), args_key), retry_failed, trace_t0=t0, link)
end
# The progress factory and the computation of one memoized call. Each depends only on the
# owner, the name and the key, so `precompile_indexed_property!` can infer its type.
_indexed_substatus_f(o, ::Val{name}, key::_MemoKey) where {name} =
    if name != :__substatus__ && name != :__status__
        () -> begin
            root = o.__status__
            compute_property(o, Val(:__substatus__), name, key.args...; __status__=root, __pending__=true, key.kwargs...)
        end
    else
        nothing
    end
_indexed_compute(o, ::Val{name}, key::_MemoKey) where {name} =
    _Settling(o, name, key.args, key.kwargs) do s
        # `_computeproperty` runs the body. `getorcomputeproperty` would return
        # the property's IP wrapper.
        v = _computeproperty(o, name, key.args...; __status__=s, key.kwargs...)
        _adopt_source_child(o, name, key, v)
    end
# The substatus is created pending and started by `_run_cache_compute!` when the compute
# runs, so a compute waiting in an executor, a job queue or for a `:default` thread does not
# render as running work and its clock covers only its run.
#
# `substatus()` is invoked OUTSIDE the cache lock. Calling it under the lock is unsafe:
# substatus factories can recurse into other DO properties (e.g. a user-defined
# `_property_description` reads `o.foo`) which re-enter this cache; building `s` under
# `c.lock` would deadlock. So we fast-path first, then build `s` outside the lock and
# re-take it to arbitrate; if we lose the arbitration we discard `s` via finalize.
#
# A selector carrying an executor (`Deferred`, or `_BlockingDeferred` for a blocking call
# of a property with a declared executor) starts a first-arriving compute through it
# instead of inline / `Threads.@spawn`; a blocking caller then waits for it, as for an
# already in-flight compute, through `await_deferred`.
#
# `trace_t0` is when a traced read began (`_trace_clock()`, `0` untraced). A caller that
# builds `key` first (`memoize!` hashes it in `_memo_key`) passes the clock from before, so
# a traced hit's time includes hashing the key.
#
# `link` is the progress node of the code that wrote the read, passed by a read the
# property-body rewrite threads (`_read_threaded` / `_call_threaded`). While a blocking
# access computes the entry or waits for it, the computation's node also shows under
# `link` (`_linked`). Hits and polls never link. An `_Attached` link (`@fetch!` /
# `@progress`) keeps the node there and shows hits too (`_link_hit!`).
Base.get!(f::Function, c::AbstractThreadsafeDict, key; fetch=Base.fetch, substatus=nothing, retry_failed=true,
          trace_t0=_trace_clock(), link=nothing) = begin
    # A consumer's workload knows its actual cache keys and progress factory.
    # Request the same callable signature used by runtime dispatch, even when
    # the compiler inlined or inferred a more specific caller in the workload.
    if ccall(:jl_generating_output, Cint, ()) != 0
        precompile(_get_or_start!, (Function, typeof(c), typeof(key), typeof(fetch),
                                    typeof(substatus), typeof(retry_failed), typeof(trace_t0), typeof(link)))
    end
    _get_or_start!(f, c, key, fetch, substatus, retry_failed, trace_t0, link)
end

# A blocking read whose in-flight computation was retracted (an invalidation) re-resolves:
# it joins a computation started since, or starts one. That is a loop here, not a
# recursion, so however often it is retracted the stack does not grow.
function _get_or_start!(@nospecialize(f::Function), c, key, fetch, substatus, retry_failed, trace_t0, link)
    while true
        v = _get_or_start_once!(f, c, key, fetch, substatus, retry_failed, trace_t0, link)
        v === _missing_sentinel || return v
        trace_t0 = _trace_clock()   # the re-resolve is a read of its own
    end
end

# One resolution of `get!`; `_missing_sentinel` when a blocking wait found its latch retracted.
function _get_or_start_once!(@nospecialize(f::Function), c, key, fetch, substatus, retry_failed, trace_t0, link)
    # Fast path: a ready value returns immediately, no substatus cost. (`_missing_sentinel`
    # distinguishes "absent" from a legitimately-cached `nothing`.)
    t0 = trace_t0
    hit = lock(c.lock) do
        v = get(c.cache, key, _missing_sentinel)
        v !== _missing_sentinel && (_on_hit!(c, key); return v)
        _missing_sentinel
    end
    if hit !== _missing_sentinel
        _memo_retention_enabled() && _check_memo_pressure!()
        t0 == 0 || _trace_read!(f, Val(:hit), t0)
        _link_hit!(link, c, key, hit)
        return hit
    end
    # Build the substatus OUTSIDE the lock — factories recurse into DO props on the SAME
    # lock, so building under it would deadlock.
    s = isnothing(substatus) ? nothing : substatus()
    sync = _is_blocking(fetch)
    # Boxed, so the closures below have one type for all properties instead of one per `f`,
    # and compile with this method instead of on each property's first miss.
    work = Ref{Function}(f)
    executor = _selector_executor(fetch)
    previous = Ref{Any}(nothing)
    action = lock(c.lock) do
        v = get(c.cache, key, _missing_sentinel)
        v !== _missing_sentinel && (_on_hit!(c, key); return (:value, v))
        if haskey(c.errors, key)
            err = c.errors[key]
            # A computation lost to its worker or executor (`ComputeAbandoned`, also as the
            # root cause of a dependent's failure) says nothing about the key: whoever was
            # waiting has seen it, and every later access computes afresh.
            if retry_failed || _abandoned(err)
                delete!(c.errors, key)          # clear the old failure and recompute below
            else
                return (:error, err)            # surface the recorded failure
            end
        end
        cnd = get(c.computing, key, nothing)
        if cnd !== nothing
            _on_hit!(c, key)
            sync || return (:pending, cnd)
            # Reject a self-wait before linking an ancestor into its own progress tree.
            cycle = _self_wait_error(cnd)
            return cycle === nothing ? (:wait, cnd) : (:error, cycle)
        end
        # Nobody computing — WE become the sole computer. Register the latch + (optional)
        # status so concurrent accessors dedup onto us and getstatus/pollers see progress.
        cnd = _MemoLatch(c.lock)
        isnothing(s) || (previous[] = get(c.status, key, nothing))
        _scope_new_generation!(c, key, work[])
        c.computing[key] = cnd
        !isnothing(s) && (c.status[key] = s)
        sync && executor === nothing && return (:inline, cnd)
        # A blocking caller that starts it through an executor gets its outcome (`_await_own!`).
        sync && (cnd.own = _missing_sentinel)
        return (:start, cnd)
    end
    kind = action[1]
    _replace_failed!(previous[], s)
    if kind === :value
        _memo_retention_enabled() && _check_memo_pressure!()
        !isnothing(s) && _finalize_substatus!(s)
        t0 == 0 || _trace_read!(f, Val(:hit), t0)
        _link_hit!(link, c, key, action[2])
        return action[2]
    end
    if kind === :error
        !isnothing(s) && _finalize_substatus!(s)
        t0 == 0 || _trace_read!(f, Val(:failed), t0)
        throw(action[2])
    end
    if kind === :wait
        # Blocking waiter: block on the in-flight computer's latch, then read value/error.
        # We built `s` but aren't the computer; finalize it (the winner owns the status).
        !isnothing(s) && _finalize_substatus!(s)
        # Views of one object share its work but not its progress tree, so a read written
        # outside any body shows the computation where its own node would have been.
        parent = link === nothing ? _parent_node(s) : link
        return _linked(parent, parent === nothing ? nothing : _status_of(c, key)) do
            _await_cache_value!(c, key, action[2]::_MemoLatch, work[]; fetch)
        end
    end
    if kind === :pending
        # Poller, compute already in flight elsewhere — hand back a cheap Pending, no spawn.
        !isnothing(s) && _finalize_substatus!(s)
        t0 == 0 || _trace_read!(f, Val(:pending), t0)
        return fetch(Pending(c, key, nothing, executor, _resolver(f, c, key, fetch, substatus, retry_failed), action[2], true))
    end
    if kind === :inline
        # Blocking first-arriver: compute on THIS thread (no spawn), publish, return value.
        return _linked(link, s) do
            _run_cache_compute!(c, key, action[2]::_MemoLatch, work[], s)
        end
    end
    # :start — first-arriver of a poller, or of any caller with an executor: kick the
    # REAL compute off (it writes the cache, or records a failure in `c.errors`). The Task
    # is NOT retained — its value/error both reach us through the cache/errors + the
    # latch. Without an executor it spawns on the `:default` pool; the selector's
    # executor (a caller's `Deferred`, or a declared `property_executor`) receives it
    # instead.
    cnd = action[2]::_MemoLatch
    _start_compute(executor, DeferredCompute(c, key, cnd, f, s))
    # A blocking caller waits for the compute it started and gets its outcome, as an inline
    # caller does, even when an invalidation retracted it meanwhile (`_await_own!`).
    sync && return _linked(link, s) do
        _await_own!(c, key, cnd, work[], executor)
    end
    p = Pending(c, key, nothing, executor, _resolver(f, c, key, fetch, substatus, retry_failed), cnd)
    # An executor may have run the compute synchronously: hand back the value.
    executor !== nothing && isready(p) && return Base.fetch(p)
    t0 == 0 || _trace_read!(f, Val(:pending), t0)
    return fetch(p)
end

# What a `Pending` handle runs when its computation was retracted mid-flight: the same
# access, blocking.
_resolver(f, c, key, fetch, substatus, retry_failed) =
    _scope_resolver(() -> get!(f, c, key; fetch=_blocking_selector(fetch), substatus, retry_failed), c, key)

# --- Deferred compute starts -------------------------------------------------------------

"""
    ComputeAbandoned(reason)

Recorded as a key's failure when an executor `abandon!`s a queued compute instead of
running it, or when the worker process running it (see
`configure_queue!`) exited or was restarted
(`started` is then `true`). The reads already waiting for that computation (a blocking
call, a `fetch` of a [`Pending`](@ref) handle) get it like any other failure. It is not
kept for later reads: the next access of the key starts a fresh compute, whatever its
`retry_failed`. That includes `@fetch!` reads, `@progress` sibling reads, `fetchindex!` and
polls through `fetchindex`, which replay other recorded failures. The same holds for a
memo whose computation failed only because it read the abandoned one (its failure's
[`unwrap_error`](@ref) is the `ComputeAbandoned`): it computes afresh too, and so reaches
the abandoned key again.

A worker process's end is named at the end of `reason`: `killed by signal 9 (SIGKILL)` (a
`kill -9`, or a system memory killer), another signal such as `SIGSEGV` or `SIGABRT` for a
crash, or `with exit code N` for an exit, as in `the worker process (pid 14783) exited while
computing it, killed by signal 9 (SIGKILL)`. `worker_stderr` contains the last lines of
that process's standard error (up to 100 lines and 64 KiB), or an empty string when there
is none. Printing the exception includes this excerpt below the reason. The excerpt can
contain output from any computation on that worker.
"""
struct ComputeAbandoned <: Exception
    reason::String
    started::Bool
    worker_stderr::String
end
ComputeAbandoned(reason, started) = ComputeAbandoned(reason, started, "")
ComputeAbandoned(reason::AbstractString) = ComputeAbandoned(String(reason), false)

# Is a recorded failure an abandoned computation, directly or as what a dependent failed on?
_abandoned(err) = unwrap_error(err) isa ComputeAbandoned

function Base.showerror(io::IO, e::ComputeAbandoned)
    print(io, e.started ? "ComputeAbandoned: the compute was abandoned while it ran: " :
                          "ComputeAbandoned: the queued compute was abandoned before it started: ", e.reason)
    isempty(e.worker_stderr) || print(io, "\nlast stderr lines of the worker:\n", e.worker_stderr)
    nothing
end

# Deferred work runs as its requester — whoever created the `DeferredCompute` or `QueuedCall`
# — would have run it. A task does not inherit task-local storage, and inherits its scoped
# values and logger from the task that spawns it: an executor's worker, or the job whose
# released slot admits the work. So the requester's dynamic scope and logger are captured
# where the work is created and re-entered on whichever task runs it, with one exception:
# the job queue's slot (`_QUEUE_HOLDER`) stays the running task's own, since it belongs to
# the computation running, not to whoever asked for it. On Julia 1.10 ScopedValues.jl keeps
# the scope inside the task's logger, so the logger is captured on its own (unwrapped).
mutable struct _RequesterRun
    const logger::Any
    work::Any     # what `run!` runs; set when it runs
    holder::Any   # the running task's queue slot; read when it runs
end
# A queued computation that waited for its slot reports that wait here, in its requester's
# scope, before it starts (`_report_queue_wait`).
(r::_RequesterRun)() =
    _in_logger(() -> ScopedValues.with(_QUEUE_HOLDER => r.holder) do
        _report_queue_wait(r.holder)
        _in_compute_work(r.work)
    end, r.logger)

struct _Requester
    run::_RequesterRun
    in_scope::ScopedValues.ScopedThunk{_RequesterRun}   # `run` in the requester's scope
end
function _Requester()
    run = _RequesterRun(_requester_logger(), nothing, nothing)
    _Requester(run, ScopedValues.ScopedThunk(run))
end

_requester_logger() = ScopedValues.current_logger()
_in_logger(f, logger) =
    logger === ScopedValues.current_logger() ? f() : ScopedValues.with_logger(f, logger)

# Run `f()` on the calling task as `r`'s requester would have. Once per requester: `run!`
# claims its work before it gets here.
function _as_requested(f, r::_Requester)
    r.run.work = f
    r.run.holder = _QUEUE_HOLDER[]
    r.in_scope()
end

"""
    DeferredCompute

One first-arriving compute, handed to a [`Deferred`](@ref) executor. Its in-flight latch is
already registered, so concurrent accessors of the same key already dedupe onto it — blocking
callers wait for it, pollers receive a `Pending` — for as long as it sits in the executor's
queue. Its progress node stays pending (`·`, no elapsed time) until `run!` starts it.

The executor must eventually call exactly one of:

- `run!(d)` — run the compute on the calling task. Call it from a worker to run
  in the background; calling it synchronously inside the executor makes the originating
  `get!` behave like a blocking accessor — the value, not a `Pending`, comes back (the escape
  hatch for a compute started from inside one of the executor's own workers, where queueing
  behind yourself would deadlock).
- `abandon!(d, reason)` — never run it; the key fails with
  [`ComputeAbandoned`](@ref).

Only the first of the two takes effect. Dropping a `DeferredCompute` without calling either
leaves the key in flight forever.

Whichever task calls `run!`, the compute runs as an undeferred compute would where it was
started: under the logger current there, and with every `ScopedValue` set there (a layer's
own request context, a [`with_compute_trace`](@ref) scope). Only the job queue's slot is the
running task's own.
"""
mutable struct DeferredCompute
    const cache::AbstractThreadsafeDict
    const key::Any
    const latch::_MemoLatch
    const f::Any
    const status::Any
    @atomic claimed::Bool
    const requester::_Requester   # the scope and logger it was started in
end
DeferredCompute(c, key, cnd, f, s) = DeferredCompute(c, key, cnd, f, s, false, _Requester())

_claim!(d::DeferredCompute) = (@atomicswap d.claimed = true) === false

"""
    run!(d::DeferredCompute) -> Bool

Run a deferred compute on the calling task, publishing its value (or recording its failure)
exactly as an undeferred compute would. Returns `false` without running if `d` was already
run or abandoned. Failures are recorded for waiters/pollers, not rethrown.
"""
run!(d::DeferredCompute) = _run_claimed!(d, d.f)
function _run_claimed!(d::DeferredCompute, @nospecialize(f))
    _claim!(d) || return false
    work = Ref{Any}(f)   # untyped, so one closure is compiled for every computation
    try
        _as_requested(d.requester) do
            _run_cache_compute!(d.cache, d.key, d.latch, work[], d.status)
        end
    catch
        # recorded in `d.cache.errors` and the substatus by `_run_cache_compute!`
    end
    true
end

"""
    abandon!(d::DeferredCompute, reason="abandoned") -> Bool

Fail a queued compute without running it: records [`ComputeAbandoned`](@ref) for the key,
releases its latch (waking blocked accessors) and fails its substatus. Returns `false` if `d`
was already run or abandoned.
"""
function abandon!(d::DeferredCompute, reason::AbstractString="abandoned")
    _claim!(d) || return false
    err = ComputeAbandoned(String(reason))
    c = d.cache
    # Failed before waiters wake, as in `_run_cache_compute!`.
    !isnothing(d.status) && _fail_substatus!(d.status, err)
    lock(c.lock) do
        # A latch an invalidation retracted is not this key's failure (`_run_cache_compute!`).
        if get(c.computing, d.key, nothing) === d.latch
            delete!(c.computing, d.key)
            c.errors[d.key] = err
        end
        _own_outcome!(d.latch, (:error, err))   # the blocking caller that started it gets it
        notify(d.latch)
    end
    true
end

"""
    Deferred(executor)

A nonblocking fetch selector that schedules work through
`executor(work::DeferredCompute)`. The first caller receives a [`Pending`](@ref)
handle while the work waits or runs. Pass it as the `fetch` option of [`memoize!`](@ref),
[`fetchindex!`](@ref) or `DynamicObjects.execute_materialization`:
`memoize!(object.work, 1; fetch=Deferred(executor))`.

The executor is called after registering the in-flight entry, with no cache lock
held. It should enqueue promptly, then eventually run or abandon the work under
the [`DeferredCompute`](@ref) contract. A deliberately inline executor may run
it immediately. Declaration-level scheduling uses
`DynamicObjects.property_executor`; blocking waits cooperate through
`DynamicObjects.await_deferred`.
"""
struct Deferred{E}
    executor::E
end

# As a selector a `Deferred` is `identity`: the handle it is applied to is returned as is.
(::Deferred)(x) = x

"""
    DynamicObjects.property_executor(o, ::Val{name}) -> executor or nothing

Declaration-site executor of indexed property `name`. When it returns an executor, every
memoized computation of the property starts through `executor(d::DeferredCompute)`, whichever
task triggers it and however it is called: a blocking call `o.name(args...)`, a
progress-threaded call under `@progress` / `@fetch!` (both computed inline otherwise), or a
poll (`fetchindex`, or `memoize!` with `fetch=identity`). It is the `fetch=Deferred(executor)`
option of [`memoize!`](@ref) chosen by the declaration instead of by each caller; a caller's
own `fetch=Deferred(other)` takes precedence. The default, `nothing`, keeps the per-call behavior.

A macro layered on `@dynamicstruct` declares it next to the property:

```julia
DynamicObjects.property_executor(::Jobs, ::Val{:item}) = JOB_QUEUE
```

Memoization is unchanged: a cached value never reaches the executor, and concurrent callers
with the same arguments share one `DeferredCompute`, whether it is queued or running. A
blocking caller waits for it through [`await_deferred`](@ref DynamicObjects.await_deferred);
when the executor runs the compute synchronously, the call returns the value without waiting.
`@fresh` calls (declaration- or call-site) bypass the cache, its in-flight latch and hence
the executor — except a job queue's [`QueueExecutor`](@ref DynamicObjects.QueueExecutor)
(`@queued`), which admits each fresh computation too, as a
[`QueuedCall`](@ref DynamicObjects.QueuedCall) the caller waits for. See
[`DeferredCompute`](@ref) for the executor contract.
"""
property_executor(o, ::Val) = nothing

"""
    DynamicObjects.await_deferred(wait, executor)

Wraps every blocking wait of a call that carries `executor` (any call of a property whose
[`property_executor`](@ref DynamicObjects.property_executor) returns it, or a
[`memoize!`](@ref) call with `fetch=Deferred(executor)`), including a blocking `fetch` of a
[`Pending`](@ref) such a call returned. For a property with a
declared executor that is every blocking wait on it: a caller waiting for the compute it
handed to the executor, and a caller that finds the computation already queued or running.
Waits that would not block (the value or failure is already recorded) do not call it.

`wait()` blocks the calling task until the computation settles and returns its value or
throws its failure. The default just calls `wait()`. An executor's owner overloads it for
its executor type to learn when a task starts and stops blocking, for example to give a
job's runner slot back while that job waits:

```julia
function DynamicObjects.await_deferred(wait, q::JobQueue)
    release_slot!(q)
    try
        wait()
    finally
        reacquire_slot!(q)
    end
end
```

An overload must call `wait()` exactly once, on the calling task, and return its result.
"""
await_deferred(wait, executor) = wait()

"""
    DynamicObjects.property_settled(o, ::Val{name}, value, args...; kwargs...)

Settlement hook of memoized property `name`. DO calls it each time a computation of the
property stores its result in memory: the body ran, or an explicit `@cached` / `@mmap` entry
was read from disk. `value` is the stored value; for an indexed property, `args` and `kwargs`
are the call's. The default does nothing.

Define it as an ordinary method, or as a member method in the struct body, where sibling
names read as they do in a property body:

```julia
@dynamicstruct struct Table
    root::String
    subscriptions::KeySubscriptions
    runs = TrackedDirectory(root)
    snapshot = build_snapshot(runs)
    DynamicObjects.property_settled(__self__, ::Val{:snapshot}, value) =
        foreach(key -> invalidate_key!(subscriptions, key), value.changed_keys)
end
```

It runs once per stored value: after the store, after every caller waiting for that
computation has been released, outside every cache lock, on the task that ran the
computation, which returns only after the hook does. Reading the property inside the hook
returns `value` unless something dropped it meanwhile. It does not run for a cache hit, for a
caller that waited for the computation, for a failed computation, for a `@fresh` call (it
stores nothing), for a computation an invalidation retracted while it ran (it stores nothing
either), or for a value seeded by a constructor, `remake` or `clear_mem_caches!`. A
governed host's automatic storage, which may swap the stored value for its persisted copy or
reload it later, does not call it either. A throwing hook is logged with its backtrace; the
value stays stored and is returned to the caller.

`o` is the object whose read ran the computation: a `remount` view when one did. A view
whose computation reads request context reports its own value.

Send notifications from this hook. While the property body runs, the cache has yet
to store the value and the computation can still fail. A blocking read that would
make the computing task wait for itself reports a cycle through `PropertyComputationError`.
Keep the hook short and start heavy work on another task. Unlike `BackgroundCache`'s `on_settle`
there is no `old` value, because a dropped value is gone before its replacement is computed:
carry whatever a consumer compares in the value itself.
"""
property_settled(@nospecialize(o), @nospecialize(name::Val), @nospecialize(value), @nospecialize(args...)) = nothing
# The same default for a call with keywords. Written out, because Julia compiles the method it
# generates for `; kwargs...` once per set of keyword types.
Core.kwcall(@nospecialize(kwargs::NamedTuple), ::typeof(property_settled), @nospecialize(o),
            @nospecialize(name::Val), @nospecialize(value), @nospecialize(args...)) = nothing

# A compute closure that reports what it stores to `property_settled`.
# `_run_cache_compute!` calls `_settled!` only when this computation stored its value.
# `local_value` (a `Ref`, else `nothing`) holds the requester's own value of an opaque
# remount computation that read request context: it is stored view-locally while the
# shared computation fails, and is reported from `_failed!` once the failure is recorded.
struct _Settling{F,O,A<:Tuple,K<:NamedTuple,L<:Union{Nothing,Base.RefValue{Any}}} <: Function
    f::F
    o::O
    name::Symbol
    args::A
    kwargs::K
    local_value::L
end
_Settling(f, o, name::Symbol, args::Tuple=(), kwargs::NamedTuple=(;)) =
    _Settling(f, o, name, args, kwargs, nothing)
function (s::_Settling)(status)
    _register_parent_reader!(s.o)
    s.f(status)
end

Base.@nospecializeinfer _settled!(@nospecialize(f), @nospecialize(value)) = nothing
Base.@nospecializeinfer _settled!(@nospecialize(s::_Settling), @nospecialize(value)) =
    _property_settled!(s.o, s.name, value, s.args, s.kwargs)
_failed!(@nospecialize(f)) = nothing
_failed!(@nospecialize(s::_Settling)) = _settled_local!(s, s.local_value)
# A producer that mirrors another process's node owns its terminal progress state.
_finish_compute_status!(@nospecialize(f), status) = _finalize_substatus!(status)
_fail_compute_status!(@nospecialize(f), status, err) = _fail_substatus!(status, err)
_finish_compute_status!(@nospecialize(s::_Settling), status) = _finish_compute_status!(s.f, status)
_fail_compute_status!(@nospecialize(s::_Settling), status, err) = _fail_compute_status!(s.f, status, err)
_settled_local!(s::_Settling, ::Nothing) = nothing
function _settled_local!(s::_Settling, local_value::Base.RefValue{Any})
    value = local_value[]
    value === _missing_sentinel || _property_settled!(s.o, s.name, value, s.args, s.kwargs)
    nothing
end

# Compiled once: only a hook that applies is compiled for the types it is called with.
# `Core.kwcall`, because `; kwargs...` compiles a `merge` for each set of keyword types.
Base.@nospecializeinfer function _property_settled!(@nospecialize(o), name::Symbol, @nospecialize(value),
                                                      @nospecialize(args::Tuple), @nospecialize(kwargs::NamedTuple))
    try
        nfields(kwargs) == 0 ? property_settled(o, Val(name), value, args...) :
            Core.kwcall(kwargs, property_settled, o, Val(name), value, args...)
    catch e
        @error "property_settled hook threw; the computed value stays stored" type = typeof(o) property = name exception = (e, catch_backtrace())
    end
    nothing
end

# Internal selectors whose compute starts through `executor`, chosen for a call of a
# property with a declared executor: `_DeferredSelect` applies the caller's asynchronous
# selector to the handle (`identity` for a poll), `_BlockingDeferred` blocks for the value
# in place of `Base.fetch`.
struct _DeferredSelect{E,F}
    executor::E
    select::F
end
(sel::_DeferredSelect)(x) = sel.select(x)
struct _BlockingDeferred{E}
    executor::E
end
const _ExecutorSelector = Union{Deferred,_DeferredSelect,_BlockingDeferred}

_is_blocking(fetch) = fetch === Base.fetch || fetch isa _BlockingDeferred
_selector_executor(sel::_ExecutorSelector) = sel.executor
_selector_executor(_) = nothing
# The blocking form of a selector (an opaque remount guard reads values, never handles).
_blocking_selector(sel::_ExecutorSelector) = _BlockingDeferred(sel.executor)
_blocking_selector(_) = Base.fetch

# The selector a call of property `name` runs with: a caller's executor selector as is;
# otherwise the declared `property_executor`, if any, starts the compute.
_declared_fetch(fetch, o, name::Val) = _declared_fetch(property_executor(o, name), fetch)
_declared_fetch(::Nothing, fetch) = fetch
_declared_fetch(executor, fetch) = _executor_fetch(executor, fetch)
_executor_fetch(executor, fetch::_ExecutorSelector) = fetch
_executor_fetch(executor, ::typeof(Base.fetch)) = _BlockingDeferred(executor)
_executor_fetch(executor, fetch) = _DeferredSelect(executor, fetch)

_start_compute(::Nothing, d::DeferredCompute) = (Threads.@spawn run!(d); nothing)
_start_compute(executor, d::DeferredCompute) = (executor(d); nothing)

# Singleton sentinel so a single `get` lookup distinguishes "key absent" from
# "key present with value === nothing" without allowing collision with any
# user-stored value.
struct _Missing end
const _missing_sentinel = _Missing()

include("wait_observers.jl")
include("compute_trace.jl")

include("job_queue.jl")

_drop_order!(::AbstractThreadsafeDict, key) = nothing

Base.pop!(c::AbstractThreadsafeDict, key) = begin
    lock(c.lock) do
        haskey(c.status, key) && pop!(c.status, key)
        _drop_order!(c, key)
        pop!(c.cache, key)
    end
end
Base.delete!(c::AbstractThreadsafeDict, key) = begin
    lock(c.lock) do
        delete!(c.status, key)
        _retract!(c.computing, key)
        delete!(c.errors, key)
        _drop_order!(c, key)
        delete!(c.cache, key)
    end
    c
end

"""
    getstatus(ip::IndexableProperty, indices...; kwargs...)
    getstatus(ip::IndexableProperty, call::PropertyCall)

Return the status object associated with an in-flight computation for the given
key, or `nothing` if no status exists (computation not started, already finished,
or no `__substatus__` defined).

Only meaningful for `IndexableProperty` backed by a `ThreadsafeDict`.
"""
getstatus(ip::IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict}, indices...; kwargs...) = begin
    lock(ip.cache.lock) do
        get(ip.cache.status, _memo_key(_property_call(indices, (; kwargs...))), nothing)
    end
end
getstatus(::IndexableProperty, indices...; kwargs...) = nothing

# `cancel!` / `cancel_all!` were removed (2026-07): interrupting a running compute required
# the retained compute Task, which we no longer keep — the value lands in `cache`
# and failures in `errors`, so the Task carries nothing. There is no cooperative-cancellation
# replacement; cancellation is not a supported operation.

"""
    invalidate!(ip::IndexableProperty, indices...; kwargs...)
    invalidate!(ip::IndexableProperty, call::PropertyCall)

Drop exactly one indexed-property cache entry — the in-memory value (plus any
in-flight latch, recorded error, and status node) and the on-disk payload
(`@cached` / `@mmap` / auto-materialized) — for the key
`(indices, (;kwargs...))`. Sibling entries are untouched. The next access
recomputes and re-caches.

This is the same primitive `fetchindex(...; force=true)` runs before
recomputing, also reachable as `@clear_cache! obj.prop(indices...)`.

In-flight semantics (there is no cancellation — DynamicObjects retains no
compute handle): invalidating while a compute runs does not stop it, and its
caller gets its value: the read that started it, whether it ran inline or
through an executor such as a `@queued` property's job queue (a poll's
`Pending` excepted). But the value may derive from what was invalidated, so
the compute stores nothing — no memory value, no `@cached`/`@mmap` entry, no
automatic entry. Blocking waiters and a [`Pending`](@ref) handle taken before
re-resolve: they wait for a compute started since, or start one. They do so at
the invalidation, not when the invalidated compute ends, so one that never
finishes holds up nobody but its own caller. So a re-access
after `invalidate!`, and `force=true`, always serve a post-invalidation value.
This holds wherever the invalidation is issued from, including the body of a
computation of the same object.
"""
invalidate!(ip::IndexableProperty, indices...; kwargs...) =
    _invalidate_entry!(ip.o, name(ip), _property_call(indices, (; kwargs...)), ip.cache)

# An unread property may have files and worker entries but no local wrapper yet.
function _invalidate_entry!(o, name, call::PropertyCall, cache)
    _with_worker_invalidation(o) do address
        traced = _trace_scope() !== nothing
        held = false
        if cache !== nothing
            key = _memo_key(call)
            held = traced && lock(() -> haskey(cache.cache, key) || haskey(cache.errors, key), cache.lock)
            maybepop!(cache, key)
        end
        on_disk = _remove_disk_entry!(o, name, call.args...; call.kwargs...)
        traced && _trace_invalidation!(:invalidate!, o, held || on_disk ? (name,) : (), (call.args, call.kwargs))
        _forward_entry_invalidation(address, name, call.args, call.kwargs)
        nothing
    end
end

# Remove one entry's disk payload (explicit `@cached`/`@mmap` or automatic) and
# its automatic-materialization metadata, if present. Returns whether a payload was removed.
function _remove_disk_entry!(o, name::Symbol, indices...; kwargs...)
    path = get_cache_path(o, name, indices...; kwargs...)
    removed = isfile(path)
    removed && rm(path; force=true)
    metadata_path = _automatic_materialization_path(path)
    rm(metadata_path; force=true)
    removed
end

# --- Stale-while-revalidate background cache -------------------------------------------
#
# A standalone keyed cache for values refreshed from slow external sources (remote
# APIs, filesystem scans). Deliberately NOT built on `ThreadsafeDict`: that machinery
# is compute-at-most-once with blocking waiters / `Pending` handles and rethrown
# failures, while this contract is serve-stale-never-block with logged failures —
# sharing the implementation would couple two different policies.

"""
    BackgroundCache{K,V}(build; ttl, unbuilt, maxsize=0, backoff_base=1.0, backoff_max=60.0, on_settle=(key, old, new) -> nothing)
    BackgroundCache{K,V}(build_many; batch, ttl, unbuilt, maxsize=0, backoff_base=1.0, backoff_max=60.0, on_settle=(key, old, new) -> nothing)

Keyed stale-while-revalidate cache.

Reads (`c[key]`) never block and never throw for cache reasons:

- a fresh value (settled less than `ttl` seconds ago) is returned as is;
- a stale value is returned immediately while a background refresh is kicked
  off — at most one refresh per key is ever in flight, so concurrent readers of
  a stale key share it;
- a key with no settled value reads as `unbuilt` (declared at construction —
  there is no default) while its first build runs in the background.

A refresh that throws keeps the previous value (or `unbuilt`), logs an error
with a backtrace, and gates the key behind an exponential backoff
(`backoff_base * 2^(n-1)` seconds after the `n`th consecutive failure, capped
at `backoff_max`): reads during the gate serve the old value without kicking
another refresh. A success clears the failure count.

With `maxsize > 0` the cache holds at most `maxsize` settled entries; storing
past the bound evicts settled keys with the oldest settle time first (an
`O(n)` scan — this is a small policy cache, not a store). `ttl=Inf` never goes
stale; `ttl=0` revalidates on every idle read.

By default `build(key)::V` builds one key per background task. Pass `batch=N`
(a positive integer) to refresh up to `N` wanted keys with one call instead:
the first positional argument is then `build_many(keys::Vector{K})::AbstractDict`,
one background drain task per cache feeds it batches of at most `N` keys, and
each key in a batch settles (or fails with backoff) individually. A thrown
batch call fails every key in that batch; a key missing from the returned dict
— or holding a value that is not a `V` — fails that key alone while present
keys still settle. Extra keys in the result are ignored.

After each successful store — once per settled key in batch mode too — the
cache invokes `on_settle(key, old, new)` outside the lock, so a re-entrant
read inside the callback observes the new value. `old` is the previously
settled value, or `unbuilt` when the key had none (first build,
post-`invalidate!`, or eviction). Failures never invoke it. It fires even when
`new == old` — compare them to skip unchanged values. A throwing callback is
logged with its key and backtrace and never breaks the refresh or the drain.
The refresh stays in flight until the callback returns: reads of that key
meanwhile, the callback's own included, serve the new value without kicking
another refresh, even at `ttl=0`. Callbacks for one key therefore never
overlap.

Every background refresh task, and the batch drain before each claim, yields
to the scheduler, so a refresh storm (say, other tasks that re-request each key
as it settles at `ttl=0`) wastes builds but never starves the other tasks,
timers or I/O on its thread.

Timestamps use the monotonic clock. Treat returned values (including `unbuilt`)
as read-only, and likewise the `old`/`new` values handed to `on_settle`.
See also [`invalidate!`](@ref).
"""
struct BackgroundCache{K,V,F,S}
    lock::ReentrantLock
    values::Dict{K,V}
    stamps::Dict{K,UInt64}
    refreshing::Set{K}
    failures::Dict{K,Int}
    not_before::Dict{K,UInt64}
    build::F
    on_settle::S
    ttl_ns::UInt64
    unbuilt::V
    maxsize::Int
    backoff_base::Float64
    backoff_max::Float64
    batched::Bool
    batch_size::Int
    pending::Vector{K}
    batch_running::Ref{Bool}
    function BackgroundCache{K,V}(build::F; ttl::Real, unbuilt::V, maxsize::Integer=0,
                                  backoff_base::Real=1.0, backoff_max::Real=60.0,
                                  batch::Union{Nothing,Integer}=nothing,
                                  on_settle=(key, old, new) -> nothing) where {K,V,F}
        ttl >= 0 || throw(ArgumentError("BackgroundCache ttl must be non-negative or Inf, got $ttl"))
        maxsize >= 0 || throw(ArgumentError("BackgroundCache maxsize must be non-negative, got $maxsize"))
        backoff_base >= 0 || throw(ArgumentError("BackgroundCache backoff_base must be non-negative, got $backoff_base"))
        backoff_max >= 0 || throw(ArgumentError("BackgroundCache backoff_max must be non-negative, got $backoff_max"))
        if batch !== nothing
            batch >= 1 || throw(ArgumentError("BackgroundCache batch must be a positive integer, got $batch"))
        end
        ttl_ns = isinf(ttl) ? typemax(UInt64) : round(UInt64, Float64(ttl) * 1e9)
        S = typeof(on_settle)
        new{K,V,F,S}(ReentrantLock(), Dict{K,V}(), Dict{K,UInt64}(), Set{K}(),
                     Dict{K,Int}(), Dict{K,UInt64}(), build, on_settle, ttl_ns, unbuilt,
                     Int(maxsize), Float64(backoff_base), Float64(backoff_max),
                     batch !== nothing, batch === nothing ? 1 : Int(batch),
                     K[], Ref(false))
    end
end

Base.show(io::IO, c::BackgroundCache{K,V}) where {K,V} = lock(c.lock) do
    print(io, "BackgroundCache{", K, ",", V, "}(", length(c.values), " settled, ",
          length(c.refreshing), " refreshing)")
end

_backoff_ns(c::BackgroundCache, n::Int) = begin
    delay = min(c.backoff_base * 2.0^(n - 1), c.backoff_max)
    isfinite(delay) ? round(UInt64, delay * 1e9) : typemax(UInt64)
end

# End `key`'s refresh as failed and back off before the next. Returns the number of
# failures in a row. The caller holds `c.lock`.
function _note_swr_failure!(c::BackgroundCache, key)
    delete!(c.refreshing, key)
    n = c.failures[key] = get(c.failures, key, 0) + 1
    c.not_before[key] = time_ns() + _backoff_ns(c, n)
    n
end

# Drop every settled/gate record for `key`. The in-flight marker is owned by the
# refresh task and is never cleared here. Call under `c.lock`.
function _drop_swr_key!(c::BackgroundCache, key)
    delete!(c.values, key)
    delete!(c.stamps, key)
    delete!(c.failures, key)
    delete!(c.not_before, key)
    nothing
end

# Evict stalest-settled keys until within `maxsize`. Call under `c.lock`.
function _enforce_swr_bound!(c::BackgroundCache)
    c.maxsize <= 0 && return nothing
    while length(c.values) > c.maxsize
        oldest = first(keys(c.values))
        oldest_t = c.stamps[oldest]
        for k in keys(c.values)
            t = c.stamps[k]
            if t < oldest_t
                oldest = k
                oldest_t = t
            end
        end
        _drop_swr_key!(c, oldest)
    end
    nothing
end

# Invoke the settle callback OUTSIDE the lock, after the value is published —
# a re-entrant read inside the callback observes the new value. A throwing
# callback is logged, never rethrown: the store already succeeded.
function _notify_swr_settle!(c::BackgroundCache{K,V}, key::K, old::V, new::V) where {K,V}
    try
        c.on_settle(key, old, new)
    catch e
        @error "BackgroundCache on_settle callback failed" key = key exception = (e, catch_backtrace())
    end
    nothing
end

# Publish a built value, then notify the settle callback. The key's in-flight
# marker is released only once the callback returns: until then reads — the
# callback's own re-entrant read included — serve the new value and kick
# nothing, even at `ttl=0`, where a callback that re-reads its key would
# otherwise rebuild it forever.
function _settle_swr_key!(c::BackgroundCache{K,V}, key::K, v::V) where {K,V}
    old = lock(c.lock) do
        prev = get(c.values, key, c.unbuilt)
        c.values[key] = v
        c.stamps[key] = time_ns()
        delete!(c.failures, key)
        delete!(c.not_before, key)
        _enforce_swr_bound!(c)
        prev
    end
    try
        _notify_swr_settle!(c, key, old, v)
    finally
        lock(c.lock) do
            delete!(c.refreshing, key)
        end
    end
    nothing
end

# Run one refresh to completion: build OUTSIDE the lock, then settle (or, on
# any failure, gate behind backoff and log with a backtrace — never rethrow, so
# the background task carries nothing out).
function _run_swr_refresh!(c::BackgroundCache{K,V}, key::K) where {K,V}
    try
        _settle_swr_key!(c, key, c.build(key)::V)
    catch e
        n = lock(() -> _note_swr_failure!(c, key), c.lock)
        @error "BackgroundCache refresh failed; keeping the previous value" key = key attempt = n exception = (e, catch_backtrace())
    end
    nothing
end

# Every background refresh unit (this task, each drain iteration) yields before
# building. A task started from another task's exit never polls libuv, so a
# chain of refreshes that each kick the next — e.g. an `on_settle` feedback
# loop at `ttl=0` — would otherwise keep the run queue non-empty forever and
# starve its thread's timers, I/O and other tasks. The resumed yield processes
# pending events, so such a storm costs CPU, never the thread.
function _kick_swr_refresh!(c::BackgroundCache{K,V}, key::K) where {K,V}
    errormonitor(Threads.@spawn begin
        yield()
        _run_swr_refresh!(c, key)
    end)
    nothing
end

# Mark `key` wanted by the batch drain, starting the drain when idle. The
# caller has already pushed `key` to `refreshing`. Call under `c.lock`; returns
# `:settled` when a drain is already running (the key rides it) or `:batch_kick`
# when the caller must spawn one outside the lock.
function _enqueue_swr_batch!(c::BackgroundCache{K,V}, key::K) where {K,V}
    push!(c.pending, key)
    c.batch_running[] && return :settled
    c.batch_running[] = true
    :batch_kick
end

function _kick_swr_batch_drain!(c::BackgroundCache)
    errormonitor(Threads.@spawn _run_swr_batch_drain!(c))
    nothing
end

# Drain loop: exactly one runs per cache at a time (guarded by `batch_running`
# under the lock). Each iteration claims up to `batch_size` wanted keys and
# feeds them to one `build_many` call; keys arriving mid-build ride the next
# iteration. Exits (clearing the flag) only on an empty queue observed under
# the lock, so no wakeup is lost: an enqueue after the check finds the flag
# clear and spawns the successor. Yields before every claim (see
# `_kick_swr_refresh!`): a drain kept busy by its own settles never pins its
# thread, and same-thread readers get to enqueue before the next claim.
function _run_swr_batch_drain!(c::BackgroundCache{K,V}) where {K,V}
    while true
        yield()
        batch_keys = lock(c.lock) do
            if isempty(c.pending)
                c.batch_running[] = false
                return nothing
            end
            splice!(c.pending, 1:min(c.batch_size, length(c.pending)))
        end
        batch_keys === nothing && return nothing
        _run_swr_batch!(c, batch_keys)
    end
end

# Run one batch build to completion: build OUTSIDE the lock, then settle each
# key individually, notifying the settle callback per settled key (or, on any
# failure, gate behind backoff and log with a backtrace — never rethrow, so
# the background task carries nothing out). A thrown call fails every key in
# the batch but logs once for the whole batch (one exception/backtrace shared
# by every key); a key missing from the result (or holding a non-`V` value)
# fails that key alone and logs per key. The builder gets a copy of the
# claimed keys, so a builder that mutates its input cannot strand keys in
# `refreshing`.
function _run_swr_batch!(c::BackgroundCache{K,V}, batch_keys::Vector{K}) where {K,V}
    local results
    try
        results = c.build(copy(batch_keys))::AbstractDict
    catch e
        bt = catch_backtrace()
        attempts = lock(() -> Dict{K,Int}(k => _note_swr_failure!(c, k) for k in batch_keys), c.lock)
        # One record for the whole batch: a thrown call is a single failure
        # event, so every key shares one exception/backtrace. (Per-key records
        # stay for keys missing from, or mistyped in, a successful result.)
        @error "BackgroundCache batch refresh failed; keeping the previous values" batch_size = length(batch_keys) keys = batch_keys attempts = attempts exception = (e, bt)
        return nothing
    end
    for k in batch_keys
        try
            _settle_swr_key!(c, k, results[k]::V)
        catch e
            bt = catch_backtrace()
            n = lock(() -> _note_swr_failure!(c, k), c.lock)
            @error "BackgroundCache batch refresh failed; keeping the previous value" key = k attempt = n exception = (e, bt)
        end
    end
    nothing
end

function Base.getindex(c::BackgroundCache{K,V}, key::K) where {K,V}
    outcome = lock(c.lock) do
        # Sampled under the lock: a timestamp taken before the lock can
        # predate a stamp published under it, and the staleness subtraction
        # below would underflow (UInt64) into a spurious stale plus a
        # phantom kick.
        now = time_ns()
        v = get(c.values, key, _missing_sentinel)
        if v === _missing_sentinel
            # The backoff gate applies before the first build too: without it a
            # failing build would re-kick on every read instead of backing off.
            if key in c.refreshing || now < get(c.not_before, key, UInt64(0))
                return (:settled, c.unbuilt)
            end
            push!(c.refreshing, key)
            c.batched && return (_enqueue_swr_batch!(c, key), c.unbuilt)
            return (:kick, c.unbuilt)
        end
        # A missing stamp (impossible by construction — stamps track values at
        # every writer) reads as infinitely old rather than throwing: the read
        # path stays total and the refresh re-settles the key. A stamp newer
        # than `now` reads as just-settled, never stale: with `now` sampled
        # under this same lock that ordering only arises via clock weirdness,
        # and the subtraction would underflow into a phantom kick.
        if haskey(c.stamps, key)
            stamp = c.stamps[key]
            (stamp > now || now - stamp < c.ttl_ns) && return (:settled, v)
        end
        if key in c.refreshing || now < get(c.not_before, key, UInt64(0))
            return (:settled, v)
        end
        push!(c.refreshing, key)
        c.batched && return (_enqueue_swr_batch!(c, key), v)
        (:kick, v)
    end
    outcome[1] === :kick && _kick_swr_refresh!(c, key)
    outcome[1] === :batch_kick && _kick_swr_batch_drain!(c)
    outcome[2]
end

"""
    invalidate!(c::BackgroundCache, key)

Drop the settled value (and any failure/backoff record) for `key`; the next
read serves the cache's `unbuilt` value and kicks a fresh background build. A
refresh already in flight is not stopped — its value still lands.
"""
function invalidate!(c::BackgroundCache{K,V}, key::K) where {K,V}
    lock(c.lock) do
        _drop_swr_key!(c, key)
    end
    nothing
end

"""
    fetchindex(callback, ip, indices...; force=false, retry_failed=force, kwargs...)
    fetchindex(callback, ip, call::PropertyCall; force=false, retry_failed=force)

Request an indexed property without blocking. The callback receives
`(result, status)`: `result` is a [`Pending`](@ref) handle while work is in flight,
or the completed value; `status` is its progress node or `nothing`.
Calling `fetch` on the handle blocks and rethrows a computation failure.

A failure recorded by an earlier computation is thrown again by default
(`retry_failed=false`), so repeated polls do not restart failing work;
`retry_failed=true` computes it afresh. A [`ComputeAbandoned`](@ref), and a
failure caused by one, is never thrown again: the next request computes afresh.

`force=true` first calls [`invalidate!`](@ref) for the requested entry, removing
its memory and disk value. See that function for in-flight behavior.

Every other keyword is the property's own. Pass a [`PropertyCall`](@ref) when the property
has one named `force` or `retry_failed`, or when the keywords come from elsewhere.
"""
function fetchindex(fetch, ip::IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict}, indices...;
                    force=false, retry_failed=force, kwargs...)
    call = _property_call(indices, (; kwargs...))
    force && invalidate!(ip, call)
    rv = _memoize_linked!(nothing, ip, call; fetch=identity, retry_failed)
    fetch(rv, getstatus(ip, call))
end
# A wrapper over a plain dictionary has neither handles nor progress nodes: the value itself.
function fetchindex(fetch, ip::IndexableProperty, indices...; force=false, retry_failed=force, kwargs...)
    call = _property_call(indices, (; kwargs...))
    force && maybepop!(ip.cache, _memo_key(call))
    _memoize_linked!(nothing, ip, call; retry_failed)
end

"""
    fetchindex!(callback, ip, indices...; fetch=Base.fetch, force=false, retry_failed, kwargs...)
    fetchindex!(callback, ip, call::PropertyCall; fetch=Base.fetch, force=false, retry_failed)

In-place variant of [`fetchindex`](@ref). When `callback` is `nothing`, this is
`memoize!(ip, indices...; fetch, retry_failed, kwargs...)`, after
[`invalidate!`](@ref) with `force=true` — useful for sites that opt out of the
two-phase fetch dance without changing call shape.

When `callback` is a `Treebars.ProgressNode`, the call blocks for the value. It
computes inline on the caller's task, as a plain call does, and attaches the
computation's node under `callback`, where it stays once finished; a documented
cache hit attaches the entry's node noted "(cached)". With `fetch=identity`
it polls instead and returns a [`Pending`](@ref) while the computation runs.
[`fetchproperty!`](@ref) with a progress node is the blocking form for a bare
property; `@fetch!` and `@progress` thread their reads through both.

`retry_failed` defaults to `force` with a progress node, as for `fetchindex`, and to `true`
with `nothing`, as for `memoize!`. Every keyword other than these three is the property's
own. Pass a [`PropertyCall`](@ref) when the property has one of these names itself, or when
the keywords come from elsewhere.
"""
function fetchindex!(::Nothing, ip, indices...; fetch=Base.fetch, force=false, retry_failed=true, kwargs...)
    call = _property_call(indices, (; kwargs...))
    force && invalidate!(ip, call)
    memoize!(ip, call; fetch, retry_failed)
end

"""
    fetchproperty(fetch, o, name::Symbol; retry_failed=false)

Like [`fetchindex`](@ref) but for bare (non-indexed) properties. Triggers
computation via the `PropertyCache` and calls `fetch(rv, status)` where `rv`
is a [`Pending`](@ref) handle (the compute is still in flight — `fetch` it to
block for the value) or the already-computed result, and `status` is the
substatus object or `nothing`.

As with `fetchindex`, a failure recorded by an earlier computation is thrown
again, so repeated polls do not restart failing work; `retry_failed=true`
computes it afresh, as an ordinary read `o.name` does.

Fixed fields, indexed property wrappers and objects without an
`AbstractThreadsafeDict` cache pass the value directly to `fetch` with no status.
"""
fetchproperty(fetch, o, name::Symbol; retry_failed=false) = begin
    if !(hasfield(typeof(o), :cache) && getfield(o, :cache) isa PropertyCache)
        return fetch(getproperty(o, name), nothing)
    end
    if _reads_field(o, name)
        return fetch(getfield(o, name), nothing)
    end
    pc = getfield(o, :cache)
    c = pc.cache
    if !(c isa AbstractThreadsafeDict) || is_indexed_property(o, name)
        return fetch(getproperty(o, name), nothing)
    end
    if c isa MountedThreadsafeDict && (c.probe !== nothing || name in c.opaque)
        return _mounted_fetchproperty(fetch, c, o, name; retry_failed)
    end
    substatus_f = _bare_substatus_f(o, name)
    rv = get!(_bare_compute(o, name), c, name; substatus=substatus_f, fetch=identity, retry_failed)
    s = lock(c.lock) do; get(c.status, name, nothing); end
    fetch(rv, s)
end

"""
    fetchproperty!(callback, o, name::Symbol)

In-place variant of [`fetchproperty`](@ref). When `callback` is `nothing`,
falls through to `getproperty(o, name)`.
"""
fetchproperty!(::Nothing, o, name::Symbol) = getproperty(o, name)

# ── Treebars-backed `fetch*!` (folded from the former weak-dep TreebarsExt;
# Treebars is now a hard dep, decision w0rn26 → A). The `::Treebars.ProgressNode`
# methods memoize AND mount the inner property's progress subtree under the
# threaded node; `fetch*!(::Nothing, …)` above are the progress-disabled
# degrade paths. ──

# In-memory cache hit rendering (decision 1it9aqq → reworked; supersedes the
# generic "read from memory cache" wrapper).
#
# `fetchindex`/`fetchproperty` follow the contract: the callback's `rv` is a
# `Pending` handle while the computation is in flight, and the VALUE once it is done.
# So at callback entry `!(rv isa Pending)` means the value was already in the
# in-memory cache — a hit. On a DOCUMENTED in-memory hit we KEEP the original
# node `s` and its ENTIRE sub-step subtree intact, and set ONLY the subtree
# ROOT's note to `progress_notes(:cached)` in place — so it renders e.g.
# "Compute subject data — (cached)" (carrying `s`'s own frozen ORIGINAL-compute
# duration) with all of `s`'s sub-steps rendering beneath it, unchanged. The note
# replaces a disk load's "from disk: …".
#
# In-place marking (vs. a new born-finished root with the children re-homed) is
# the correct mechanism here: `s` is SHARED per cache key (`getstatus` returns
# the same node to every status tree / poll). Re-homing `s`'s children into a new
# node would EMPTY `s.children`, so a second status tree hitting the same shared
# `s` would build a CHILDLESS "(cached)" node — exactly the collapsed-subtree bug
# this corrects. Marking `s` itself keeps the one shared subtree intact for all
# trees, preserves children's (immutable) parent pointers, and mirrors
# `_report_disk_load!` above, which already mutates the shared `s`'s display state
# in place. Because `s` is shared and a hit can come from a background task, the
# note is a `TreebarNote`, rendered in each viewer's page language.
#
# UNDOCUMENTED hit (`s.impl.description` empty): no note — `s` stays a bare
# wrapper the renderer inlines away. Running (`rv isa Pending`) and no-substatus
# (`s === nothing`): no note. All four paths then attach `s` via `add_child!`
# (idempotent on the `ThreadsafeSet`; no-op on `nothing`).
function _attach_fetched!(status::Treebars.ProgressNode, rv, s)
    if !(rv isa Pending) && !isnothing(s) && !isempty(s.impl.description)
        _mark_cached!(s)                   # documented in-memory hit → note the root in place
    end
    Treebars.add_child!(status, s)         # keep/attach the subtree root (no-op on `nothing`)
    nothing
end

# Set `s`'s note to the cached marker. Repeat polls (web routes poll the tree repeatedly and
# re-fetch the same shared `s`) set the same note again. `s` is finished/frozen on a hit,
# so the visible duration stays the frozen original-compute time.
_mark_cached!(s::Treebars.ProgressNode) = (Treebars.update_progress!(s, progress_notes(:cached)); nothing)

fetchindex!(status::Treebars.ProgressNode, ip, indices...; fetch=Base.fetch, kwargs...) =
    fetchindex(ip, indices...; kwargs...) do rv, s
        _attach_fetched!(status, rv, s)
        fetch(rv)
    end
# A blocking read computes inline, on the reader's task, as a plain read does: a
# computation run on a spawned task while the reader waits for it would deadlock on any
# lock the reader holds (todo `1o2uih6`). A poll (`fetch=identity`) still starts it in the
# background and returns a `Pending`.
function fetchindex!(status::Treebars.ProgressNode, ip::IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict},
                     indices...; fetch=Base.fetch, force=false, retry_failed=force, kwargs...)
    call = _property_call(indices, (; kwargs...))
    _is_blocking(fetch) || return invoke(fetchindex!, Tuple{Treebars.ProgressNode,Any,Vararg{Any}},
                                         status, ip, call; fetch, force, retry_failed)
    force && invalidate!(ip, call)
    _memoize_linked!(_Attached(status), ip, call; fetch, retry_failed)
end

fetchproperty!(status::Treebars.ProgressNode, o, name::Symbol) =
    _is_dynamic_object(o) ? _getorcompute_linked(o, name, _Attached(status)) : getproperty(o, name)

maybepop!(c::AbstractDict, key) = haskey(c, key) && pop!(c, key)
maybepop!(c::AbstractThreadsafeDict, key) = begin
    lock(c.lock) do
        maybepop!(c.cache, key)
        _retract!(c.computing, key)
        maybepop!(c.errors, key)
        maybepop!(c.status, key)
        _drop_order!(c, key)
    end
end

# Subcache factory for indexed-property dicts — the cache is always a
# `ThreadsafeDict`. The owner lets a mounted wrapper rebuild nested child views
# with the CURRENT parent.
subcache(::PropertyCache{<:AbstractThreadsafeDict}, owner, ::Val) = ThreadsafeDict()
function subcache(pc::PropertyCache{<:MountedThreadsafeDict}, owner, ::Val{name}) where {name}
    mounted = pc.cache
    source_ip = getproperty(mounted.source, name)
    source_ip isa IndexableProperty || error(
        "remount: intrinsic indexed property `$name` did not resolve to an IndexableProperty on the retained source")
    name in mounted.opaque && return _OpaqueSubcache(mounted.namespace, name, owner,
        mounted.refusing ? source_ip.cache : _ns_subcache(mounted.namespace, name), ThreadsafeDict())
    # A nested child's key is resolved on first access: by `_inline_child` on the
    # source, or by the view's own constructor call (`_adopt_source_child`).
    name in mounted.invalidated && return ThreadsafeDict()
    source_ip.cache
end

include("persistent_stores.jl")

# --- entries / cached_entries for IndexableProperty ---

const _Entry = NamedTuple{(:key, :state, :status, :value), Tuple{Any, Symbol, Any, Any}}

"""
    entries(ip::IndexableProperty)

Return a vector of `(; key, state, status, value)` for all entries in a
`ThreadsafeDict`-backed `IndexableProperty`. `state` is one of `:running`,
`:failed`, or `:done`. `value` is the cached result (for `:done`), a `Pending`
handle (for `:running`), or the captured exception (for `:failed`). `status` is
the substatus object or `nothing`.
"""
entries(ip::IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict}) =
    _Entry[(; key=_plain_key(e.key), e.state, e.status, e.value) for e in _raw_entries(ip)]
# The entries keyed as the subcache stores them (`_MemoKey`s).
function _raw_entries(ip::IndexableProperty{N,<:Any,<:AbstractThreadsafeDict}) where {N}
    result = _Entry[]
    c = ip.cache
    executor = property_executor(ip.o, Val(N))
    lock(c.lock) do
        for (k, v) in c.cache
            push!(result, (; key=k, state=:done, status=nothing, value=v))
        end
        for (k, _cnd) in c.computing
            haskey(c.cache, k) && continue
            push!(result, (; key=k, state=:running, status=get(c.status, k, nothing), value=Pending(c, k, nothing, executor, nothing, _cnd)))
        end
        for (k, e) in c.errors
            haskey(c.cache, k) && continue
            push!(result, (; key=k, state=:failed, status=get(c.status, k, nothing), value=e))
        end
    end
    result
end

"""
    cached_entries(ip::IndexableProperty)

Return a vector of `(key, value)` pairs for completed entries only.
"""
function cached_entries(ip::IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict})
    lock(ip.cache.lock) do
        Pair{Any,Any}[_plain_key(k) => v for (k, v) in ip.cache.cache]
    end
end
function cached_entries(ip::IndexableProperty)
    Pair{Any,Any}[_plain_key(k) => v for (k, v) in ip.cache]
end

# --- cache clearing ---

"""
    clear_mem_caches!(object)

Remove derived in-memory values while keeping disk files, constructor inputs,
and settled or in-flight `@state` values. A later read recomputes a derived value
or reloads its disk entry. Constructor overrides and mounted request context
are restored, so clearing does not change the object's inputs.

The object's own indexed wrappers stay attached and their subcaches are emptied
in place, so held handles and remount views observe subsequent computations and
clears. If a bare property returns another object's wrapper, clearing drops only
the cached reference. Derived child objects are dropped and recreated on demand.
Children still held elsewhere lose their cached reads of the cleared values.

Dropping derived values or recorded failures advances the object's version.
Holders invalidate what they derived from it on their next [`sync!`](@ref). To
free memory without that invalidation, use [`prune_mem_caches!`](@ref).

In-flight computations that were retracted cannot publish a value; their
original callers may still receive it and waiters resolve against the current
entry. The progress root is also dropped unless supplied as a constructor input.
Inside a computation, prefer a narrower property clear or `sync!`.
"""
function clear_mem_caches!(obj)
    _with_worker_invalidation(obj) do address
        _clear_mem_caches_local!(obj)
        _forward_invalidation(address, :clear_mem_caches!)
    end
end

function _clear_mem_caches_local!(obj)
    pc = getfield(obj, :cache)
    c = pc.cache
    state = _state_names(typeof(obj))
    held = _trace_scope() === nothing ? nothing : _trace_held(obj, state)
    # The object's indexed-property wrappers are kept, their subcaches emptied in place,
    # as `clear_cache!`/`sync!` do: a per-argument subcache outlives the
    # top-level entry through every alias — a mounted request view shares it by
    # design, a destructured handle holds it, and so does a waiter or `Pending`
    # of a computation the clear retracts — so a wrapper dropped here would
    # leave those holders on a detached subcache that later reads and clears
    # never reach. `@state` values (an indexed one's subcache too) are kept
    # untouched. So is a `@state` computation in flight: its initializer reads
    # no derived value, so nothing it computes is stale, and its caller already
    # holds the object it is about to store (a retracted computation would store
    # nothing, `_run_cache_compute!`). Everything kept is put back within the
    # same critical section, so no reader finds it missing, and each subcache
    # is then emptied under its own lock.
    inputs = _seed_names(pc)
    dropped, subcaches = lock(c.lock) do
        parts = _clear_parts(c)
        kept = [(cache, name, value) for (cache, _, _) in parts for (name, value) in cache
                if !(value isa Pending) && (name in state || _own_wrapper(obj, name, value))]
        running = [(status, computing, name, computing[name], get(status, name, nothing))
                   for (_, status, computing) in parts for name in state if haskey(computing, name)]
        subcaches = [(name, value.cache) for (_, name, value) in kept if !(name in state)]
        # What a holder may have derived from, or failed with: the values and
        # failures dropped here, except the inputs `_restore_seeds!` puts back and
        # DO's own `__…__` entries.
        dropped = Symbol[name for (cache, _, _) in parts for (name, value) in cache
                         if !(value isa Pending || name in state || name in inputs ||
                              _own_wrapper(obj, name, value) || _is_dunder(name))]
        append!(dropped, (name for (_, _, _, errors) in parts for name in keys(errors)
                          if !(name in state || _is_dunder(name))))
        empty!(c)
        for (cache, name, value) in kept
            cache[name] = value
        end
        for (status, computing, name, latch, node) in running
            computing[name] = latch
            node === nothing || (status[name] = node)
        end
        dropped, subcaches
    end
    for (name, subcache) in subcaches
        _holds_outcome(subcache) && !_is_dunder(name) && push!(dropped, name)
        empty!(subcache)
    end
    _restore_seeds!(pc)
    isempty(dropped) || _object_cleared!(obj, unique!(dropped))
    held === nothing || _trace_invalidation!(:clear_mem_caches!, obj, _trace_cleared(held, obj, state))
    nothing
end

# What a whole-object clear finds, for a compute trace: the names holding a value or a
# failure, and the indexed ones whose wrapper does (a clear empties those, except `@state` ones).
function _trace_held(obj, state)
    c = getfield(obj, :cache).cache
    entries, failed = lock(c.lock) do
        parts = _clear_parts(c)
        ([(name, value) for (cache, _, _) in parts for (name, value) in cache],
         Symbol[name for (_, _, _, errors) in parts for name in keys(errors)])
    end
    (union!(Set{Symbol}(first(e) for e in entries), failed),
     Symbol[name for (name, value) in entries
            if !(name in state) && _own_wrapper(obj, name, value) && _holds_outcome(value.cache)])
end
# The names a clear dropped: gone afterwards (seeds come back), or emptied wrappers.
_trace_cleared((names, filled), obj, state) = union(setdiff(names, first(_trace_held(obj, state))), filled)

# The raw `(values, status, computing, errors)` dictionaries a whole-object clear
# empties: a remount view's own and those of its retained object, including
# entries the view's routing masks (`empty!` of a view clears both).
_clear_parts(c::ThreadsafeDict) = ((c.cache, c.status, c.computing, c.errors),)
_clear_parts(c::MountedThreadsafeDict) = ((c.shared.cache, c.shared.status, c.shared.computing, c.shared.errors),
    (c.cache.overlay, c.status.overlay, c.computing.overlay, c.errors.overlay))

# A view also clears its retained object's wrappers. Even a matching indexed
# name can hold a constructor override borrowed from a different instance.
_own_wrapper(obj, name::Symbol, value) =
    value isa IndexableProperty{name} && is_indexed_property(obj, name) &&
    (value.o === obj || value.o === _retained_object(obj))

# The constructor inputs a whole-object clear puts back (`_restore_seeds!`): for a
# remount view, its request context and its retained object's own inputs.
_seed_names(pc::PropertyCache) = pc.cache isa MountedThreadsafeDict ?
    union(keys(pc.seed), keys(getfield(pc.cache.source, :cache).seed)) : keys(pc.seed)

# Whether a cache holds an outcome, a value or a recorded failure, as `_drop_property!`
# counts one: dropping either makes what was derived from it stale.
_holds_outcome(c) = lock(() -> !(isempty(c.cache) && isempty(c.errors)), c.lock)

# Names of `T`'s `@state` properties: per-instance state that whole-object
# clears keep and `sync!` never drops. `@dynamicstruct` emits a method for each
# type that declares one.
_state_names(::Type) = ()

# Markers whose meaning contradicts state kept in memory for the instance's life.
const _STATE_CONFLICTING_MARKERS = (
    Symbol("@cached"), Symbol("@mmap"), Symbol("@fresh"), Symbol("@versioned"), Symbol("@queued"),
)

# Internal unconditional store into a cache dict, for seed restoration and
# `remake` carry-over writes. The public `setproperty!` stays refused; these
# are DO's own instance-input writes. A `ThreadsafeDict` has no `setindex!`
# (stores normally publish through the `get!` machinery), so write the backing
# dict under the lock directly.
_seed_store!(c::ThreadsafeDict, key::Symbol, value) = lock(c.lock) do
    c.cache[key] = value
end
_seed_store!(c::AbstractDict, key::Symbol, value) = setindex!(c, value, key)

# Restore the creation inputs (`PropertyCache.seed`) after `empty!` dropped
# everything. For a remounted view the seed is the request context, which
# routes back into the view-local overlay via the mounted `setindex!` (always
# a local shadow); the retained object's own inputs are restored into the
# shared cache alongside, since `empty!` on a view clears both.
function _restore_seeds!(pc::PropertyCache)
    c = pc.cache
    if c isa MountedThreadsafeDict
        for (key, value) in pairs(pc.seed)
            c[key] = value
        end
        for (key, value) in pairs(getfield(c.source, :cache).seed)
            _seed_store!(c.shared, key, value)
        end
    else
        for (key, value) in pairs(pc.seed)
            _seed_store!(c, key, value)
        end
    end
    nothing
end

"""
    clear_disk_caches!(obj)

Delete all on-disk cache files for `@cached` properties on a `@dynamicstruct`
instance. In-memory values are left intact (they'll be stale until
`clear_mem_caches!` is also called, or until the process restarts).
"""
function clear_disk_caches!(obj)
    m = meta(typeof(obj))
    cp = _disk_directory(obj)
    removed = Symbol[]
    isdir(cp) && for (name, info) in m
        isfixed(info) && continue
        prefix = string(name)
        structured_prefix = _disk_prefix(name)
        # Whole-object cleanup also reclaims unread legacy entries and key trackers.
        for f in readdir(cp)
            is_cache_file = endswith(f, ".sjl") ||
                endswith(f, ".sjl" * _AUTOMATIC_MATERIALIZATION_SUFFIX)
            if is_cache_file &&
                    (startswith(f, structured_prefix) ||
                     f == prefix * ".sjl" ||
                     f == prefix * ".sjl" * _AUTOMATIC_MATERIALIZATION_SUFFIX ||
                     startswith(f, prefix * "_"))
                rm(joinpath(cp, f))
                push!(removed, name)
            end
        end
    end
    _trace_invalidation!(:clear_disk_caches!, obj, removed)
    nothing
end

"""
    clear_all_caches!(obj)

Clear all `@cached` properties on a `@dynamicstruct` instance — both in-memory
and on disk. Equivalent to `clear_mem_caches!` + `clear_disk_caches!`.
"""
function clear_all_caches!(obj)
    clear_mem_caches!(obj)
    clear_disk_caches!(obj)
end

# --- KeyTracker: pluggable strategy for accessed-keys persistence ---

"""
    KeyTracker

Abstract type for pluggable accessed-keys persistence strategies. Implement
`record!(tracker, key)` and `load_keys(tracker)` for custom strategies.

Override `key_tracker(o, ::Val{name})` on your object type to select a strategy.
"""
abstract type KeyTracker end

"""
    SharedFileTracker(path)

Default strategy: all pods/processes share a single `_keys.sjl` file.
Simple, but not safe for concurrent multi-process writes to NFS: each
[`record!`](@ref) rewrites the file (through a temporary file renamed over it,
so a reader never sees a partial file), and two processes recording at once can
each drop the other's key.
"""
struct SharedFileTracker <: KeyTracker
    path::String
end

"""
    NoKeyTracker()

No-op strategy: never records or loads keys. Use when tracking is unwanted.
"""
struct NoKeyTracker <: KeyTracker end

# Per-path lock registry serializing `_record_key_to_path`'s read-modify-write.
# Without it, concurrent first-access to different keys of the same accessed-key
# file (the shared `_keys.sjl` behind `SharedFileTracker`) interleaves
# deserialize→push!→serialize and silently loses key-set updates. A non-const
# module global (not a struct field — `SharedFileTracker`'s shape can't change
# under Revise on 1.10) keyed by path: same file serializes, distinct files
# don't contend beyond the brief registry lookup.
const _key_tracker_locks = DiskCacheLocks()
function _record_key_to_path(path, key)
    mkpath(dirname(path))
    lock(get_path_lock!(_key_tracker_locks, path)) do
        existing = isfile(path) ? Serialization.deserialize(path) : Set()
        key in existing && return
        push!(existing, key)
        _persist_store(path, existing)
    end
    nothing
end

"""
    record!(tracker::KeyTracker, key)

Record that `key` was accessed, persisting according to the tracker's strategy.
"""
record!(tracker::SharedFileTracker, key) = _record_key_to_path(tracker.path, key)
record!(tracker::NoKeyTracker, key)      = nothing

"""
    load_keys(tracker::KeyTracker) -> Set

Load the full set of recorded keys according to the tracker's strategy.
"""
load_keys(tracker::SharedFileTracker) =
    isfile(tracker.path) ? Serialization.deserialize(tracker.path) : Set()
load_keys(tracker::NoKeyTracker) = Set()

"""
    key_tracker(object, ::Val{property}) -> KeyTracker

Select the strategy for explicitly recorded disk-cache keys. The default is
[`SharedFileTracker`](@ref) at the property's `_keys.sjl` path. Override this
method for an object type and property to return [`NoKeyTracker`](@ref) or a
custom tracker. Automatic property access does not currently record keys;
[`record!`](@ref) remains available for explicit recording.
"""
key_tracker(o, ::Val{name}) where {name} =
    SharedFileTracker(joinpath(_disk_directory(o), string(name) * "_keys.sjl"))

# --- Accessed-keys tracking for IndexableProperty ---

"""
    accessed_keys(ip::IndexableProperty)

Return the set of keys that have been accessed for this IndexableProperty,
loaded from disk. Returns an empty `Set` if no keys have been recorded.
"""
function accessed_keys(ip::IndexableProperty{name}) where {name}
    load_keys(key_tracker(ip.o, Val(name)))
end

"""
    record_access!(ip::IndexableProperty, key)

Record that `key` was accessed for this IndexableProperty, persisting to disk.
"""
function record_access!(ip::IndexableProperty{name}, key) where {name}
    record!(key_tracker(ip.o, Val(name)), key)
end

# Skip serialization if the computation has already been retracted. The final check
# inside _atomic_save also covers invalidation during serialization.
_save_if_publishable!(guard, fmt::Val, path::AbstractString, value) =
    _publishable(guard) && _atomic_save(fmt, path, value, guard)

# Store a computed `rv` as its `@cached`/`@mmap` entry unless the computation was retracted;
# return `rv`, or for `@mmap` the stored entry mapped back. A write is reported to wait
# observers as `:disk_save`.
function _compute_and_save(body, guard, o, vname::Val, cache_path::AbstractString)
    ticket = _version_ticket(o, cache_path)
    saving = 0.0
    saved = false
    try
        rv = body()
        saving = _wait_clock()
        fmt = _disk_format(o, vname)
        if ticket !== nothing
            saved, value = _save_versioned_entry(ticket, guard, o, vname, fmt, cache_path, rv)
            return value
        end
        saved = _save_if_publishable!(guard, fmt, cache_path, rv)
        saved && fmt == Val(:mmap) ? load(Val(:mmap), cache_path, _disk_eltype(o, vname)) : rv
    finally
        ticket === nothing || rm(ticket; force=true)
        saving == 0 || !saved || _observe_wait!(:disk_save, saving)
    end
end

# Every computation of a property goes through here: memoized, fresh, or loaded from disk.
# Under an active compute trace it runs as a traced computation (`_traced_compute`); a
# publish guard on this task means a memoized computation.
_computeproperty(o, name, indices::Vararg{Any,N}; __status__=nothing, kwargs...) where {N} = begin
    scope = _trace_scope()
    (scope === nothing || !_traced_name(name)) &&
        return _computeproperty_body(o, name, indices...; __status__, kwargs...)
    _traced_compute(scope, o, name, indices, (;kwargs...), _publish_guard() !== nothing) do
        _computeproperty_body(o, name, indices...; __status__, kwargs...)
    end
end
_computeproperty_body(o, name, indices::Vararg{Any,N}; __status__=nothing, kwargs...) where {N} = begin
    vname = Val(name)
    guard = _publish_guard(; take=true)   # this computation's own, if memoized
    isnothing(__status__) && name != :__status__ && (__status__ = getorcomputeproperty(o, :__status__))
    _status_kw = is_generated_property(o, name) ? (; __status__) : (;)
    try
        if iscached(o, vname, indices...; kwargs...) && !_remount_invalidated(o, name)
            _disk_value(guard, o, vname, __status__, _status_kw, indices...; kwargs...)
        else
            compute_property(o, vname, indices...; _status_kw..., kwargs...)
        end
    catch e
        throw(_property_error(o, name, indices, kwargs, e, catch_backtrace()))
    end
end
# The value of a property stored on disk: its entry, or the body's result, which then
# becomes the entry.
function _disk_value(guard, o, vname::Val{name}, status, status_kw, indices...; kwargs...) where {name}
    loading = _wait_clock()   # a load's time includes naming its entry (hashing the arguments)
    path = _prepare_cache_path(o, get_cache_path(o, name, indices...; kwargs...))
    locks = getorcomputeproperty(o, :__strict__) ? _disk_cache(o, vname) : nothing
    value = locks === nothing ?
        _load_or_compute(guard, o, vname, path, status, status_kw, loading, false, indices...; kwargs...) :
        _with_entry_lock(o, get_path_lock!(locks, path), path) do
            _load_or_compute(guard, o, vname, path, status, status_kw, loading, true, indices...; kwargs...)
        end
    _memo_retention_enabled() && _record_memo_disk!(guard, o, name, indices, kwargs, path)
    value
end

_object_context(o) = "Object type: $(nameof(typeof(o))) (objectid: $(objectid(o)), hash: $(hash(o)))"

# Concurrent access to the same cache file means N distinct but content-equal
# instances of this type are racing the same disk file instead of being interned to
# one shared instance. In-memory memoization is per-instance and cannot dedup
# content-equal copies; it is also defeated when the memo key (call args) is
# finer-grained than the disk key (content hash) under an input-normalizing
# constructor. The racing caller warns (decision 1hz5p6b made it an error; the user
# reversed that on 2026-07-01) and waits, then reads the entry the writer left, or
# recomputes if the writer failed to save. `trylock` decides atomically who races.
function _with_entry_lock(f, o, path_lock, path)
    if !trylock(path_lock)
        @warn("""Concurrent access to disk cache $path — \
              N distinct but content-equal instances of \
              $(nameof(typeof(o))) are racing this cache file instead \
              of being interned to one. In-memory memoization is \
              per-instance and cannot dedup content-equal copies; \
              intern the object at its construction site so the value \
              is computed once. A common subtle cause: the memo key \
              (call args) is finer-grained than the disk key (content \
              hash) because the constructor normalizes its inputs, so \
              two arg-sets collapse to one cache file but stay two \
              un-shared instances.
$(_object_context(o))
If multiple objects with the same hash are writing here concurrently, this may indicate a concurrency issue or a hashing collision.""")
        lock(path_lock)
    end
    try
        f()
    finally
        unlock(path_lock)
    end
end

# `locked`: this process's writers of `path` take turns. Without that, the empty file
# put there marks the entry as started for another reader.
function _load_or_compute(guard, o, vname::Val{name}, path, status, status_kw, loading, locked::Bool,
                          indices...; kwargs...) where {name}
    value = _stored_value(o, vname, path, status, loading)
    stored = value !== _missing_sentinel
    stored && !resumes(o, vname, indices...; kwargs...) && return value
    stored || locked || touch(path)
    @debug "Generating $path...\n$(_object_context(o))"
    _trace_disk!(o, name, false)
    # A body that resumes continues from the stored value, `nothing` without one.
    previous = stored ? value : nothing
    _compute_and_save(guard, o, vname, path) do
        compute_property(o, vname, indices...; status_kw..., _resume_kw(o, vname, previous)..., kwargs...)
    end
end

# The entry at `path`, or `_missing_sentinel` without a usable one: a stored `nothing`
# is a value. An unreadable entry is deleted.
function _stored_value(o, vname::Val{name}, path, status, loading) where {name}
    state = get_cache_status(path)
    if state === :ready
        _trace_disk!(o, name, true)
        try
            return _read_entry(o, vname, path, status, loading)
        catch e
            @warn "Cache read failed for $path — deleting it and recomputing.\n$(_entry_context(o, path))" exception=e
            rm(path; force=true)
        end
    elseif state === :started
        @warn "Cache file $path exists but has size 0 — assuming an interrupted write (e.g. the disk filled). Recomputing.\n$(_entry_context(o, path))"
    end
    _missing_sentinel
end
# A failed cache READ is far more often a partial or stale file (the disk filled
# mid-write, a writer was interrupted, the format changed) than a race or a hash
# collision. Name the file; the exception states the cause.
_entry_context(o, path) = """$(_object_context(o))
Cache file: $path ($(isfile(path) ? string(filesize(path), " bytes") : "missing"))
A truncated/partial file usually means the disk filled or a writer was interrupted. The file is deleted and the value recomputed."""

function _read_entry(o, vname::Val, path, status, loading)
    _report_disk_load!(status, path, filesize(path))
    try
        load(_disk_format(o, vname), path, _disk_eltype(o, vname))
    finally
        loading == 0 || _observe_wait!(:disk_load, loading)
    end
end

# Fast, closure-free cache peek for the bare-property hit path in
# `getorcomputeproperty`. Returns the cached value, or `_missing_sentinel` on a
# miss. Uses explicit lock/unlock (not `lock() do`) to keep the hot hit path
# allocation-free; mirrors the fast-path read in `get!(::AbstractThreadsafeDict)`.
_peek_hit(pc::PropertyCache, name::Symbol) = _peek_hit(getfield(pc, :cache), name)
function _peek_hit(c::AbstractThreadsafeDict, key)
    lock(c.lock)
    value = try
        value = get(c.cache, key, _missing_sentinel)
        value === _missing_sentinel || _on_hit!(c, key)
        value
    finally
        unlock(c.lock)
    end
    _memo_retention_enabled() && _check_memo_pressure!()
    value
end
_peek_hit(c::AbstractDict, key) = get(c, key, _missing_sentinel)
_peek_hit(c::MountedThreadsafeDict, name::Symbol) =
    (_revalidate_alias!(c, name); invoke(_peek_hit, Tuple{AbstractThreadsafeDict,Symbol}, c, name))

# The value of property `name`; for an indexed property, its `IndexableProperty`.
Base.@constprop :aggressive getorcomputeproperty(o, name) =
    _reads_field(o, name) ? getfield(o, name) : _getorcompute_bare(o, name)
@inline function _getorcompute_bare(o, name::Symbol; link=nothing)
    cache = getfield(o, :cache)
    # The field accepts mounted caches too. Narrow the ordinary constructor's
    # cache here so its dispatch does not box the owner on every cached read.
    if cache isa PropertyCache{ThreadsafeDict{Symbol,Any}}
        return _getorcompute_bare(cache, o, name; link)
    end
    _getorcompute_bare(cache, o, name; link)
end
function _getorcompute_bare(cache::PropertyCache, o, name::Symbol; link=nothing)
    # Fast hit path: a cached bare property returns WITHOUT building the
    # `substatus` factory or the `get!` do-block closure below — both allocate
    # on every access and were the dominant warm-access cost. Hit bookkeeping is
    # handled by `_peek_hit` under the owning lock. Only misses
    # pay the closures.
    t0 = _trace_clock()
    hit = _peek_hit(cache, name)
    if hit !== _missing_sentinel
        # Reading an indexed property's wrapper is not a read of its value.
        t0 == 0 || _own_wrapper(o, name, hit) || _trace_read!(o, name, nothing, Val(:hit), t0)
        _link_hit!(link, getfield(cache, :cache), name, hit)
        return hit
    end
    substatus_f = _bare_substatus_f(o, name)
    # When called with no indices on an indexed property (declared with
    # call/ref syntax, e.g. `x() = ...` or `x[i] = ...`), return an
    # IndexableProperty wrapper instead of calling compute_property. The
    # wrapper is not a computed value: only its entries settle (`memoize!`).
    is_indexed_property(o, name) && return get!(cache, name; substatus=substatus_f) do s
        IndexableProperty(name, o, subcache(cache, o, Val(name)))
    end
    get!(_bare_compute(o, name), cache, name; substatus=substatus_f, link)
end
# The computation of bare property `name`, reported to `property_settled` when it stores.
# `s` is the substatus the spawn wrapper passed (or `nothing` when there is none). It is
# passed as `__status__` so the body — and any IP/property accesses inside — attach to it.
# On a remount view a nested child it builds may be the retained source's (`_adopt_source_child`).
_bare_compute(o, name::Symbol) = _Settling(o, name) do s
    _adopt_source_child(o, name, nothing, _computeproperty(o, name; __status__=s))
end
# A remount view first tries the shared namespace for an untainted opaque
# property; the guarded `__self__` of an opaque computation intercepts every
# read (`_probe_read`).
function _getorcompute_bare(cache::PropertyCache{<:MountedThreadsafeDict}, o, name::Symbol; link=nothing)
    c = cache.cache
    c.probe === nothing || return _probe_read(c, c.probe, o, name; link)
    name in c.opaque && !is_indexed_property(o, name) &&
        return _opaque_bare!(o, o, name, nothing; link)
    invoke(_getorcompute_bare, Tuple{PropertyCache,Any,Symbol}, cache, o, name; link)
end
_bare_substatus_f(o, name) =
    if !_is_dunder(name) && is_generated_property(o, name) && !is_indexed_property(o, name)
        () -> begin
            root = o.__status__
            compute_property(o, Val(:__substatus__), name; __status__=root, __pending__=true)
        end
    else
        nothing
    end

# --- Disk keys of `isequal` arguments ---------------------------------------------------
#
# A memo key matches arguments by `isequal`, so `f(-50)` and `f(-50.0)` share one memory
# entry. A disk key is built from how an argument prints or serializes, which differs for
# those two, so whichever spelling computed first was the only one persisted and a restart
# recomputed the other (snag `memo-key-isequal-1b4ae3b0`). The reverse held too: `0.1f0` and
# `0.1` are not `isequal`, print alike, and shared one file, so one served the other's value.
#
# `_disk_key(x)` is one representative of `x`'s `isequal` class: `isequal(a, b)` gives
# `_disk_key(a)` and `_disk_key(b)` the same key, and values that are not `isequal` never
# get one. It only names the disk entry; a body still receives the caller's argument.
#
# It returns an already canonical value unchanged. Integers are the canonical spelling of an
# integer-valued float rather than the reverse, and a float vector stays `Float64`
# unless every element is integer-valued.
#
# A type left to the fallback keeps its own serialization. Equal values of two such types
# then get two entries, which costs a recompute and never serves a wrong value:
# - `Bool` stays apart from numbers, retaining the existing disk-key equivalence classes.
# - Array wrappers other than ranges, bit arrays and views of an `Array` stay as they are:
#   making a sparse or lazy array dense here could cost quadratic memory. An array with
#   offset axes does too, because it is not `isequal` to its dense copy.
# - Only `Dict` and `Set` are sorted: another `AbstractDict`'s `isequal` may depend on order.
# - Types with their own cross-type `isequal` (`Day(1)`, `Hour(24)`) are not known here.
# - An argument holding one array twice (`[v, v]`) serializes with a back-reference, so it
#   keeps a different key from one holding two equal arrays.
_disk_key(x) = x
_disk_key(x::Bool) = x
_disk_key(x::Int) = x
_disk_key(x::Union{Base.BitInteger,BigInt,Base.IEEEFloat,BigFloat,Rational}) = begin
    _is_int_valued(x) && return Int(x)
    # Keeps NaN (every NaN is `isequal`), the infinities and -0.0 (not `isequal` to 0).
    float = Float64(x)
    isnan(float) && return NaN # discard the sign/payload, which serialization preserves
    isequal(float, x) && return float
    isinteger(x) ? BigInt(x) : Rational{BigInt}(x)
end
_is_int_valued(x) =
    isfinite(x) && isinteger(x) && !(iszero(x) && signbit(x)) && typemin(Int) <= x <= typemax(Int)
struct _ComplexDiskKey
    real::Any
    imag::Any
end
_disk_key(z::Complex) = begin
    re, ie = _disk_key(real(z)), _disk_key(imag(z))
    # `Complex(1.0, -0.0)` is `isequal` to neither 1.0 nor `Complex(1.0, 0.0)`.
    ie === 0 && return re
    re isa Int && ie isa Int && return Complex{Int}(re, ie)
    _is_exact_float(re) && _is_exact_float(ie) && return ComplexF64(re, ie)
    # Keep both exact representatives without promoting one component to an
    # inexact common type. The token also separates a complex number from a tuple.
    _ComplexDiskKey(re, ie)
end
_is_exact_float(x::Union{Int,Float64}) = isequal(Float64(x), x)
_is_exact_float(_) = false
_disk_key(x::AbstractString) = String(x)
_disk_key(x::Tuple) = map(_disk_key, x)
_disk_key(x::NamedTuple) = map(_disk_key, x)
_disk_key(x::Pair) = _disk_key(x.first) => _disk_key(x.second)
# A range is a few fields however long it is, so collecting a huge one here could exhaust
# memory for a key that used to cost nothing. Past this length it keeps its own key.
const _RANGE_DISK_KEY_MAX = 2^24
_disk_key(x::AbstractRange) = length(x) > _RANGE_DISK_KEY_MAX ? x : _dense_disk_key(x)
_disk_key(x::BitArray) = _dense_disk_key(x)
_disk_key(x::SubArray{<:Any,<:Any,<:Array}) = _dense_disk_key(x)
_dense_disk_key(x) = Base.has_offset_axes(x) ? x : _disk_key(collect(x))
# An empty array is `isequal` to any other of its size, whatever its element type.
function _disk_key(x::Array{T,N}) where {T,N}
    isempty(x) && return Array{Int,N}(undef, size(x))
    (T === Int || T === Bool || T === String || T === Symbol) && return x
    if T === Float64
        all(_is_int_valued, x) && return Int.(x)
        return any(isnan, x) ? map(v -> isnan(v) ? NaN : v, x) : x
    end
    elements = Any[_disk_key(element) for element in x]
    all(element -> element isa Int, elements) && return Array{Int,N}(elements)
    all(_is_exact_float, elements) && return Array{Float64,N}(elements)
    S = typeof(first(elements))
    all(element -> typeof(element) === S, elements) ? Array{S,N}(elements) : elements
end
# A `Dict` iterates in an order its insertion history decides, and `isequal` ignores order.
# Each entry's digest is computed once and then sorted on: a `by=` digest would serialize
# on every comparison.
struct _DictDiskKey
    pairs::Vector{Pair{Any,Any}}
end
struct _SetDiskKey
    elements::Vector{Any}
end
function _disk_key(x::Dict)
    entries = Vector{Pair{String,Pair{Any,Any}}}(undef, length(x))
    for (i, (k, v)) in enumerate(x)
        key = _disk_key(k)
        entries[i] = canonical_hash(key) => (key => _disk_key(v))
    end
    sort!(entries; by=first)
    _DictDiskKey(Pair{Any,Any}[last(entry) for entry in entries])
end
function _disk_key(x::Set)
    entries = Vector{Pair{String,Any}}(undef, length(x))
    for (i, element) in enumerate(x)
        key = _disk_key(element)
        entries[i] = canonical_hash(key) => key
    end
    sort!(entries; by=first)
    _SetDiskKey(Any[last(entry) for entry in entries])
end

# POSIX per-path-component byte limit. A single file or directory name longer
# than this fails with ENAMETOOLONG on `mkpath`/`open`, no matter how short
# the total path is.
const NAME_MAX = 255
# Cap for `cache_segment` output. Kept below `NAME_MAX` so the suffixes that
# `get_cache_path` appends afterwards (`_v<version>` and `.sjl`) still leave
# the final filename within the per-component limit.
const _CACHE_SEGMENT_MAX = NAME_MAX - 55

# Truncate `s` to at most `maxbytes` UTF-8 code units, never splitting a char.
_truncate_codeunits(s::AbstractString, maxbytes::Integer) = begin
    n = 0
    io = IOBuffer()
    for c in s
        w = ncodeunits(c)
        n + w > maxbytes && break
        n += w
        print(io, c)
    end
    String(take!(io))
end

# Shared by entry construction and whole-property invalidation. The readable hint is
# not identity: its sanitization/truncation can alias, but the full name's digest cannot
# lose a property boundary. The leading tag and ASCII alphabet are safe on Windows too
# (including device names, trailing dots/spaces, and case-insensitive filesystems).
_disk_prefix(name) = begin
    hint = _truncate_codeunits(replace(string(name), r"[^A-Za-z0-9_]" => "_"), 48)
    "k2_" * hint * "_" * canonical_hash(name) * "_"
end

# Build a single path-segment identifier for a structured (name, args, kwargs) key.
# No argument is interpolated into the filename: a Symbol cannot impersonate another
# argument, a digest, a keyword pair, or the boundary between two arguments/properties.
# Used in two places:
#   1. As the file-name body of `get_cache_path` (with ".sjl" appended).
#   2. As the per-level directory name in the inline-child cache_path
#      auto-wiring, so the on-disk layout mirrors the DO hierarchy.
# Kwargs are canonicalized and sorted by name. `canonical_hash` substitutes nested
# DO identities, so memoizing an argument never moves its entry. At most 133 ASCII
# bytes, below `_CACHE_SEGMENT_MAX`, regardless of property name or argument sizes.
# Every segment, including a bare property, uses this format; no legacy read fallback.
cache_segment(name, args...; kwargs...) = begin
    keywords = Tuple(sort!(collect(pairs(map(_disk_key, NamedTuple(kwargs)))); by=first))
    _disk_prefix(name) * canonical_hash((name, map(_disk_key, args), keywords))
end
get_cache_path(o, name, args...; kwargs...) = begin
    seg = cache_segment(name, args...; kwargs...)
    ver = cache_version(o, Val(name))
    !isnothing(ver) && (seg = seg * "_v" * string(ver))
    joinpath(_disk_directory(o), seg * ".sjl")
end
get_cache_status(o, args...; kwargs...) = get_cache_status(get_cache_path(o, args...; kwargs...)) 
get_cache_status(cache_path::AbstractString) = begin
    !isfile(cache_path) && return :unstarted
    filesize(cache_path) == 0 && return :started
    return :ready
end
cache_f_expr(x; f, entry=f) = begin
    x, indices = if Meta.isexpr(x, (:ref, :call))
        f = entry
        x.args[1], x.args[2:end]
    else
        x, []
    end
    if Meta.isexpr(x, :$)
        # Interpolated property name: @is_cached $prop[indices...]
        name_expr = x.args[1]
        :($f(__self__, $name_expr, $(indices...))) |> fixcall
    else
        @assert Meta.isexpr(x, :.)
        o, name = x.args
        :($f($o, $(name), $(indices...))) |> fixcall
    end
end
"""
    @cache_status object.property
    @cache_status object.property(arguments...)

Report the disk entry's state: `:unstarted`, `:started`, or `:ready`.
Use a call expression for one indexed entry and a dot expression for a scalar.
This inspects disk state, not the in-memory memo table. Inside a
`@dynamicstruct` body the object prefix may be omitted.
"""
macro cache_status(x)
    cache_f_expr(x; f=get_cache_status) |> esc
end

"""
    @is_cached object.property
    @is_cached object.property(arguments...)

Return whether the selected disk entry is a nonempty file, equivalent to
comparing [`@cache_status`](@ref) with `:ready`. This does not validate its
contents. An ordinary read can still recompute after a decode failure. Use
[`with_cache_entry`](@ref) to read the file independently.

A memory-only property returns `false` however often it was computed.
To ask whether an entry is in memory, computing or on disk, read
[`materialization_state`](@ref) with the object, property name, and arguments.
Inside a `@dynamicstruct` body the object prefix may be omitted.
"""
macro is_cached(x)
    :($(cache_f_expr(x; f=get_cache_status)) == :ready) |> esc
end

"""
    @cache_path object.property
    @cache_path object.property(arguments...)

Return the selected property's disk-cache path without computing its value.
An indexed call selects one argument tuple. The path depends on the object's
identity and version. Inside a `@dynamicstruct` body the object prefix may be
omitted.
"""
macro cache_path(x)
    cache_f_expr(x; f=get_cache_path) |> esc
end

"""
    with_cache_entry(reader, object, name::Symbol, args...; kwargs...)

Call `reader(path)` once with the path selected by [`@cache_path`](@ref), even
when the file is absent. Return the reader's result without evaluating the
requested property or reading or filling its memory cache. Resolving the path
can evaluate key inputs such as a computed `@versioned` property.

The reader is responsible for decoding and validating the file, optionally
restoring it first. **Throw on failure.** Exceptions propagate without
cleanup or a fallback computation. Any normal return signals success, even
`false` or `nothing`.

After success, if the selected entry is still a nonempty regular file in
the current version directory, retire sibling versions. Fresh reads skip all
their entries even if physical deletion has to wait for a later disk access.
Failure to record retirement raises an error.
Cleanup skips symlinks and custom layouts without a final version tag.
The callback runs without a disk lock. Coordinate concurrent restores or set
`__hold_recent_version__ = false` to retain other versions.
"""
function with_cache_entry(reader, object, name::Symbol, args...; kwargs...)
    path = get_cache_path(object, name, args...; kwargs...)
    result = reader(path)
    _prune_stale_versions!(object; validated_path=path)
    return result
end

"""
    @persist o.prop
    @persist o.prop(indices...)

Write the in-memory value of `o.prop` (or the indexed entry `o.prop(indices...)`)
back to its disk cache. Use after mutating a value in place when the property
was declared with `@cached` and the on-disk copy is now stale relative to the
in-memory copy.

The value is written to a temporary file beside the cache entry and renamed over
it, so a crash, kill or full disk mid-write leaves the previous entry in place.

The legacy bracket form (`@persist o.prop[indices...]`) still works but is
discouraged in new code — prefer call syntax.
"""
macro persist(x)
    x, indices = if Meta.isexpr(x, (:ref, :call))
        x.args[1], x.args[2:end]
    else
        x, []
    end
    @assert Meta.isexpr(x, :.)
    o, name = x.args
    :($persist($x, $o, $(name), $(indices...))) |> fixcall |> esc
end

"""
    maybememoize!(f, args...; kwargs...)

Dispatch helper used by `@memo!`. The default just calls `f(args...; kwargs...)`,
so non-IP callees (functions, types, callable structs) behave like normal
calls. The specialization for `IndexableProperty` reads through the in-memory
cache as [`memoize!`](@ref) does. It stands for a call written in the source, so
every keyword reaches the property: it takes no read options.
"""
maybememoize!(f, args...; kwargs...) = f(args...; kwargs...)
maybememoize!(p::IndexableProperty, args...; kwargs...) =
    _memoize_linked!(nothing, p, _property_call_of(args, (; kwargs...)))
# The progress helpers have their own methods below, after they are defined.

"""
    maybefresh(f, args...; kwargs...)

Dispatch helper used by [`@fresh`](@ref). The default just calls
`f(args...; kwargs...)`, so non-IP callees (functions, types, callable structs)
behave like normal calls. The specialization for `IndexableProperty` routes
through [`fresh`](@ref) — the uncached call — so the indexed property is
recomputed and the cache is bypassed. The dual of [`maybememoize!`](@ref).
"""
maybefresh(f, args...; kwargs...) = f(args...; kwargs...)
maybefresh(p::IndexableProperty, args...; kwargs...) = _fresh(p, _property_call_of(args, (; kwargs...)))

"""
    @memo! expression

Rewrite calls in `expression` through [`maybememoize!`](@ref): indexed
properties use their memoized path and other callables keep ordinary call
behavior. This is redundant for ordinary indexed calls, which already memoize.
Quoted code is left unchanged. Use [`@fresh`](@ref) to bypass the selected cache.
"""
macro memo!(x)
    esc(_call_rewrite(x, :maybememoize!))
end

"""
    @fresh expression

Rewrite calls in `expression` through [`maybefresh`](@ref). An indexed property
computes without reading or writing its cache; other callables are called
normally. Quoted code is left unchanged. This does not recursively bypass the
caches of dependencies read inside the selected property's body.

A declaration marked `@fresh` uses uncached access on every call. The function
form [`fresh`](@ref) selects one indexed property explicitly.
"""
macro fresh(x)
    esc(_call_rewrite(x, :maybefresh))
end

# Quoted code is data for whoever evaluates it later, not an evaluation of this body,
# so no body rewriter touches it: a name inside `:(…)` / `quote … end` stays the symbol
# it is. Only an interpolation the quote evaluates when it is built is code of the body,
# and `f` maps that code. Levels count as in Julia's own quasi-quote: each nested quote
# takes one more `$` to reach the enclosing code, so the `$x` of `:(:($x))` is data here
# and the `$($x)` of `:(:($($x)))` is code.
_map_interpolations(f, x, level::Int=0) = x
function _map_interpolations(f, x::Expr, level::Int=0)
    Meta.isexpr(x, :$) && return Expr(:$,
        Any[level == 1 ? f(a) : _map_interpolations(f, a, level - 1) for a in x.args]...)
    Expr(x.head, Any[_map_interpolations(f, a, level + Meta.isexpr(x, :quote)) for a in x.args]...)
end
# What of `x`'s subexpressions the body evaluates, for scanners that only read.
_evaluated_args(x::Expr) = Meta.isexpr(x, :quote) ? _interpolations(x) : x.args
function _interpolations(x::Expr)
    code = Any[]
    _map_interpolations(a -> push!(code, a), x)
    code
end

# `x` with `f` applied to each subexpression its body evaluates: what every body
# rewriter does with syntax it has no rule for. The rest keeps its form, because a
# helper call there is no longer the same code, or no code at all: quoted code, a
# macro's or a keyword's name, a signature (its defaults are evaluated), and an
# assignment target (`_map_target`).
_map_evaluated(f, x) = x
function _map_evaluated(f, x::Expr)
    if Meta.isexpr(x, :quote)
        _map_interpolations(f, x)
    elseif Meta.isexpr(x, (:inert, :meta)) || Meta.isexpr(x, :function, 1)
        x
    elseif Meta.isexpr(x, :macrocall)
        Expr(:macrocall, x.args[1:2]..., Any[f(a) for a in x.args[3:end]]...)
    elseif Meta.isexpr(x, (:function, :(->)), 2)
        Expr(x.head, _map_defaults(f, x.args[1]), f(x.args[2]))
    elseif Meta.isexpr(x, :kw, 2)
        Expr(:kw, x.args[1], f(x.args[2]))
    elseif _is_assignment_head(x.head) && length(x.args) >= 2
        # `a.b .= …` writes into the value of `a.b`, so its target is a read.
        target = startswith(String(x.head), ".") ? f(x.args[1]) : _map_target(f, x.args[1])
        Expr(x.head, target, Any[f(a) for a in x.args[2:end]]...)
    else
        Expr(x.head, Any[f(a) for a in x.args]...)
    end
end
_map_defaults(f, sig) = _map_signature(f, Returns(nothing), sig)

# An assignment target with `f` applied to what it evaluates: the container of a field
# or index target (`a.b = …`, `a[i] = …`) at any depth of a destructuring
# (`(a.b, (c, d...)) = …`), a type annotation (`x::T = …`), and the defaults of a
# short-form method (`h(v, w=d) = …`). The names it binds stay as they are.
_map_target(f, target) = target
function _map_target(f, target::Expr)
    if _method_call(target) !== nothing
        _map_defaults(f, target)
    elseif Meta.isexpr(target, :.)
        Expr(:., f(target.args[1]), target.args[2:end]...)
    elseif Meta.isexpr(target, :ref)
        Expr(:ref, Any[f(a) for a in target.args]...)
    elseif Meta.isexpr(target, (:tuple, :...))
        Expr(target.head, Any[_map_target(f, a) for a in target.args]...)
    elseif Meta.isexpr(target, :(::), 2)
        Expr(:(::), _map_target(f, target.args[1]), f(target.args[2]))
    else
        target
    end
end

# A call as its callee followed by its arguments, `nothing` for anything else. The
# function of a `do` block is the first argument, as in Julia's own lowering.
_call_parts(x) = nothing
function _call_parts(x::Expr)
    Meta.isexpr(x, :call) && return x.args
    Meta.isexpr(x, :do, 2) && Meta.isexpr(x.args[1], :call) || return nothing
    callee, args... = x.args[1].args
    Any[callee, x.args[2], args...]
end
_helper_call(helper::Symbol, args...) = fixcall(Expr(:call, GlobalRef(@__MODULE__, helper), args...))

# A keyword block (of a call or a named tuple) with `f` applied to its elements. A
# keyword position holds no bare call, so a dotted shorthand `; obj.field` that `f`
# turns into one (`isread`) becomes `field = <read>`. `walk_rhs` writes that shorthand
# for `; field` when `field` is a sibling property.
_map_keywords(f, isread, x::Expr) =
    Expr(:parameters, Any[isread(a) ? Expr(:kw, a.args[2].value, f(a)) : f(a) for a in x.args]...)

# Rewrite every call `callee(args…)` in `x` to `helper(pre…, callee, args…)`: with
# `maybememoize!` for `@memo!`, `maybefresh` for `@fresh`, and
# `maybeprogress!(progress, …)` for `@dynamic_progress`. Property accesses are left
# alone. The helper decides at run time whether `callee` is an indexed property.
#
# The three stack. A macro expands outside in, so for `@memo! foo(x)` inside a
# `@dynamic_progress` body this turns the still unexpanded `foo(x)` into
# `maybeprogress!(__progress__, foo, x)`, and `@memo!` makes that
# `maybememoize!(maybeprogress!, __progress__, foo, x)`, which has its own methods.
_call_rewrite(x, helper::Symbol, pre...) = x
function _call_rewrite(x::Expr, helper::Symbol, pre...)
    rw(a) = _call_rewrite(a, helper, pre...)
    parts = _call_parts(x)
    parts === nothing ? _map_evaluated(rw, x) : _helper_call(helper, pre..., map(rw, parts)...)
end

"""
    maybefetchindex!(progress, f, args...; kwargs...)

Dispatch helper used by `@fetch!` for call sites. The default just calls
`f(args...; kwargs...)`; the specialization for `IndexableProperty` preserves
the property's declaration-site cache policy while attaching progress:
ordinary properties route through [`fetchindex!`](@ref) (memoized + progress),
while `@fresh` properties route through [`maybeprogress!`](@ref) (fresh +
progress, with no cache read or write). It stands for a call written in the
source, so every keyword reaches the property. For a read with options, call
[`fetchindex!`](@ref) itself.
"""
maybefetchindex!(progress, f, args...; kwargs...) = f(args...; kwargs...)
maybefetchindex!(progress, p::IndexableProperty{name}, args...; kwargs...) where {name} =
    _never_cache(p.o, Val(name)) ? maybeprogress!(progress, p, args...; kwargs...) :
                                   fetchindex!(progress, p, _property_call_of(args, (; kwargs...)))

"""
    maybefetchproperty!(progress, o, name::Symbol)

Dispatch helper used by `@fetch!` for property accesses. For `@dynamicstruct`
instances, routes through [`fetchproperty!`](@ref) (cached + progress-tree
attachment). For indexed properties (IPs) and non-DO objects, falls through
to `getproperty(o, name)`.
"""
maybefetchproperty!(progress, o, name::Symbol) =
    hasfield(typeof(o), :cache) && getfield(o, :cache) isa PropertyCache ?
        fetchproperty!(progress, o, name) :
        getproperty(o, name)

# ── Implied progress (decision `0yvb74c`) ──────────────────────────────────────
#
# An unmarked property body is rewritten (`_implied_progress_rewrite`) so that every
# property read written in it — `obj.name`, `obj.ip(args…)`, and a bare sibling, which
# `walk_rhs` has made `__self__.name` — passes along the body's progress node
# (`__progress__`). The read is the ordinary read: it computes inline, a cache hit costs
# what it did, and nothing is spawned. When it computes or waits for a computation, that
# computation's node also shows under `progress` meanwhile (`get!`'s `link`); it keeps its
# place in its owner's tree.
#
# One method each, branching inside, so a call resolves statically even when `progress`
# or the receiver is untyped: a field read in a loop stays a field read.
@inline function _read_threaded(progress, o, ::Val{name}) where {name}
    progress isa Treebars.ProgressNode && _is_dynamic_object(o) || return getproperty(o, name)
    _getorcompute_linked(o, name, progress)
end

@inline function _call_threaded(progress, f, args...; kwargs...)
    f isa IndexableProperty && progress isa Treebars.ProgressNode || return f(args...; kwargs...)
    _call_threaded_ip(progress, f, args...; kwargs...)
end
# What the call form `ip(args…)` does, with the computation shown under `progress`: a
# memoized call links it while it computes or waits; a `@fresh` property's call gets its
# own node under `progress`, as under `@fetch!`.
_call_threaded_ip(progress, ip::IndexableProperty{name}, args...; kwargs...) where {name} =
    _never_cache(ip.o, Val(name)) ? maybeprogress!(progress, ip, args...; kwargs...) :
                                    _memoize_linked!(progress, ip, _property_call_of(args, (; kwargs...)))

# `getorcomputeproperty(o, name)` (what the generated `getproperty` calls) for a bare
# name, its computation shown under `link`.
_getorcompute_linked(o, name::Symbol, link) =
    _reads_field(o, name) ? getfield(o, name) :
                            _getorcompute_bare(o, name; link)

# Call-site `@memo!` / `@fresh` inside a rewritten body expand after the rewrite, so they
# see `_call_threaded(progress, callee, args…)`. Keep their meaning.
maybememoize!(::typeof(_call_threaded), progress, ip::IndexableProperty, args...; kwargs...) =
    _memoize_linked!(progress isa Treebars.ProgressNode ? progress : nothing, ip,
                     _property_call_of(args, (; kwargs...)))
maybememoize!(::typeof(_call_threaded), progress, f, args...; kwargs...) =
    _call_threaded(progress, f, args...; kwargs...)
maybefresh(::typeof(_call_threaded), progress, ip::IndexableProperty, args...; kwargs...) =
    maybeprogress!(progress, ip, args...; kwargs...)
maybefresh(::typeof(_call_threaded), progress, f, args...; kwargs...) =
    _call_threaded(progress, f, args...; kwargs...)

"""
    @fetch! progress expression

Thread property reads in `expression` through the progress-aware fetch helpers.
Indexed reads use [`fetchindex!`](@ref), scalar reads use [`fetchproperty!`](@ref),
and declaration-marked fresh properties retain their uncached policy through
[`maybeprogress!`](@ref). Non-property functions keep their ordinary call behavior.

With a Treebars progress node these reads block and attach the computation's
node beneath it. With `nothing` they use the ordinary access path. Property
bodies already attach their source-visible reads automatically.
"""
macro fetch!(progress_var, x)
    esc(_fetch_rewrite(progress_var, x))
end

# Every call becomes `maybefetchindex!(pv, callee, args…)` and every property access
# `maybefetchproperty!(pv, obj, name)`, including the accesses a named destructuring
# `(; a, b) = src` makes (`_destructure_rewrite`). That is the shape an inline child's
# forwarded parent properties take, `(; forwarded...) = __parent__`. Both helpers do
# the plain thing for a callee or an object that is not DynamicObjects'.
_fetch_rewrite(pv::Symbol, x) = x
function _fetch_rewrite(pv::Symbol, x::Expr)
    rw(a) = _fetch_rewrite(pv, a)
    read(src, name) = _helper_call(:maybefetchproperty!, pv, src, QuoteNode(name))
    parts = _call_parts(x)
    parts === nothing || return _helper_call(:maybefetchindex!, pv, map(rw, parts)...)
    Meta.isexpr(x, :parameters) && return _map_keywords(rw, _is_property_access, x)
    _is_property_access(x) && return read(rw(x.args[1]), x.args[2].value)
    rewritten = _destructure_rewrite(x, rw, read)
    rewritten === nothing ? _map_evaluated(rw, x) : rewritten
end

# Extract `(binding_lhs, name_symbol)` for each element of a `(;…)` destructure's
# `:parameters` block. Each element must be a bare `Symbol` (`a`) or a `::T`-typed
# name (`Expr(:(::), sym, T)`); for the typed case the binding keeps the `n::T`
# lhs while the fetched name is the bare `n`. Any other shape (kw-default, splat,
# nested) returns `nothing` so the caller bails to the generic passthrough.
function _fetch_destructure_binds(params::Expr)
    binds = Tuple{Any,Symbol}[]
    for a in params.args
        if a isa Symbol
            push!(binds, (a, a))
        elseif Meta.isexpr(a, :(::)) && length(a.args) == 2 && a.args[1] isa Symbol
            push!(binds, (a, a.args[1]))
        else
            return nothing
        end
    end
    return binds
end

# Named destructuring `(; a, b::T) = src` reads properties during lowering, so the
# body rewriters (`_fetch_rewrite`, `_implied_progress_rewrite`) make each read
# explicit as `read(s, name)`, with `rw` rewriting the source. Only a statement can
# become a block, so the destructure's position picks the shape:
#
#   (; a, b) = src            begin s = src; a = read(s, :a); b = read(s, :b); s end
#   local (; a, b) = src      begin local a, b; <the statement form> end   (and `global`)
#   let (; a, b) = src        let (a, b) = (s -> (read(s, :a), read(s, :b)))(src)
#   for (; a, b) in itr       for (a, b) in Generator(s -> (read(s, :a), read(s, :b)), itr)
#   [… for (; a, b) in itr]   the same per element; a filter keeps reading `a`, `b`
#
# Each keeps the plain destructure's scope, read order and value: the source is
# evaluated once, and the statement form returns it. `expand(src)` says whether a
# destructure of that source is rewritten at all. Another element shape (kw-default,
# splat, nested) or source keeps its target as written and only its source is
# rewritten. Returns `nothing` when `x` is none of these forms.
function _destructure_rewrite(x::Expr, rw, read, expand=Returns(true))
    binds = _named_destructure_binds(x, expand)
    binds === nothing || return _destructure_statement(binds, rw(x.args[2]), read)
    if Meta.isexpr(x, (:local, :global))
        any(a -> _named_destructure_binds(a, expand) !== nothing, x.args) || return nothing
        return Expr(:block, Any[_destructure_declaration(x.head, a, rw, read, expand) for a in x.args]...)
    elseif Meta.isexpr(x, :let) && length(x.args) == 2
        return Expr(:let, _destructure_header(x.args[1], rw, read, expand, _bind_reads), rw(x.args[2]))
    elseif Meta.isexpr(x, :for) && length(x.args) == 2
        return Expr(:for, _destructure_header(x.args[1], rw, read, expand, _iterate_reads), rw(x.args[2]))
    elseif Meta.isexpr(x, :generator)
        return Expr(:generator, rw(x.args[1]),
            Any[_destructure_header(a, rw, read, expand, _iterate_reads) for a in x.args[2:end]]...)
    end
    nothing
end
_bind_reads(reads, value) = Expr(:call, reads, value)
_iterate_reads(reads, itr) = Expr(:call, GlobalRef(Base, :Generator), reads, itr)
_named_destructure_binds(x, expand) = nothing
function _named_destructure_binds(x::Expr, expand)
    Meta.isexpr(x, :(=)) && Meta.isexpr(x.args[1], :tuple) && length(x.args[1].args) == 1 &&
        Meta.isexpr(x.args[1].args[1], :parameters) && expand(x.args[2]) || return nothing
    _fetch_destructure_binds(x.args[1].args[1])
end
function _destructure_statement(binds, src_value, read)
    src = gensym(:destructure_src)
    block = Expr(:block, :($src = $src_value))
    for (lhs, nm) in binds
        push!(block.args, :($lhs = $(read(src, nm))))
    end
    push!(block.args, src)
    block
end
# One argument of `local` / `global`: the names are declared before the statement form.
function _destructure_declaration(head, arg, rw, read, expand)
    binds = _named_destructure_binds(arg, expand)
    binds === nothing && return Expr(head, rw(arg))
    Expr(:block, Expr(head, Any[nm for (_, nm) in binds]...), _destructure_statement(binds, rw(arg.args[2]), read))
end
# A binding of a `let`, `for` or comprehension header: the target is a declaration,
# only the value is rewritten. A named destructure binds the tuple of its reads,
# which `wrap(reads, value)` applies to the bound value or to each iterated element.
_destructure_header(x, rw, read, expand, wrap) = x
function _destructure_header(x::Expr, rw, read, expand, wrap)
    header(a) = _destructure_header(a, rw, read, expand, wrap)
    Meta.isexpr(x, :block) && return Expr(:block, Any[header(a) for a in x.args]...)
    Meta.isexpr(x, :filter) && return Expr(:filter, rw(x.args[1]), Any[header(a) for a in x.args[2:end]]...)
    Meta.isexpr(x, :(=)) && length(x.args) == 2 || return x
    binds = _named_destructure_binds(x, expand)
    binds === nothing && return Expr(:(=), x.args[1], rw(x.args[2]))
    s = gensym(:destructure_src)
    reads = Expr(:(->), s, Expr(:tuple, Any[read(s, nm) for (_, nm) in binds]...))
    Expr(:(=), Expr(:tuple, Any[lhs for (lhs, _) in binds]...), wrap(reads, rw(x.args[2])))
end

# True iff `x` is a direct self-property / self-IP access `__self__.name` — the
# shape `walk_rhs` rewrites a bare sibling reference into.
_is_self_access(x) = Meta.isexpr(x, :.) && length(x.args) == 2 &&
    x.args[1] === :__self__ && x.args[2] isa QuoteNode

# `@progress` property-marker self-access rewrite (decision w0rn26 → A).
#
# A focused post-`walk_rhs` pass for the `@progress` body-wrap: rewrites ONLY the
# self-property / self-IP accesses `walk_rhs` already resolved to `__self__.X`,
# threading `__progress__` (the var the enclosing `Treebars.@progress __status__
# begin…end` binds) so each self-access hangs its progress node under the ambient
# phase. Foreign calls, locals, and accesses on other objects are left untouched —
# this is "less exhaustive than @dynamic_progress": it follows only the
# property-dependency tree, never wraps foreign work.
#
# Distinct from `_fetch_rewrite` (which wraps EVERY call/access): here a self-IP
# call keeps its `__self__.X` callee LITERAL (not itself rewritten to
# `maybefetchproperty!`), and only `__self__`-rooted accesses are touched. The
# `__progress__` references are emitted LITERALLY in source, so Treebars'
# outside-in `@progress` walker renames them — sidestepping the `fecc238`
# dangling-`__progress__` footgun that killed the 1-arg `@fetch!`.
_progress_self_rewrite(x) = x
function _progress_self_rewrite(x::Expr)
    parts = _call_parts(x)
    if parts !== nothing && _is_self_access(parts[1])
        return _helper_call(:maybefetchindex!, :__progress__, parts[1],
            map(_progress_self_rewrite, parts[2:end])...)
    end
    Meta.isexpr(x, :parameters) && return _map_keywords(_progress_self_rewrite, _is_self_access, x)
    _is_self_access(x) && return _helper_call(:maybefetchproperty!, :__progress__, x.args...)
    _map_evaluated(_progress_self_rewrite, x)
end

# ── Implied progress: the unmarked-body rewrite (decision `0yvb74c`) ──────────
#
# Every property read written in an unmarked body nests under the body's progress
# node. After `walk_rhs` (bare siblings are already `__self__.name`):
#
#   obj.name         -> _read_threaded(__progress__, obj, Val(:name))
#   obj.ip(args...)  -> _call_threaded(__progress__, obj.ip, args...)
#
# Any receiver, not only `__self__`: another object's property (`model.fit()`)
# nests too. Ordinary calls (`sum`, arithmetic, helpers, constructors) stay calls,
# with only their arguments walked; a read inside a helper is the helper's own
# business. Syntax that is not an evaluation is left alone: assignment and local
# function targets, quoted code (bar its interpolations), type positions. Keyword
# shorthand, `do` blocks, broadcast calls and named destructuring keep their meaning.
# Ported from the
# isolated lane `kb-impl/DynamicObjects-snag.semantic-app-req-fafc83a2`
# (`3b2f9e7`..`1203b44c`), which emitted the spawning `maybefetch*` helpers.
# `self=false` (an `@progress` body, whose marker already threads `__self__` reads
# through `_progress_self_rewrite`) leaves `__self__`-rooted reads as written and
# rewrites only reads on other objects.
_implied_progress_rewrite(pv::Symbol, x, self::Bool=true) = x
function _implied_progress_rewrite(pv::Symbol, x::Expr, self::Bool=true)
    rw(a) = _implied_progress_rewrite(pv, a, self)
    threads(access) = _is_property_access(access) && (self || access.args[1] !== :__self__)
    Meta.isexpr(x, (:curly, :where)) && return x
    if Meta.isexpr(x, :(::))
        return length(x.args) == 2 ? Expr(:(::), rw(x.args[1]), x.args[2]) : x
    end

    # A macro's arguments are only walked when it evaluates them as ordinary code;
    # anything else may read its arguments as syntax (`@.` would broadcast the
    # inserted helper call, `@ccall` parses a signature), so it is left as written.
    if Meta.isexpr(x, :macrocall)
        (length(x.args) <= 2 || !_implied_progress_macro(x.args[1])) && return x
        return Expr(:macrocall, x.args[1], x.args[2], Any[rw(a) for a in x.args[3:end]]...)
    end

    # Local function and lambda signatures are declarations: rewrite the body only.
    if Meta.isexpr(x, (:function, :(->))) && length(x.args) == 2
        return Expr(x.head, x.args[1], rw(x.args[2]))
    end

    # Named destructuring reads properties during lowering. Evaluate the source once
    # and make each read explicit, in statements, declarations and binding headers.
    rewritten = _destructure_rewrite(x, rw, (src, nm) -> _read_threaded_expr(pv, src, nm),
        src -> self || src !== :__self__)
    rewritten === nothing || return rewritten

    # Never rewrite an assignment target (including short-form method signatures and
    # dotted or compound assignment); the right-hand side is an evaluation.
    if length(x.args) >= 2 && _is_assignment_head(x.head)
        return Expr(x.head, x.args[1], Any[rw(a) for a in x.args[2:end]]...)
    end

    # `obj.f(args...)`, with or without a `do` block: keep the callee `obj.f` itself, so
    # the helper receives the `IndexableProperty`; its receiver and the arguments are
    # walked. Any other call stays the call it is.
    parts = _call_parts(x)
    if parts !== nothing
        callee, args = parts[1], Any[rw(a) for a in parts[2:end]]
        threads(callee) && return _helper_call(:_call_threaded,
            pv, _implied_progress_callee(pv, callee, self), args...)
        _is_property_access(callee) || (callee = rw(callee))
        Meta.isexpr(x, :do) || return fixcall(Expr(:call, callee, args...))
        return Expr(:do, fixcall(Expr(:call, callee, args[2:end]...)), args[1])
    end

    # Broadcast `obj.f.(args...)`: the progress node and the callee are scalars (a
    # `ProgressNode` is iterable); a `:parameters` block stays first in the tuple.
    if Meta.isexpr(x, :.) && length(x.args) == 2 && Meta.isexpr(x.args[2], :tuple)
        callee = x.args[1]
        args = Any[rw(a) for a in x.args[2].args]
        if threads(callee)
            params = Any[a for a in args if Meta.isexpr(a, :parameters)]
            positional = Any[a for a in args if !Meta.isexpr(a, :parameters)]
            return Expr(:., GlobalRef(@__MODULE__, :_call_threaded),
                Expr(:tuple, params...,
                    Expr(:call, GlobalRef(Core, :Ref), pv),
                    Expr(:call, GlobalRef(Core, :Ref), _implied_progress_callee(pv, callee, self)),
                    positional...))
        end
        _is_property_access(callee) || (callee = rw(callee))
        return Expr(:., callee, Expr(:tuple, args...))
    end

    Meta.isexpr(x, :parameters) && return _map_keywords(rw, threads, x)
    threads(x) && return _read_threaded_expr(pv, rw(x.args[1]), x.args[2].value)
    _map_evaluated(rw, x)
end

_read_threaded_expr(pv::Symbol, receiver, name::Symbol) =
    Expr(:call, GlobalRef(@__MODULE__, :_read_threaded), pv, receiver,
         Expr(:call, Expr(:curly, GlobalRef(Base, :Val), QuoteNode(name))))

# The callee of `obj.f(...)` with its receiver walked and `.f` itself kept literal.
_implied_progress_callee(pv::Symbol, x::Expr, self::Bool=true) =
    Expr(:., _implied_progress_rewrite(pv, x.args[1], self), x.args[2])

# A syntactic property access `obj.name`, as opposed to broadcast `f.(xs)`.
_is_property_access(x) = Meta.isexpr(x, :.) && length(x.args) == 2 && x.args[2] isa QuoteNode
# `root.a.b` as `(root, [:a, :b])`; an expression that is no property access is its own root.
function _dot_chain(x)
    names = Symbol[]
    while _is_property_access(x) && x.args[2].value isa Symbol
        pushfirst!(names, x.args[2].value)
        x = x.args[1]
    end
    x, names
end

_is_assignment_head(head) = head isa Symbol && head !== :kw && endswith(String(head), "=")

# A progress-family marker on a declaration owns its body; the implied rewrite stands down.
const _PROGRESS_MARKERS =
    (Symbol("@progress"), Symbol("@PROGRESS"), Symbol("@fetch!"), Symbol("@dynamic_progress"))
_is_progress_marked(macros) = any(m -> m in macros, _PROGRESS_MARKERS)

# `Mod.@name __status__ body`, the form in which a progress marker wraps a declaration.
_status_macrocall(mod, name, lnn, body) = Expr(:macrocall, GlobalRef(mod, Symbol(name)),
    something(lnn, LineNumberNode(0, :unknown)), :__status__, body)
# Treebars takes a phase marker only as a direct statement of the block it wraps, so a
# body that already is one is not wrapped again.
_as_block(x) = Meta.isexpr(x, :block) ? x : Expr(:block, x)

# `@cached` and `@mmap` both persist a property to disk.
_is_disk_cached(macros) = Symbol("@cached") in macros || Symbol("@mmap") in macros

# DO's own declaration markers that act on a right-hand side: each changes how a
# property's BODY is computed, cached, queued or stored, so on a declaration
# without one it would be silently inert, and `@dynamicstruct` refuses it by name.
# Deliberately not a list of allowed markers: a marker DO does not own belongs to
# a downstream consumer (`@include`, `@get`, …) and stays captured in `meta(T)`
# for it, rhs or not. `@versioned` is DO's own but means something on a fixed
# field (a cache-version dimension), so it is absent here.
const _RHS_ACTING_MARKERS = Set{Symbol}((
    _PROGRESS_MARKERS...,
    Symbol("@cached"), Symbol("@mmap"), Symbol("@fresh"), Symbol("@queued"),
    Symbol("@state"), Symbol("@struct"), Symbol("@options"),
))

# The unmarked body inside `Treebars.@progress_scope __status__ …` (decision `0r44qxt`): it
# binds `__progress__` to the body's node for the rewritten reads and runs inline
# `@progress "phase"` lines, while loops stay plain. An explicit
# `@progress "label" for …` still counts.
_implied_progress_wrap(body, lnn) =
    Expr(:macrocall, GlobalRef(Treebars, Symbol("@progress_scope")), lnn, :__status__,
         _progress_body_block(body))

# The body as a block the Treebars walker can safely lower. A string in statement position
# would read as a phase label, so it becomes `identity("…")` (same value). A non-block
# body is block-wrapped, so a bare comprehension stays a value. A block body is rebuilt in
# place, keeping inline phase markers direct statements of the scope (`1ce8892`).
_progress_safe_stmt(x) = x
_progress_safe_stmt(x::String) = Expr(:call, GlobalRef(Base, :identity), x)
_progress_safe_stmt(x::Expr) =
    Meta.isexpr(x, :string) ? Expr(:call, GlobalRef(Base, :identity), x) : x
_progress_body_block(rhs) = Meta.isexpr(rhs, :block) ?
    Expr(:block, Any[_progress_safe_stmt(a) for a in rhs.args]...) :
    Expr(:block, _progress_safe_stmt(rhs))

# Macros whose arguments are evaluated as ordinary code, so reads in them nest.
# `@memo!` / `@fresh` keep their meaning through their `_call_threaded` arms.
_implied_progress_macro(head) = _macro_basename(head) in (
    Symbol("@memo!"), Symbol("@fresh"), Symbol("@progress"), Symbol("@phases"),
    Symbol("@inbounds"), Symbol("@views"), Symbol("@view"), Symbol("@simd"),
    Symbol("@fastmath"), Symbol("@inline"), Symbol("@noinline"),
    Symbol("@spawn"), Symbol("@async"), Symbol("@sync"), Symbol("@threads"), Symbol("@lock"),
    Symbol("@assert"), Symbol("@show"), Symbol("@time"), Symbol("@timed"),
    Symbol("@elapsed"), Symbol("@allocated"),
    Symbol("@info"), Symbol("@debug"), Symbol("@warn"), Symbol("@error"), Symbol("@logmsg"))
_macro_basename(head::Symbol) = head
_macro_basename(head::GlobalRef) = head.name
_macro_basename(head::Expr) = _is_property_access(head) ? head.args[2].value : nothing
_macro_basename(head) = nothing

"""
    noprogress(f, args...; kwargs...)

Opt out of dynamic progress wrapping at a specific call site. Inside an IP
body annotated with `@dynamic_progress`, every call is rewritten to
`maybeprogress!(__progress__, callee, args…)`. Writing `noprogress(f, args…)`
makes the rewriter emit `maybeprogress!(__progress__, noprogress, f, args…)`,
which dispatches to a method that just runs `f(args…)` without any progress
attachment.

Note the argument shape: `noprogress(f, args…)` (comma-separated callee and
its args), not `noprogress(f(args…))` — the latter would still wrap `f(args…)`
under the body-wide rewrite before `noprogress` ever sees it.

Outside a `@dynamic_progress` body, `noprogress(f, args…)` is just `f(args…)`.
"""
noprogress(f, args...; kwargs...) = f(args...; kwargs...)

"""
    maybeprogress!(progress, callee, args…; kwargs...)

Runtime dispatch arm for `@dynamic_progress`-rewritten call sites. The
rewriter wraps every call as `maybeprogress!(__progress__, callee, args…)`,
where `__progress__` resolves to the current Treebars progress context (the
enclosing IP's `__status__` at top level; a nested `@progress` block re-binds
it to that block's node). Dispatch on `callee`:

- `callee::IndexableProperty` — open a per-call substatus rooted at
  `progress`, run the IP body inside it (no caching).
- `callee::typeof(noprogress)` — opt-out, calls through (`noprogress(f, args…)`).
- anything else — plain `callee(args…; kwargs…)`.

The caching stack — `@memo! foo(x)` inside a `@dynamic_progress` body —
lands at `maybememoize!(maybeprogress!, progress, callee, args…)` after
natural macro expansion order, and is handled by the corresponding
`maybememoize!` dispatch arms (see above).

`progress === nothing` is fine throughout — the `_default_substatus` /
`fetchindex!` paths have explicit `::Nothing` fallbacks.
"""
maybeprogress!(progress, f, args...; kwargs...) = f(args...; kwargs...)

maybeprogress!(progress, ::typeof(noprogress), f, args...; kwargs...) =
    f(args...; kwargs...)

# Call-site markers expand after the progress rewrite. The first argument
# is then the progress helper, and the indexed property follows the node.
# Keep the node while applying the explicit cache policy. Plain callees
# already pass through the generic methods above.
maybememoize!(::Union{typeof(maybeprogress!),typeof(maybefetchindex!)}, progress,
              ip::IndexableProperty, args...; kwargs...) =
    fetchindex!(progress, ip, _property_call_of(args, (; kwargs...)))
maybefresh(::typeof(maybefetchindex!), progress, ip::IndexableProperty, args...; kwargs...) =
    maybeprogress!(progress, ip, args...; kwargs...)

maybeprogress!(progress, ip::IndexableProperty{name}, indices...; kwargs...) where {name} = begin
    o = ip.o
    # Per-call substatus, parented under `progress` (instead of the default
    # `o.__status__`). When `progress === nothing` this returns `nothing` and
    # everything downstream falls back to the standard `o.__status__` flow
    # inside `_computeproperty`. The label/inline decision lives in
    # `_default_substatus` (gated on the property's docstring). The node is created
    # pending and started by `_fresh_through` when the computation runs, so a call
    # waiting for a job-queue slot does not render as running.
    s = _default_substatus(progress, o, name, indices...; __pending__=true, kwargs...)
    compute = _FreshCompute(o, name, indices, (; kwargs...), s)
    try
        rv = _fresh_through(property_executor(o, Val(name)), compute, s)
        _finish_compute_status!(compute, s)
        rv
    catch e
        _fail_compute_status!(compute, s, e)
        rethrow()
    end
end

"""
    @dynamic_progress progress_var body

Rewrite every `:call` inside `body` as
`maybeprogress!(progress_var, callee, args…)`. Returns the rewritten body
unchanged otherwise. The caller is responsible for binding
`progress_var` — e.g. via `Treebars.@progress progress_var body` — and
for keeping DO free of a hard `Treebars` dependency.

`maybeprogress!` dispatches on `progress_var`'s runtime type: a
`Treebars.ProgressNode` (when the caller has wrapped in `Tb.@progress`)
opens per-call substatuses; `noprogress` opts out; anything else
collapses to a plain `f(args…)`. The macro itself doesn't care which.

In `@dynamicstruct`, a property marker `@dynamic_progress` lowers to

    prop() = @dynamic_progress __status__ body

where `__status__` is the IP caller's bound progress context (or
`nothing`).

Standalone:

    Treebars.@progress my_status begin
        @dynamic_progress my_status begin
            a = foo(x)           # → maybeprogress!(my_status, foo, x)
            b = @memo! bar(y)    # cached + progress (see `maybememoize!`)
            a + b
        end
    end
"""
macro dynamic_progress(progress_var, body)
    progress_var isa Symbol ||
        error("@dynamic_progress: progress var must be a Symbol, got $(progress_var)")
    esc(_call_rewrite(body, :maybeprogress!, progress_var))
end

# A value mutated in place since it was computed has no recompute path either: a
# torn write would be recomputed from scratch, silently dropping the mutation.
persist(v, args...; kwargs...) = _persist_store(get_cache_path(args...; kwargs...), v)

"""
    DynamicObjects.clear_cache!(o, name::Symbol) -> Vector{Symbol}
    DynamicObjects.clear_cache!(o, name::Symbol, indices...; kwargs...)
    DynamicObjects.clear_cache!(o, name::Symbol, call::PropertyCall)

The function behind [`@clear_cache!`](@ref), for a property name only known at
run time (`DynamicObjects.clear_cache!(prep, stage_root)`). Not exported.

With a name alone it drops the whole property **and everything derived from
it**: `name` and its transitive `dependents` — the memory value (every
entry of an indexed property), every disk entry of a `@cached` / `@mmap` one
(including entries an earlier process wrote), and shared remount work — so the
next read of any of them recomputes. Every other property keeps its value.
A recorded failure is dropped like a value, so a poll computes afresh instead of
throwing it again. Returns the names that held a value (in memory or on disk) or
a failure, sorted.

With indices, kwargs or a [`PropertyCall`](@ref) it drops exactly that one entry,
as [`invalidate!`](@ref) does, and returns `nothing`. Use `PropertyCall()` for
the entry with no arguments.
"""
function clear_cache!(o, name::Symbol, indices...; kwargs...)
    isempty(indices) && isempty(kwargs) && return _clear_property!(o, name)
    _invalidate_entry!(o, name, _property_call(indices, (; kwargs...)))
end
function _clear_property!(o, name::Symbol)
    _with_worker_invalidation(o) do address
        names = _invalidate_property!(o, name)
        _forward_invalidation(address, :clear_cache!, name)
        names
    end
end

# The macro and worker messages already supply the property's exact arguments.
# A single PropertyCall here is itself the index, even beside other keywords.
_clear_cache_entry!(o, name::Symbol, indices...; kwargs...) =
    _invalidate_entry!(o, name, _property_call_of(indices, (; kwargs...)))
function _invalidate_entry!(o, name, call::PropertyCall)
    v = get(getfield(o, :cache).cache, name, nothing)
    v isa IndexableProperty ? invalidate!(v, call) : _invalidate_entry!(o, name, call, nothing)
end
"""
    @clear_cache! object.property
    @clear_cache! object.property(arguments...)

The dot form clears the whole property and its transitive declared dependents,
including memory values and disk files. The call form clears only the selected
indexed entry, even for `@clear_cache! object.property()`. Arguments have the
same meaning as in the original call, including a [`PropertyCall`](@ref) passed
as an index. Inside a `@dynamicstruct` body the object prefix may be omitted.

A clear retracts in-flight entries without cancelling their running bodies.
Their original callers may still receive a result, but those computations cannot
publish into the cleared cache; waiters resolve against the current entry.
Clearing an indexed property retains its wrapper and empties its subcache in place.

An explicit whole-property clear also resets state or constructor-seeded values
for that property. By contrast, [`clear_mem_caches!`](@ref) retains instance state
and restores constructor inputs. Use [`prune_mem_caches!`](@ref) for memory
reclamation that does not invalidate dependents.
"""
macro clear_cache!(x)
    cache_f_expr(x; f=_clear_property!, entry=_clear_cache_entry!) |> esc
end

isfixed(kv::Pair) = isfixed(kv[2])
isfixed(info::NamedTuple) = isnothing(info.rhs)

# Per-element handler for the `:local` branch of `walk_rhs` — register
# Symbol locals via dispatch instead of an `if arg isa Symbol …` chain
# inside the loop body. Tuple-Expr leaves go through `_push_if_symbol!`,
# assignments through `_walk_local_assign!`.
_walk_local_arg!(arg::Symbol; locals, kwargs...) = (push!(locals, arg); arg)
_walk_local_arg!(arg; locals, properties, lnn) = walk_rhs(arg; locals, properties, lnn)
function _walk_local_arg!(arg::Expr; locals, properties, lnn)
    if Meta.isexpr(arg, :(=))
        return _walk_local_assign!(arg.args[1], arg, locals, properties, lnn)
    elseif Meta.isexpr(arg, :tuple)
        foreach(s -> _push_if_symbol!(locals, s), arg.args)
        return arg
    end
    walk_rhs(arg; locals, properties, lnn)
end
_walk_local_assign!(lhs::Symbol, arg, locals, properties, lnn) =
    (push!(locals, lhs); Expr(:(=), lhs, walk_rhs(arg.args[2]; locals, properties, lnn)))
# `local x::T = …`, `local (a, b) = …`, `local (; a, b) = …`: every name the target
# binds is declared local, so the assignment is no cache write and later reads stay local.
_walk_local_assign!(lhs, arg, locals, properties, lnn) =
    (union!(locals, extractnames([lhs])); walk_rhs(arg; locals, properties, lnn))
_push_if_symbol!(locals, s::Symbol) = (push!(locals, s); nothing)
_push_if_symbol!(_, _) = nothing

# A local method definition is an ordinary Julia binding: `name(args) = …` and
# `function name(args) … end` make `name` local in the ENCLOSING scope, and the
# parameters (plus `where` type parameters) local in the body. `_method_call`
# returns the `name(args)` inside a signature's `where` clauses and return
# annotation, or `nothing` when `sig` is not a method signature (a plain, typed or
# destructuring assignment LHS). Only `function` admits the `:tuple` (anonymous)
# signature: in an assignment a tuple LHS destructures.
_method_call(sig; anonymous=false) = nothing
function _method_call(sig::Expr; anonymous=false)
    Meta.isexpr(sig, :call) && return sig
    anonymous && Meta.isexpr(sig, :tuple) && return sig
    Meta.isexpr(sig, :where) || Meta.isexpr(sig, :(::), 2) || return nothing
    _method_call(sig.args[1]; anonymous)
end

# The name a `where` clause or a type-parameter list declares: `T`, `T<:S`, `T>:S`
# or `L<:T<:U`; `nothing` for a parameter that declares none.
_type_param_name(p) = nothing
_type_param_name(p::Symbol) = p
_type_param_name(p::Expr) =
    Meta.isexpr(p, (:<:, :>:), 2) ? _type_param_name(p.args[1]) :
    Meta.isexpr(p, :comparison, 5) ? _type_param_name(p.args[3]) : nothing

# A method or lambda signature with each default value replaced by `f(default)`.
# Everything else in a signature declares a name or a type and stays as written.
# `bind!(name)` is called for each name in the order Julia brings it into scope, so
# when `f` sees a default, exactly the type parameters and the arguments before it
# are bound (keywords come last, though they are written first in the `Expr`).
_map_signature(f, bind!, sig) = sig
_map_signature(f, bind!, sig::Symbol) = (bind!(sig); sig)
function _map_signature(f, bind!, sig::Expr)
    if Meta.isexpr(sig, :where)
        foreach(bind!, Iterators.filter(!isnothing, Iterators.map(_type_param_name, sig.args[2:end])))
        Expr(:where, _map_signature(f, bind!, sig.args[1]), sig.args[2:end]...)
    elseif Meta.isexpr(sig, :call)
        Expr(:call, sig.args[1], _map_signature_args(f, bind!, sig.args[2:end])...)
    elseif Meta.isexpr(sig, (:tuple, :block, :parameters))
        Expr(sig.head, _map_signature_args(f, bind!, sig.args)...)
    elseif Meta.isexpr(sig, (:kw, :(=)), 2)
        default = f(sig.args[2])
        Expr(sig.head, _map_signature(f, bind!, sig.args[1]), default)
    elseif Meta.isexpr(sig, (:(::), :...))
        length(sig.args) == 2 || Meta.isexpr(sig, :...) || return sig    # anonymous `::T`
        Expr(sig.head, _map_signature(f, bind!, sig.args[1]), sig.args[2:end]...)
    elseif Meta.isexpr(sig, :macrocall)    # `@nospecialize(x)`
        Expr(:macrocall, sig.args[1:end-1]..., _map_signature(f, bind!, sig.args[end]))
    else
        error("unsupported argument `$sig` in a method or lambda signature")
    end
end
function _map_signature_args(f, bind!, args)
    mapped = Vector{Any}(undef, length(args))
    for keywords in (false, true), i in eachindex(args)
        Meta.isexpr(args[i], :parameters) == keywords || continue
        mapped[i] = _map_signature(f, bind!, args[i])
    end
    mapped
end

# Walk a signature's defaults and return it with the scope of its body: `locals` plus
# every name the signature binds. `locals` itself is left alone.
function _walk_signature(sig; locals, properties, lnn)
    scope = Set{Symbol}(locals)
    walked = _map_signature(d -> walk_rhs(d; locals=scope, properties, lnn), n -> push!(scope, n), sig)
    walked, scope
end
# Walk a local method definition `head(sig, body…)`: the method's name is bound in the
# enclosing scope (mutating `locals`, as `local name` does) before anything else.
function _walk_local_method(head, sig, body...; locals, properties, lnn)
    call = _method_call(sig; anonymous=head === :function)
    Meta.isexpr(call, :call) && _push_if_symbol!(locals, call.args[1])
    walked, scope = _walk_signature(sig; locals, properties, lnn)
    Expr(head, walked, Any[walk_rhs(b; locals=scope, properties, lnn) for b in body]...)
end

# Per-element handler for the trailing-else branch of `walk_rhs(::Expr)`.
# LineNumberNode arms record the LNN into a Ref so subsequent siblings
# pick it up; everything else recurses with the most recent LNN. Avoids
# the `if arg isa LineNumberNode` mutating-closure pattern.
_walk_with_lnn_tracking!(arg::LineNumberNode, ref, locals, properties) = (ref[] = arg; arg)
_walk_with_lnn_tracking!(arg, ref, locals, properties) =
    walk_rhs(arg; locals, properties, lnn=ref[])

walk_rhs(e; kwargs...) = e
walk_rhs(e::Expr; locals, properties, lnn=nothing) = if e.head == :let
    # `let` opens a new scope: its bindings, and whatever its body binds
    # (`local x`, a local method), stay inside it.
    inner = copy(locals)
    !Meta.isexpr(e.args[1], :block) && (e.args[1] = Expr(:block, e.args[1]))
    map!(e.args[1].args, e.args[1].args) do arg
        arg = _normalize_let_binding(arg)
        @assert Meta.isexpr(arg, :(=))
        name = arg.args[1]
        isnothing(_method_call(name)) ||
            return _walk_local_method(:(=), name, arg.args[2]; locals=inner, properties, lnn)
        rhs = walk_rhs(arg.args[2]; locals=inner, properties, lnn)
        union!(inner, extractnames([name]))   # `x`, `x::T`, `(a, b)`
        Expr(:(=), name, rhs)
    end
    e.args[2] = walk_rhs(e.args[2]; locals=inner, properties, lnn)
    e
elseif e.head == :while
    # A `while` body is a new scope; its condition is evaluated outside it.
    Expr(:while, walk_rhs(e.args[1]; locals, properties, lnn),
        walk_rhs(e.args[2]; locals=copy(locals), properties, lnn))
elseif e.head == :(->)
    # Lambda: first arg is parameter(s), second is body, where they are local.
    sig, scope = _walk_signature(e.args[1]; locals, properties, lnn)
    Expr(e.head, sig, walk_rhs(e.args[2]; locals=scope, properties, lnn))
elseif e.head == :for
    # Each range sees the enclosing scope and earlier iterators, but not its
    # own binding or later ones. Keep those names local to this loop.
    # Multi-iterator: for x in xs, y in ys → args[1] is a :block of :(=)
    iter_block = e.args[1]
    iters = Meta.isexpr(iter_block, :block) ? iter_block.args : [iter_block]
    new_locals = copy(locals)
    walked_iters = map(iters) do it
        range = walk_rhs(it.args[2]; locals=new_locals, properties, lnn)
        union!(new_locals, extractnames([it.args[1]]))
        Expr(:(=), it.args[1], range)
    end
    walked_iter_block = Meta.isexpr(iter_block, :block) ? Expr(:block, walked_iters...) : walked_iters[1]
    walked_body = walk_rhs(e.args[2]; locals=new_locals, properties, lnn)
    Expr(:for, walked_iter_block, walked_body)
elseif e.head == :generator
    # x for x in range — iterator var(s) are local in the body expression
    # args[1] = body, args[2:end] = Expr(:(=), var, range) or Expr(:filter, cond, Expr(:(=), ...) ...)
    raw_iters = e.args[2:end]
    # Extract all :(=) iterators, unwrapping :filter
    all_eq = Expr[]
    for it in raw_iters
        if Meta.isexpr(it, :filter)
            append!(all_eq, filter(a -> Meta.isexpr(a, :(=)), it.args))
        elseif Meta.isexpr(it, :(=))
            push!(all_eq, it)
        end
    end
    ls = isempty(all_eq) ? Set{Symbol}() : mapreduce(it -> extractnames([it.args[1]]), union, all_eq)
    new_locals = union(locals, ls)
    walked_body = walk_rhs(e.args[1]; locals=new_locals, properties, lnn)
    walked_iters = map(raw_iters) do it
        if Meta.isexpr(it, :filter)
            # filter args: condition, then :(=) iterators
            walked_args = map(it.args) do a
                if Meta.isexpr(a, :(=))
                    Expr(:(=), a.args[1], walk_rhs(a.args[2]; locals, properties, lnn))
                else
                    walk_rhs(a; locals=new_locals, properties, lnn)
                end
            end
            Expr(:filter, walked_args...)
        else
            Expr(:(=), it.args[1], walk_rhs(it.args[2]; locals, properties, lnn))
        end
    end
    Expr(:generator, walked_body, walked_iters...)
elseif e.head == :function
    # `function g(x) … end` (any signature shape): `g` is local in the enclosing
    # scope, `g` and the params in the body. `function g end` declares a local
    # generic function; an anonymous `function (x) … end` binds only `x`.
    if length(e.args) == 1
        _push_if_symbol!(locals, e.args[1])
        e
    else
        _walk_local_method(:function, e.args...; locals, properties, lnn)
    end
elseif e.head == :try
    # try; body; catch e; catch_body; [finally; finally_body;] [else; else_body;] end
    # args: [try_body, catch_var, catch_body, [finally_body or false, [else_body]]]
    # Every block is its own scope; the catch variable is local to the catch block.
    catch_var = e.args[2]  # Symbol or false
    catch_locals = catch_var === false ? copy(locals) : union(locals, Set([catch_var]))
    walked = Any[walk_rhs(e.args[1]; locals=copy(locals), properties, lnn), catch_var,
        walk_rhs(e.args[3]; locals=catch_locals, properties, lnn)]
    for block in e.args[4:end]
        push!(walked, walk_rhs(block; locals=copy(locals), properties, lnn))
    end
    Expr(:try, walked...)
elseif e.head in (:kw, :(=))
    if !isnothing(_method_call(e.args[1]))
        # Local method definition `f(x) = …` (also `f(x)::T = …`, `f(x) where T = …`):
        # `f` is local in the enclosing scope, `f` and the params in the body.
        _walk_local_method(e.head, e.args...; locals, properties, lnn)
    else
        # Warn if assigning to a property name inside a block — likely intended as local
        lhs = e.args[1]
        if e.head == :(=)
            shadowed = _shadowed_lhs(lhs, properties, locals)
            for s in shadowed
                loc = isnothing(lnn) ? "" : " (near $(lnn.file):$(lnn.line))"
                error("Assignment to `$s` in a property RHS shadows property `$s`$loc. This writes to the property cache, not a local variable. Declare it with `local $s` (or `local $s = ...`) or use `let $s = ...` to make it a local.")
            end
        end
        Expr(e.head, _map_target(a -> walk_rhs(a; locals, properties, lnn), lhs),
            walk_rhs.(e.args[2:end]; locals, properties, lnn)...)
    end
elseif e.head == :quote
    _map_interpolations(a -> walk_rhs(a; locals, properties, lnn), e)
elseif e.head == :local
    # `local x`, `local x, y, z`, or `local x = expr` — add names to the local
    # scope so subsequent assignments don't hit the property cache.
    walked = map(arg -> _walk_local_arg!(arg; locals, properties, lnn), e.args)
    Expr(:local, walked...)
elseif e.head == :tuple
    # Named tuple: (x=1, y=2) — :(=) children are field definitions, not assignments.
    # Walk only the values, not the keys.
    walked = map(e.args) do arg
        if Meta.isexpr(arg, :(=))
            Expr(:(=), arg.args[1], walk_rhs(arg.args[2]; locals, properties, lnn))
        else
            walk_rhs(arg; locals, properties, lnn)
        end
    end
    Expr(:tuple, walked...)
else
    # Track LineNumberNodes for better warning locations. Dispatch on
    # the arg type via `_walk_with_lnn_tracking!` (LNN method updates
    # the Ref; the fallback walks the arg with the current LNN) instead
    # of branching on `isa` inside the loop body.
    ref_lnn = Ref{Any}(lnn)
    walked = map(arg -> _walk_with_lnn_tracking!(arg, ref_lnn, locals, properties), e.args)
    Expr(e.head, walked...)
end
walk_rhs(e::Symbol; locals, properties, lnn=nothing) = if (e in properties) && !(e in locals)
    :(__self__.$e)
else
    e
end

# --- Static dependency extraction (for `property_source_info` + `remake` carry-over) ---
# `walk_rhs` has already rewritten every in-scope bare property/field reference to
# `__self__.<name>`, so a property's dependencies on the object's own state are
# exactly the `__self__.<name>` accesses left in its walked RHS. `_collect_self_deps!`
# harvests those names into `deps` and returns whether the RHS reaches object state
# *opaquely* — any residual bare `__self__` (handed to a helper, `getfield(__self__,
# dynamic)`, `__self__.$(expr)`) the static scan cannot attribute to a named field.
# An opaque reach means `deps` is NOT a sound over-approximation, so callers that
# rely on soundness (carry-over) must treat the property as always-invalidated.
function _collect_self_deps!(deps::Set{Symbol}, e)
    opaque = Ref(false)
    _collect_self_deps_walk!(deps, opaque, e)
    opaque[]
end
function _collect_self_deps_walk!(deps::Set{Symbol}, opaque::Ref{Bool}, e)
    if e isa Symbol
        e === :__self__ && (opaque[] = true)
    elseif e isa Expr
        if e.head === :. && length(e.args) == 2 && e.args[1] === :__self__ && e.args[2] isa QuoteNode
            push!(deps, e.args[2].value::Symbol)   # `__self__.field` — a tracked dependency
        else
            for a in _evaluated_args(e)
                _collect_self_deps_walk!(deps, opaque, a)
            end
        end
    end
    nothing
end

# The names read along `__self__.a(args).b.c(args)` and the arguments of its calls,
# or `nothing` when `e` is not such a chain.
function _self_chain(e)
    path = Symbol[]
    args = Any[]
    while true
        if e === :__self__
            return reverse!(path), args
        elseif Meta.isexpr(e, :., 2) && e.args[2] isa QuoteNode && e.args[2].value isa Symbol
            push!(path, e.args[2].value)
            e = e.args[1]
        elseif Meta.isexpr(e, :call) && !isempty(e.args)
            append!(args, @view e.args[2:end])
            e = e.args[1]
        else
            return nothing
        end
    end
end

# Harvest what a walked RHS reads of the inline `children` (`_remount_child_reads`).
# A child read any other way than through a named member, a bare `__self__.child`
# or a call of it with no member after, leaves the one-name path that means the
# body holds the instance.
function _collect_child_reads!(paths, e, children)
    e isa Expr || return paths
    if e.head === :(=) && length(e.args) == 2 && Meta.isexpr(e.args[1], :tuple, 1) &&
       Meta.isexpr(e.args[1].args[1], :parameters)
        chain = _self_chain(e.args[2])
        if chain !== nothing && !isempty(first(chain)) && first(first(chain)) in children
            for name in e.args[1].args[1].args
                push!(paths, name isa Symbol ? (first(chain)..., name) : Tuple(first(chain)))
            end
            foreach(a -> _collect_child_reads!(paths, a, children), last(chain))
            return paths
        end
    end
    chain = _self_chain(e)
    if chain !== nothing && !isempty(first(chain)) && first(first(chain)) in children
        push!(paths, Tuple(first(chain)))
        foreach(a -> _collect_child_reads!(paths, a, children), last(chain))
        return paths
    end
    foreach(a -> _collect_child_reads!(paths, a, children), _evaluated_args(e))
    paths
end

# --- Linter ----------------------------------------------------------------
#
# Lints are computed by `analyze_structure(T)` — a tree-walk over `meta(T)`
# that produces a `Vector{LintMessage}`. `print_structure(T)` weaves these
# messages inline next to the affected property/struct. There is no
# automatic stderr/error emission from the macro; lints surface only when
# you render the structure.

"""
    LintMessage

A declaration diagnostic returned by [`lint_index`](@ref). Fields identify the
`type`, optional `prop`, `severity` (`:warn` or `:error`), `short` and `long`
messages, and optional source line node `lnn`. Rendering a structure exposes
these diagnostics; defining a type does not print them automatically.
"""
struct LintMessage
    type::Type
    prop::Union{Symbol,Nothing}     # nothing = struct-level lint
    severity::Symbol                # :warn or :error
    short::String                   # 1-line summary for inline rendering
    long::String                    # full message
    lnn::Union{LineNumberNode,Nothing}
end

# --- Bare-rhs scanners (used by no-self-access check) ---
_contains_self_ref(e::Symbol) = e === :__self__
_contains_self_ref(e::Expr) = any(_contains_self_ref, _evaluated_args(e))
_contains_self_ref(_) = false

_contains_bare_prop_ref(e::Symbol, prop_names) = e in prop_names
_contains_bare_prop_ref(e::Expr, prop_names) = any(a -> _contains_bare_prop_ref(a, prop_names), _evaluated_args(e))
_contains_bare_prop_ref(_, _) = false

_contains_call(_) = false
_contains_call(e::Expr) = Meta.isexpr(e, :call) || any(_contains_call, _evaluated_args(e))

# Common short identifiers that ARE meaningful — full English words, or
# unambiguous in any code context. Anything else under 4 characters is
# almost always cryptic on a public-facing IP signature / route param.
const _OK_SHORT_NAMES = Set{Symbol}([
    :id, :to, :at, :as, :ok, :it, :in, :on, :up, :by, :of, :no,
    :url, :uri, :key, :val, :err, :tag, :now, :all, :any, :len,
])

# Indexed properties on `@dynamicstruct`/`@htmx` structs are the public
# API of those structs — IP signatures and route parameter names show up
# in URLs, docs, and call sites, so they must communicate intent. Flag
# 1-letter names (`x`, `n`, …) and 2-3 letter abbreviations (`pn`, `df`,
# `ctx`, …) on indexed property arg lists. Local loop counters
# (`for i in 1:n`) are unaffected — they live in property bodies, not
# in declared signatures.
# Forwarded inline-child props have `rhs == __parent__.x`, courtesy of the
# `(;a, b) = __parent__` destructure inserted by the inline-include desugar.
# Filter them out of struct-level lints — they're scoped views, not owned.
_is_forwarded(rhs) = _parent_alias(rhs) !== nothing

# --- Per-property checks ---------------------------------------------------

# Collect every `(callee_name::Symbol, ref_expr)` pair in `e` where `ref_expr`
# is `:ref` head (i.e. `a[b...]`) and the callee resolves to a sibling
# property reference. After `walk_rhs`, in-body sibling references appear as
# either `__self__.<name>` (the common rewrite) or the bare `<name>` (when
# inside a non-shadowed scope; rare since walk_rhs rewrites those too).
# Returns the list of (callee_name, original_ref_callee_expr) hits.
function _bracket_ip_callee(e)
    root, names = _dot_chain(e)
    isempty(names) ? root : root === :__self__ && length(names) == 1 ? only(names) : nothing
end

_scan_bracket_ip!(_, _, _) = nothing
function _scan_bracket_ip!(hits::Vector{Symbol}, e::Expr, prop_names)
    if Meta.isexpr(e, :ref) && length(e.args) >= 1
        callee = _bracket_ip_callee(e.args[1])
        callee isa Symbol && callee in prop_names && push!(hits, callee)
    end
    for a in _evaluated_args(e)
        _scan_bracket_ip!(hits, a, prop_names)
    end
end

function _check_bracket_ip_access!(msgs, type, name::Symbol, info, prop_names, indexed_names)
    hits = Symbol[]
    _scan_bracket_ip!(hits, _declared_code(info), prop_names)
    isempty(hits) && return
    seen = Set{Symbol}()
    for callee in hits
        callee in indexed_names || continue
        callee in seen && continue
        push!(seen, callee)
        short = "`o.$callee[...]`: use `o.$callee(...)` (now caches by default) — bracket access on IndexableProperty is no longer supported"
        long  = "Property `$type.$name` reads `$callee[...]` (bracket access on an `IndexableProperty`). The `ip[args...]` overload has been removed: `ip[; kwargs...]` was never valid Julia syntax (the parser rejects `[; …]`), and Niko hit the gap often enough that the bracket form is gone entirely. Use the call form instead: `o.$callee(args; kwargs...)` now caches by default (keyed by args), exactly as the bracket form did — `@memo! o.$callee(...)` / `memoize!(o.$callee, ...)` are explicit equivalents. To recompute fresh and bypass the cache, use `@fresh o.$callee(...)` / `fresh(o.$callee, ...)`."
        push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
    end
end

function _check_cryptic_arg_names!(msgs, type, name::Symbol, info)
    bad = String[string(a) for a in _positional_names(info.indices)
        if !startswith(String(a), "_") && length(String(a)) < 4 && a ∉ _OK_SHORT_NAMES]
    isempty(bad) && return
    short = "cryptic arg name(s): " * join(map(s -> "`$s`", bad), ", ")
    long  = "Property `$type.$name(…)` has cryptic parameter name(s) $(join(map(s -> "`$s`", bad), ", ")). Indexed-property args are public API (URLs, IP cache keys, call sites) and must communicate intent. Rename to meaningful English names — `posterior_name` not `pn`, `dataframe` not `df`, `value` not `x`. Single-letter names belong in tight algorithmic locals, not declared signatures."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

function _check_no_self_access!(msgs, type, name::Symbol, info, prop_names,
                                bound_siblings, bound)
    isempty(info.indices) && return
    isempty(info.macros) || return
    code = _declared_code(info)
    _contains_call(code) || return
    _contains_self_ref(code) && return
    _contains_bare_prop_ref(code, prop_names) && return
    args = _positional_names(info.indices)
    argstr = join(string.(args), ", ")
    if !isempty(bound_siblings)
        slist   = join(map(s -> "`$s`", bound_siblings), ", ")
        depsstr = join(string.(bound), ", ")
        short = "stateless — body uses no sibling state; shares deps `{$depsstr}` with $slist, fold the cluster into one inline child keyed on `($depsstr)` rather than each on its own args"
    else
        short = "stateless — body uses no sibling state; fold to `@struct $name($argstr) = begin … end` if args own an identity, or accept as helper"
    end
    long  = "Property `$type.$name(…)` calls functions but reads no sibling state. This property does not belong on `$type`. Lift it to an inline-child DO that owns the underlying object/key and exposes the derivations as bare properties. (A) Args key on a 'thing' the struct isn't modelling yet → introduce `@struct entry(k) = begin …end`. (B) Args all come from one existing object → lift `$name` to be a property OF that object."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

function _check_trivial_cached_wrapper!(msgs, type, name::Symbol, info)
    Symbol("@cached") in info.macros || return
    # The body of `f(x) = g(x)` is a block around the call.
    body = _statements(info.rhs)
    length(body) == 1 && Meta.isexpr(body[1], :call) || return
    rhs = body[1]
    call_args = Symbol[]
    for a in rhs.args[2:end]
        Meta.isexpr(a, :parameters) && continue
        sym = a
        Meta.isexpr(sym, :(::)) && (sym = sym.args[1])
        sym isa Symbol || return
        push!(call_args, sym)
    end
    _positional_names(info.indices) == call_args || return
    callee = rhs.args[1]
    short = "thin @cached wrapper around `$callee(…)`"
    long  = "`@cached $type.$name(…)` is a thin wrapper around `$callee(…)` — body is one call passing the same args. Inline `$callee`'s body into the @cached property, or drop the wrapper and have callers `@cached`-call `$callee` directly. The current shape is doing both."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

# D4: `@mmap` and `@cached` on the same property are mutually exclusive —
# `@mmap` already implies disk persistence (with the mmap format), so stacking
# `@cached` is contradictory (two formats fighting over one cache path).
function _check_mmap_cached_conflict!(msgs, type, name::Symbol, info)
    (Symbol("@mmap") in info.macros && Symbol("@cached") in info.macros) || return
    short = "`@mmap` + `@cached` are mutually exclusive — drop `@cached`"
    long  = "`$type.$name` carries both `@mmap` and `@cached`. `@mmap` already implies disk persistence using the memory-mapped format, so `@cached` is redundant and contradictory (both want to own the disk cache path with different formats). Keep `@mmap` alone for a memory-mapped read-only array, or `@cached` alone for the serialized format."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

# --- Per-struct checks ----------------------------------------------------

function _check_singleton_struct!(msgs, type, oproperties)
    user = [declaration for declaration in oproperties if !_print_struct_skip(type, first(declaration))]
    length(user) == 1 || return
    (only_name, only_info) = first(user)
    advice = only_info.indexed ?
        "Replace with `$only_name(args…) = …` on the enclosing scope." :
        "Replace with `$only_name = …` on the enclosing scope."
    short = "singleton: only one user property `$only_name`"
    long  = "`$type` has exactly one user-declared property: `$only_name`. $advice The struct shell adds nothing."
    push!(msgs, LintMessage(type, nothing, :warn, short, long, only_info.lnn))
end

# The names sharing what stands before their first underscore, for two or more.
function _prefix_groups(names)
    groups = OrderedDict{String,Vector{Symbol}}()
    for name in names
        prefix = first(split(String(name), '_'; limit=2))
        isempty(prefix) || prefix == String(name) || push!(get!(() -> Symbol[], groups, prefix), name)
    end
    filter!(((_, group),) -> length(group) >= 2, groups)
end

function _check_repeated_prefix!(msgs, type, oproperties)
    names = Symbol[n for (n, _) in oproperties]
    for (prefix, group) in _prefix_groups(names)
        members = join(map(g -> "`$g`", group), ", ")
        if Symbol(prefix) in names
            short = "$(length(group)) `$(prefix)_*` siblings ($members) + bare `$prefix` — fold into it (`@struct`/`@include` body)"
            long  = "`$type` has $(length(group)) properties named `$(prefix)_*` ($(join(group, ", "))) AND a bare `$prefix` property. Move the `$(prefix)_*` members INTO `$prefix` as bare suffixes (`$type.$prefix.<suffix>`). Use `@struct $prefix = begin …end` for data, `@include $prefix = begin …end` for routes."
            push!(msgs, LintMessage(type, nothing, :error, short, long, nothing))
        else
            short = "$(length(group)) `$(prefix)_*` siblings ($members) — group as `@struct $prefix` (or `@include $prefix` if routes)"
            long  = "`$type` has $(length(group)) properties sharing `$(prefix)_*` prefix: $(join(group, ", ")). Group inside `@struct $prefix = begin …end` (data) or `@include $prefix = begin …end` (routes) so the shared-prefix names become bare members of the child."
            push!(msgs, LintMessage(type, nothing, :warn, short, long, nothing))
        end
    end
end

function _check_shared_arg_signature!(msgs, type, oproperties, tree)
    by_sig = OrderedDict{Tuple{Vararg{Symbol}}, Vector{Symbol}}()
    info_of = Dict{Symbol, Any}()
    for (name, info) in oproperties
        sig = _positional_names(info.indices)
        isempty(sig) && continue
        push!(get!(by_sig, Tuple(sig), Symbol[]), name)
        info_of[name] = info
    end
    for (sig, group) in by_sig
        length(group) >= 2 || continue
        argstr  = join(sig, ", ")
        members = join(map(g -> "`$g`", group), ", ")
        # Aggregate the worst-case bound across the group. If callers had
        # additional scope identities beyond the args themselves, the args
        # are likely derived FROM those identities. The bound names here
        # name the actual upstream keys.
        upstream = Set{Symbol}()
        for member in group
            wc = _worst_case(tree, type, member, info_of[member])
            wc !== nothing && wc[1] === :bound && union!(upstream, wc[2])
        end
        # Args themselves aren't in the bound (only caller scope is), so
        # any non-empty bound implies derived. Empty bound = proper keys.
        derived  = !isempty(upstream)
        upnames  = sort!(collect(upstream))
        upstr    = join(map(n -> "`$n`", upnames), ", ")
        short, severity = if derived
            ("$(length(group)) IPs share `($argstr)` ($members) — args derived from $upstr; refactor to key on those upstream identities instead of threading `($argstr)` through",
             :warn)
        else
            ("$(length(group)) IPs share `($argstr)` ($members) — `($argstr)` look like proper keys; fold to `@struct shared($argstr)`",
             :warn)
        end
        long = derived ?
            "`$type` has $(length(group)) indexed properties sharing the `($argstr)` signature: $(join(group, ", ")). Their worst-case bound includes $upstr, meaning every call site computes `($argstr)` from those upstream identities. Folding into `@struct shared($argstr)` just shifts the redundancy. Refactor the IPs to key on the upstream identities ($upstr) directly so callers don't have to thread the derived values through." :
            "`$type` has $(length(group)) indexed properties sharing the `($argstr)` signature: $(join(group, ", ")). Worst-case bound is empty — callers pass `($argstr)` without additional scope contributions, so they're independent identities. `@struct shared($argstr) = begin …end` is the right fold; the IP bodies become bare members."
        push!(msgs, LintMessage(type, nothing, severity, short, long, nothing))
        for (prefix, sub) in _prefix_groups(group)
            sub_members = join(map(g -> "`$g`", sub), ", ")
            short_e = derived ?
                "$(length(sub)) IPs share `($argstr)` AND `$(prefix)_*` ($sub_members) — args derived from $upstr; refactor to key on those upstream identities, possibly via `@struct $prefix($(join(upnames, ", "))) = begin … end`" :
                "$(length(sub)) IPs share `($argstr)` AND `$(prefix)_*` ($sub_members) — `($argstr)` look like proper keys; fold to `@struct $prefix($argstr)`"
            long_e  = derived ?
                "`$type` has $(length(sub)) indexed properties that share BOTH the `($argstr)` signature AND the `$(prefix)_*` prefix: $(join(sub, ", ")). Args derive from $upstr; refactor to key on those upstream identities and let the suffixes become bare members of the resulting child." :
                "`$type` has $(length(sub)) indexed properties that share BOTH the `($argstr)` signature AND the `$(prefix)_*` prefix: $(join(sub, ", ")). Fold them into `@struct $prefix($argstr) = begin …end` and let the suffixes become bare members."
            push!(msgs, LintMessage(type, nothing, :error, short_e, long_e, nothing))
        end
    end
end

# --- New: hierarchical placement (lint #1) -------------------------------
# For an IP at T.prop with worst-case bound {k1, k2, ...}, every name in the
# bound should be visible in T's enclosing static scope (constructor fields,
# `@param`s, IP positional args along the parent chain). Anything outside
# that scope means the IP is reaching across the tree.

function _check_hierarchical_placement!(msgs, tree, type, name, info)
    wc = _worst_case(tree, type, name, info)
    (wc === nothing || wc[1] !== :bound) && return
    bound = wc[2]
    scope = union!(_enclosing_scope(tree, type), _positional_names(info.indices))
    misplaced = filter(n -> n ∉ scope, bound)
    isempty(misplaced) && return
    nlist = join(map(n -> "`$n`", misplaced), ", ")
    short = "depends on $nlist (not in scope) — relocate under the subtree that introduces $(length(misplaced) == 1 ? "it" : "them"), or pass as arg of an enclosing IP"
    long  = "`$type.$name(…)` depends on $nlist, which is not in `$type`'s enclosing scope (fields, `@param`s, parent IP args). The IP is reaching across the tree. Either relocate the IP under the subtree that introduces these names, or take them as explicit args of an enclosing IP."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

# --- New: redundant-args lint --------------------------------------------
# For an IP with positional args, walk every in-tree caller and collect the
# arg expressions actually passed. If at every detected call site the same
# (parent-chain-normalized) expression is passed for arg position `i`, then
# arg `i` is constant across callers — drop it and have the IP body read
# the value directly.

# Normalize a `__self__.X…` / `__parent__[.__parent__]*.X…` dot chain to
# `(BaseType, :a, :b, ...)`, where BaseType is reached by climbing the tree from
# `T` once per leading `__parent__`. Any other expression stays as it is.
function _normalize_arg(expr, T::Type, tree)
    root, names = _dot_chain(expr)
    root === :__parent__ && pushfirst!(names, :__parent__)
    root in (:__self__, :__parent__) || return expr
    while !isempty(names) && first(names) === :__parent__
        popfirst!(names)
        T = first(get(tree.parents, (T,), (T,)))
    end
    (T, names...)
end

_show_normalized(v::Tuple) = isempty(v[2:end]) ? string(nameof(v[1])) :
                             string(nameof(v[1]), ".", join(v[2:end], "."))
_show_normalized(v) = string(v)

# --- Top-level pollution: AppData property used only in one subtree -------
# A property of the type registered as `__appdata__` should ideally live at
# the LCA of its callers' subtree, not above. If every reference to
# `__appdata__.X` comes from a single non-root subtree, X is misplaced —
# move it under that subtree's data domain.

function _ancestor_chain(T::Type, tree)
    chain = Type[T]
    while haskey(tree.parents, (last(chain),))
        push!(chain, first(tree.parents[(last(chain),)]))
    end
    chain
end

# The innermost type whose subtree holds all of `types`; `intersect` keeps the order
# of the first chain.
_lca_of(types, tree) = first(mapreduce(T -> _ancestor_chain(T, tree), intersect, types))

function _check_appdata_placement!(msgs, tree)
    root = first(tree.types)
    appdata_T = _walk_nested_type(root, :__appdata__)
    appdata_T === nothing && return
    # For each AppData property name, collect set of types whose property
    # bodies reference `__appdata__.<name>` (directly or via destructure).
    callers_of = Dict{Symbol, Set{Type}}()
    for U in tree.types
        U === appdata_T && continue
        for (_, info) in _declaration_properties(U), read in _member_reads!(Set{Symbol}(), _declared_code(info), (:__appdata__,))
            push!(get!(callers_of, read, Set{Type}()), U)
        end
    end
    for (name, info) in _declaration_properties(appdata_T)
        # Only flag structural sub-trees (registered nested types) — primitive
        # config like `server_id::Int = …` doesn't have a "data domain" to move
        # under.
        _walk_nested_type(appdata_T, name) === nothing && continue
        callers = get(callers_of, name, Set{Type}())
        isempty(callers) && continue
        lca = _lca_of(callers, tree)
        lca === root && continue
        ncallers = length(callers)
        short = "only referenced from `$(nameof(lca))`'s subtree ($(ncallers) caller$(ncallers == 1 ? "" : "s")) — move under that domain instead of `__appdata__` top"
        long  = "Property `$(nameof(appdata_T)).$name` is at the `__appdata__` top level but every reference goes through types under `$(nameof(lca))`'s subtree. Move it into `$(nameof(lca))`'s data domain (e.g. as a property of a paired data type) so placement matches actual usage."
        push!(msgs, LintMessage(appdata_T, name, :warn, short, long, info.lnn))
    end
end

function _check_redundant_args!(msgs, tree, type, name::Symbol, info)
    positional = map(_signature_argument, first(_split_signature(info.indices)))
    all_caller_args = [Any[_normalize_arg(a, cT, tree) for a in argset]
        for (cT, cp, argset) in get(tree.calls, name, ()) if !(cT === type && cp === name)]
    isempty(all_caller_args) && return
    redundant = Tuple{Symbol,Any}[]
    for (i, argument) in enumerate(positional)
        (argument.name === nothing || argument.vararg) && continue
        all(length(a) >= i for a in all_caller_args) || continue
        vals = [a[i] for a in all_caller_args]
        all(v -> v == vals[1], vals) || continue
        # Only flag if the value is addressable from the IP's own scope
        # (i.e. `_normalize_arg` resolved it to (BaseType, accessors...)).
        # Raw Symbols / Exprs are caller-locals — IP body can't read them.
        vals[1] isa Tuple || continue
        push!(redundant, (argument.name, vals[1]))
    end
    isempty(redundant) && return
    parts = ["`$n` always passed `$(_show_normalized(v))`" for (n, v) in redundant]
    short = "redundant arg$(length(redundant) == 1 ? "" : "s"): " * join(parts, ", ") *
            " — drop from signature, read directly in body"
    long  = "Across $(length(all_caller_args)) detected call site(s) of `$type.$name(…)`, " *
            "$(length(redundant) == 1 ? "this argument is" : "these arguments are") always " *
            "passed the same expression. Drop $(length(redundant) == 1 ? "it" : "them") from " *
            "the signature and have the body read the value directly via `__self__.…` / " *
            "`__parent__.…`. Refines the same-bound / no-self-access guidance: the bound " *
            "shows what the callers' SCOPES carry; this lint shows what they actually PASS."
    push!(msgs, LintMessage(type, name, :warn, short, long, info.lnn))
end

# --- New: identical-bound siblings (lint #3) -----------------------------
# Group IPs at the SAME scope by bound; if 2+ share a bound, they likely
# belong in one inline child keyed on that shared identity.

function _check_identical_bound_siblings!(msgs, bound_groups, tree)
    for T in tree.types
        scope = _enclosing_scope(tree, T)
        for (bound, group) in bound_groups[T]
            length(group) >= 2 || continue
            # Fire only when the shared bound represents a real upstream
            # identity — i.e. extend BEYOND the type's local scope. Empty
            # bound and bound fully within local scope (e.g. siblings
            # sharing only auto-forwarded `@param`s) have no identity to
            # fold around.
            isempty(bound) && continue
            all(n -> n in scope, bound) && continue
            argstr = join(string.(bound), ", ")
            for member in group
                others = filter(!=(member), group)
                olist = join(map(o -> "`$o`", others), ", ")
                short = "same deps as $olist — fold all $(length(group)) into `@struct shared($argstr) = begin … end`, callers `.shared($argstr).<member>`"
                long  = "`$T.$member(…)` has the same upstream deps `{$argstr}` as $olist. They share an identity that isn't currently modelled; fold them into one inline child keyed on `($argstr)` and expose the per-member derivations as bare properties of it."
                # `metafirst` is fine here: this lint groups properties by
                # bound, and even with future duplicate-name declarations the
                # lnn we want is the first occurrence's.
                info = metafirst(T, member)
                push!(msgs, LintMessage(T, member, :warn, short, long, info.lnn))
            end
        end
    end
end

# --- Top-level analyzer ---------------------------------------------------

"""    analyze_structure(T::Type) -> Vector{LintMessage}

Walk T's DO/HTMXO type tree and run all lint checks. Pure analysis pass —
no side effects, no logging. `print_structure(T)` calls this internally and
weaves the messages inline. Callers wanting CI-style output can iterate the
returned vector themselves.
"""
analyze_structure(T::Type) = _analyze_structure(_TypeTree(T))
function _analyze_structure(tree)
    msgs = LintMessage[]
    bound_groups = _bound_groups(tree)

    for U in tree.types
        oproperties = _declaration_properties(U)
        prop_names  = Set{Symbol}(n for (n, _) in oproperties)
        indexed_names = Set{Symbol}(n for (n, info) in oproperties if info.indexed)

        # Per-property
        for (n, info) in oproperties
            siblings, bound = _siblings_in_bound(bound_groups[U], n)
            _check_cryptic_arg_names!(msgs, U, n, info)
            _check_no_self_access!(msgs, U, n, info, prop_names, siblings, bound)
            _check_trivial_cached_wrapper!(msgs, U, n, info)
            _check_mmap_cached_conflict!(msgs, U, n, info)
            _check_hierarchical_placement!(msgs, tree, U, n, info)
            _check_redundant_args!(msgs, tree, U, n, info)
            _check_bracket_ip_access!(msgs, U, n, info, prop_names, indexed_names)
        end

        # Struct-level (skip forwarded entries from singleton/prefix views)
        own = [n => info for (n, info) in oproperties if !_is_forwarded(info.rhs)]
        _check_singleton_struct!(msgs, U, own)
        _check_repeated_prefix!(msgs, U, own)
        _check_shared_arg_signature!(msgs, U, own, tree)
    end

    _check_identical_bound_siblings!(msgs, bound_groups, tree)
    _check_appdata_placement!(msgs, tree)
    msgs
end

# Type → bound → the IPs sharing it. Computed once per analyze pass; reused by
# both `_check_no_self_access!` (to name same-bound siblings in its message) and
# `_check_identical_bound_siblings!` (for cluster emission).
function _bound_groups(tree)
    out = Dict{Type, OrderedDict{Tuple{Vararg{Symbol}}, Vector{Symbol}}}()
    for T in tree.types
        by_bound = out[T] = OrderedDict{Tuple{Vararg{Symbol}}, Vector{Symbol}}()
        for (name, info) in _declaration_properties(T)
            wc = _worst_case(tree, T, name, info)
            (wc === nothing || wc[1] !== :bound) && continue
            push!(get!(() -> Symbol[], by_bound, Tuple(wc[2])), name)
        end
    end
    out
end

# For (type, prop), return (siblings, bound) — siblings are other props in
# the same bound group (size ≥2), or empty if prop isn't in any group.
function _siblings_in_bound(type_bonds, name::Symbol)
    for (bound, group) in type_bonds
        name in group || continue
        length(group) >= 2 || continue
        return filter(!=(name), group), collect(bound)
    end
    Symbol[], Symbol[]
end

function compute_property end
function iscached end
function resumes end
function meta end

include("declaration_analysis.jl")

# Older expansions and hand-written meta methods have no declaration index.
_first_declaration_positions(::Type, entries) = nothing

"""
    metafirst(T, name::Symbol) -> Union{Nothing, NamedTuple}

Return the first info for `name` in `meta(T)`, or `nothing` if absent. Use when you
expect at most one entry and don't care about duplicates.
"""
function metafirst(T::Type, name::Symbol)
    entries = meta(T)
    # A more specific or redefined meta method may return different declarations.
    positions = _first_declaration_positions(T, entries)
    if positions !== nothing
        i = get(positions, name, 0)
        return iszero(i) ? nothing : last(entries[i])
    end
    for (n, info) in entries
        n === name && return info
    end
    nothing
end

"""
    metaall(T, name::Symbol) -> Vector{NamedTuple}

Return all infos for `name` in `meta(T)` in declaration order. Empty if absent.
Use when duplicates are expected (e.g. coexisting route + indexed include).
"""
metaall(T::Type, name::Symbol) = NamedTuple[info for (n, info) in meta(T) if n === name]
"""    _property_description(o, ::Val{name}, args...; kwargs...)

Return a human-readable description for the property `name` with the given arguments.
Override generated per-property when a docstring is present in @dynamicstruct.
Default: "name(arg1,arg2,...; k1=v1,k2=v2)" — kwargs section is omitted when empty.
"""
_property_description(o, ::Val{name}, args::Vararg{Any,N}; kwargs...) where {name,N} = begin
    # Bubble: if `name` is a registered nested-struct property and the
    # nested type carries a user docstring, use that as the description.
    # Inline `@struct child = begin "doc" … end` declarations emit their
    # own per-prop `_property_description` override which wins; bare
    # @include externals and typed properties fall through to here.
    nested = _walk_nested_type(typeof(o), name)
    if nested !== nothing
        desc = _type_description(nested, args...; kwargs...)
        desc !== nothing && return desc
    end
    argstr = join(args, ",")
    kwstr = isempty(kwargs) ? "" : "; " * join(("$k=$v" for (k, v) in kwargs), ",")
    "$name($argstr$kwstr)"
end

"""    _type_description(::Type{T}, args...; kwargs...) -> Union{String,Nothing}

Return a description for an instance of `T` constructed with the given args.
`@dynamicstruct` emits an override for every type it defines that delegates
to `_resolve_type_description(T, args, kwargs)` — this reads the user-attached
docstring (if any) at runtime via `Base.Docs.meta(..., autoinit=false)`.
Returns `nothing` when `T` has no user docstring; callers (e.g.
`@include`-emitted `_property_description` overrides) should fall through to a
per-property default in that case.
"""
_type_description(::Type, args...; kwargs...) = nothing

# Read-only lookup of a type's user-registered `Base.Docs.MultiDoc` (or
# `nothing` when the module has no doc metadata or `T` has no non-empty
# docstring). Passing `autoinit=false` avoids `Base.Docs.initmeta`, which calls
# `Core.eval` into `binding.mod` — mutating undocumented modules at runtime and
# failing incremental compilation ("Evaluation into the closed module …") when
# reflecting a dependency's type during a downstream package's precompile.
function _user_type_multidoc(@nospecialize(T::Type))
    binding = Base.Docs.Binding(parentmodule(T), nameof(T))
    docs_meta = Base.Docs.meta(binding.mod; autoinit=false)
    docs_meta === nothing && return nothing
    multidoc = get(docs_meta, binding, nothing)
    (multidoc === nothing || isempty(multidoc.docs)) ? nothing : multidoc
end

# Runtime: read the user-registered docstring for `T` (if any) and strip it.
# Returns `nothing` when no doc is set — the auto-generated property-list
# fallback installed in `src/struct_macro.jl` lives in `Base.Docs.getdoc(::Type{T})`,
# NOT in `Base.Docs.meta`, so this only fires when the user explicitly attached
# a docstring via `"…"` syntax. Shared by `_resolve_type_description` (which
# formats it with construction args) and the public `type_descriptor`.
function _type_docstring(@nospecialize(T::Type))
    multidoc = _user_type_multidoc(T)
    multidoc === nothing && return nothing
    raw = first(values(multidoc.docs))
    # Docs may contain arbitrary objects. Narrow the result before strip so
    # adding methods for unrelated string types cannot invalidate reflection.
    txt::String = raw isa Base.Docs.DocStr ? join(raw.text, "") : string(raw)
    label = strip(txt)
    isempty(label) ? nothing : label
end

function _resolve_type_description(::Type{T}, args, kwargs) where {T}
    label = _type_docstring(T)
    label === nothing && return nothing
    argstr = join(args, ",")
    kwstr  = isempty(kwargs) ? "" : "; " * join(("$k=$v" for (k, v) in pairs(kwargs)), ",")
    "$label($argstr$kwstr)"
end
"""    _is_property_documented(o, ::Val{name}, args...; kwargs...) -> Bool

Whether the property `name`, called with `args...`, was declared with a docstring.
Used by the Treebars extension's `_default_substatus` as the show-a-label-vs-inline
gate (documented → labelled node; undocumented → bare wrapper the renderer inlines).

`@dynamicstruct` emits a per-declaration method (`true` for documented, `false`
for undocumented) alongside the matching `_property_description` override, so a
property with multiple signatures resolves the right answer PER SIGNATURE via
ordinary Julia dispatch.

The **default** below is the safety net for structs expanded by an OLDER DO that
carry no emitted overrides (Revise does not re-expand already-loaded consumers
when this macro changes): it reproduces the historic name-keyed gate
(`property_doc(metafirst(T, name))`) from the runtime `meta(T)` that every loaded
struct already has — so on those structs nothing regresses, they keep first-sig
behavior, and the per-signature fix rolls in as each is naturally re-expanded.
Distinct from `property_doc(info)`, which reads a single meta entry — this
dispatches on the actual call signature.
"""
_is_property_documented(o, ::Val{name}, args::Vararg{Any,N}; kwargs...) where {name,N} =
    !isnothing(property_doc(metafirst(typeof(o), name)))
is_generated_property(o, name) = false
is_indexed_property(o, name) = false
# Whether `o.name` is a Julia field: an input, or the property cache that every
# instance holds in its field `cache`. A property declared as `cache` wins over that
# field, which DO itself reads with `getfield` only.
@inline _reads_field(o, name) = hasfield(typeof(o), name) &&
    (name !== :cache || !is_generated_property(o, name))
_disk_cache(o, name) = nothing
"""    _never_cache(o, ::Val{name})

Per-type override: `true` when property `name` carries the declaration-site
`@fresh` marker, meaning its `IndexableProperty` call form `o.name(args…)` must
**never memoize** — it recomputes on every call (the declaration-site dual of
the call-site `@fresh` / `fresh(ip, …)`). The default is `false`; the
`@dynamicstruct` macro emits a `true` method per `@fresh`-marked property. The
IP call form consults this and routes to `fresh` (the uncached `_computeproperty`)
instead of `memoize!`. Method-level, so Revise-safe; constant-foldable so the
call form's branch is free at runtime."""
_never_cache(o, ::Val) = false
"""    _self_named_index(o, ::Val{name})

Per-type override: `true` when one of property `name`'s own index args is also
called `name` — `dataset(dataset::Dataset) = …`. An indexed property normally
gets a kwarg named after itself, defaulting to `__self__.name`, which is how a
body reaches its own `IndexableProperty` (recursion) and how a `@cached` body
receives the partially-loaded disk value to resume from. When an index arg
already binds that name, the kwarg would be a duplicate argument name — a
`syntax:` error at expansion — so it is not emitted, and the resume value has
nowhere to go (the positional shadows it in the body regardless). This trait
tells [`_computeproperty`](@ref) to stop passing it. Default `false`;
constant-foldable."""
_self_named_index(o, ::Val) = false
# The resume kwarg: the loaded (possibly partial, possibly `nothing`) disk value
# handed back to the body under the property's own name, so a `resumes`-enabled
# computation can continue from it. Empty when the property has no such kwarg to
# receive it — passing it anyway is an unsupported-keyword MethodError.
_resume_kw(o, ::Val{name}, rv) where {name} =
    _self_named_index(o, Val(name)) ? NamedTuple() : NamedTuple{(name,)}((rv,))
"""    _remount_opaque_properties(::Type{T})

Names whose generated RHS reaches `__self__` in a way the static dependency
collector cannot attribute to one property. Newly expanded types emit a tuple
(possibly empty). `nothing` identifies an older expansion; [`remount`](@ref)
then conservatively treats every computed property as request-derived.
"""
_remount_opaque_properties(::Type) = nothing
"""    _nested_struct_type(::Type{T}, ::Val{name})

Return the type of the nested struct exposed under property `name` on `T`,
or `nothing` if `name` is not backed by a nested struct. Methods are emitted
by `@dynamicstruct` for every inline `@struct` child, and by `@htmx` for
each `@include` external. Used both by `print_structure` and by
HTMXObjects' route-walking machinery.
"""
_nested_struct_type(::Type, ::Val) = nothing

"""    _source_shared_child(::Type{T}, ::Val{name})

`true` when the inline child under `name` is built through [`_inline_child`],
so a [`remount`](@ref) view resolves it on the retained source on first
access. `@dynamicstruct` emits it for every non-`@fresh` inline `@struct`
child. External `@include` children keep the default `false`: a view runs its
own constructor and checks for a matching source child (`_adopt_source_child`).
"""
_source_shared_child(::Type, ::Val) = false

"""    _remount_child_reads(::Type{T})

What each property of `T` reads of its inline `@struct` children, as
`(property, paths)` pairs. A path is the chain of names read from `__self__`,
starting at the child: `(:pins, :ap3)` for `pins.ap3`, and `(:pins,)` when the
body uses the child itself, which hands out an instance that holds a request's
view. [`remount`](@ref) uses it to decide a sibling of a child by what it reads.
A property with no entry, as in an older expansion, is context if it depends on
a child.
"""
_remount_child_reads(::Type) = ()

"""    _analysis_nested_type(::Type{T}, ::Val{name})

Like `_nested_struct_type`, but registered for `prop::T = rhs` typed
computed properties only — the analyzer's tree walk follows them while
HTMXObjects' route walker does not (so typed primitives like
`port::Int = 8080` don't crash route registration on `meta(::Type{Int})`).
"""
_analysis_nested_type(::Type, ::Val) = nothing

"""    option_declarations(::Type{T}) -> Vector{Pair{Symbol,NamedTuple}}

Every `@options(<parameter>) = <domain expression>` declaration in `T`'s body,
in declaration order. A parameter may be declared only once: duplicate
declarations are rejected where the `@dynamicstruct` is defined so reflection
and the generated `__options__(::Val{parameter})` method can never disagree.

`@options` declares *which values a parameter may take*. It is the one thing the
structural descriptors cannot infer: a finite domain is proved by the type only
for `Bool` and `Enum`, and a domain that depends on another input cannot be
proved at all. Both spellings are accepted — `@options(x) = …` (the marker binds
its parenthesized argument, so it sits on the assignment's LHS) and
`@options x = …`.

A declaration lowers to the dunder indexed property `__options__(::Val{x})`, so
the domain is an ordinary lazily computed DO value. Nothing is evaluated at
macro-expansion time and nothing is evaluated by reflection: the expression runs
only when a consumer asks for the value, via [`property_options`](@ref). That is
what lets a domain be written in terms of application functions and data DO
knows nothing about, and it is why the value memoizes and invalidates like every
other property.

This function reports the *declarations*. Each entry's NamedTuple carries:

- `parameter::Symbol` — the input this domain governs. It is matched by *name*
  against every input of `T`: a fixed field, a positional or keyword argument of
  an indexed property, or a fixed field promoted into an operation's `:context`
  inputs. One declaration therefore covers every operation that takes that name.
- `expression` — the declared expression, verbatim and unevaluated.
- `expression_string::String` — `string(expression)`, for display.
- `dependencies::Vector{Symbol}` — the sibling properties/fields the expression
  reads, from the same `dependson` walk every property RHS gets.
- `static::Bool` — `isempty(dependencies)`: `true` when the domain is fixed for
  the type, `false` when it is context-dependent and a consumer must re-read it
  whenever one of `dependencies` changes.
- `source::Symbol` — which declaration form produced this record (`:options`).
- `lnn` — the declaration's `LineNumberNode`, or `nothing`.

The same records reach consumers through the descriptor graph: an input governed
by a declaration reports `domain.kind === :declared` with the record under
`domain.declaration` (see [`property_descriptor`](@ref)). Reading them here is
for whole-type inspection — e.g. a declaration whose parameter no attached input
happens to carry.
"""
option_declarations(::Type) = Pair{Symbol,NamedTuple}[]

# First declaration per parameter name, for descriptor attachment.
function _option_declaration_map(T::Type)
    declarations = option_declarations(T)
    isempty(declarations) && return nothing
    map = Dict{Symbol,NamedTuple}()
    for (parameter, declaration) in declarations
        get!(map, parameter, declaration)
    end
    map
end

"""
    has_option_declaration(T::Type, parameter::Symbol) -> Bool

Whether `T` declares an `@options` domain for `parameter`. The cheap check a
consumer makes before [`property_options`](@ref) — it reads declarations only
and never touches an object.
"""
function has_option_declaration(T::Type, parameter::Symbol)
    declarations = _option_declaration_map(T)
    declarations !== nothing && haskey(declarations, parameter)
end

"""
    property_options(o, parameter::Symbol)

The declared domain for `parameter` on this object — the value of the
`@options` expression, computed against `o` and memoized like any other
property. Returns `nothing` when no declaration governs `parameter`.

This is the evaluating half of the option contract, and it needs an object for
the same reason a dependent domain exists at all: `@options(model) =
models_for(study)` is only answerable once `study` is fixed, and `study` is
fixed by `o`. Reflection ([`option_declarations`](@ref),
[`property_descriptor`](@ref)) reports the declaration without running it; this
runs it.

A domain is any value supporting `in` — a vector of nodes, a range, an
interval, a type. What a consumer does with it (membership check, control
choice, rejecting a submission made against a stale domain) is the consumer's;
DO neither interprets the value nor caches a rendering of it.
"""
property_options(o, parameter::Symbol) =
    has_option_declaration(typeof(o), parameter) ?
        getproperty(o, :__options__)(Val(parameter)) : nothing

"""
    OptionDomain

A domain that carries a human label next to each machine value. Construct one
with [`option_domain`](@ref); read the labels back with [`option_records`](@ref).

It *is* a collection of the machine values: it iterates them, `length` counts
them, and `in` compares against them. A consumer that already treats a domain as
"any value supporting `in`" therefore needs no change — the labels ride along
without entering the membership test.
"""
struct OptionDomain{V<:AbstractVector,O<:AbstractVector{<:NamedTuple}}
    values::V
    options::O
end

Base.in(value, domain::OptionDomain) = value in domain.values
Base.iterate(domain::OptionDomain, state...) = iterate(domain.values, state...)
Base.length(domain::OptionDomain) = length(domain.values)
Base.eltype(::Type{<:OptionDomain{V}}) where {V} = eltype(V)
Base.show(io::IO, domain::OptionDomain) = print(io, "option_domain([",
    join(("$(repr(option.value)) => $(repr(option.label))" for option in domain.options), ", "),
    "])")

"""
    option_domain(values)

Wrap a finite collection as a domain with presentation metadata. Each entry may
be a bare value, a `value => label` pair, or a record with `value`, `label`,
`group`, `help` and `disabled` fields. Missing labels default to `string(value)`.
Membership is defined on the machine values, independently of their labels.

Use the result in an `@options` declaration. A dependent declaration recomputes
when its inputs change. Reflection reports the declaration without evaluating
it; read the evaluated domain through [`property_options`](@ref), then use
[`option_records`](@ref) for its per-value metadata.
"""
function option_domain(values)
    options = NamedTuple[_option_descriptor(value) for value in values]
    OptionDomain(map(option -> option.value, options), options)
end

"""
    option_records(domain) -> Vector{NamedTuple} or nothing

The option records of an evaluated domain — one `(; value, label, group, help,
disabled)` per value, in domain order. Use these records to render an evaluated domain.

An [`option_domain`](@ref) returns its declared labels. Any other finite
collection — a vector, tuple, range, or `Set` — is normalized with default
labels (`string(value)`), so an unlabelled `@options` declaration still renders.
Returns `nothing` for a domain that is not a finite collection (a type, an
interval): there is no list to render, and the consumer falls back to a free
input.
"""
option_records(domain::OptionDomain) = domain.options
function option_records(domain)
    (applicable(iterate, domain) && applicable(length, domain)) || return nothing
    NamedTuple[_option_descriptor(value) for value in domain]
end

# Union of both hooks for analyzer + render code paths. `_nested_struct_type`
# wins if both are defined for the same property (shouldn't normally happen).
function _walk_nested_type(T, name::Symbol)
    t = _nested_struct_type(T, Val(name))
    t !== nothing && return t
    _analysis_nested_type(T, Val(name))
end
# Every Symbol appearing in a type annotation — `value::Vector{T}` mentions `T`.
# Used to decide whether a struct's type parameters are solvable from its fields.
_type_symbols(_) = Set{Symbol}()
_type_symbols(x::Symbol) = Set{Symbol}((x,))
_type_symbols(x::Expr) = mapreduce(_type_symbols, union, x.args; init=Set{Symbol}())
extractnames(x::Vector) = mapreduce(extractnames, union, x; init=Set())
extractnames(x::Symbol) = Set((x,))
extractnames(x::Expr) = if Meta.isexpr(x, :(::))
    extractnames(length(x.args) == 1 ? Symbol("") : x.args[1])
elseif Meta.isexpr(x, :kw)
    @assert length(x.args) == 2
    extractnames(x.args[1])
elseif Meta.isexpr(x, (:tuple, :parameters, :(...)))
    extractnames(x.args)
else
    error("Don't know how to handle $x")
end
# Make a built call valid: its keyword block goes first, wherever arguments were spliced.
# A call with no keyword block gets none, and a single block keeps its written order: an
# empty `;` changes the call a macro reads (Treebars' `@progress … map(…) do` splices
# `map`'s arguments), and keyword order is precedence (`f(; nt..., a=2)` passes `a=2`).
fixcall(x) = x
fixcall(x::Expr) = if Meta.isexpr(x, :call)
    f = x.args[1]
    args = fixcall.(x.args[2:end])
    blocks = filter(a -> Meta.isexpr(a, :parameters), args)
    positional = filter(a -> !Meta.isexpr(a, :parameters), args)
    length(blocks) <= 1 && return Expr(x.head, f, blocks..., positional...)
    # Several blocks only arise in Expr-based method generation (e.g. one from
    # info.indices containing `kwargs...` and one from cp_kwargs containing `name=val`).
    # A signature requires splat kwargs to be final, so merge them, splats last,
    # regardless of which :parameters node they originated from.
    pargs = Any[a for b in blocks for a in b.args]
    Expr(x.head, f, Expr(:parameters, filter(a -> !Meta.isexpr(a, :(...)), pargs)...,
                                      filter(a -> Meta.isexpr(a, :(...)), pargs)...),
         positional...)
else
    Expr(x.head, fixcall.(x.args)...)
end
# Unwrap a `GlobalRef(M, :@name)` to its bare `:@name` Symbol. Macro names
# arrive as either form depending on whether the macrocall came through
# Julia's docstring lowering or a direct user write.
_resolve_macro_name(m::GlobalRef) = m.name
_resolve_macro_name(m) = m

# The property names one statement of a struct body declares, whatever marks, types,
# indexes or destructures them; an inline struct declares its own name (`struct Name`)
# or the one it is assigned to. A `__self__` member method declares none: it is an
# ordinary Julia method with no `compute_property` behind it, so a bare
# `name(__parent__, …)` in an inline child has to reach the method, as in the parent's
# own bodies (snag member-method-ca-f20fb4ef). `methods=true` names it too, for asking
# what an inline child calls its own. `@options` describes a parameter declared
# elsewhere, so it declares none either.
_declared_names(::Any; methods=false) = Symbol[]
_declared_names(name::Symbol; methods=false) = Symbol[name]
function _declared_names(statement::Expr; methods=false)
    while Meta.isexpr(statement, :macrocall)
        _resolve_macro_name(statement.args[1]) === Symbol("@options") && return Symbol[]
        statement = statement.args[end]
    end
    Meta.isexpr(statement, :struct) && return _declared_names(statement.args[2])
    if Meta.isexpr(statement, (:(=), :function))
        statement = statement.args[1]
        isnothing(_detect_inline_method_lhs(statement)) ||
            return methods ? _declared_names(_method_call(statement).args[1]) : Symbol[]
    end
    # The annotation wraps the call (`name(args)::T`), so it goes before the index.
    Meta.isexpr(statement, :(::)) && (statement = statement.args[1])
    Meta.isexpr(statement, (:call, :ref)) && (statement = statement.args[1])
    statement isa Symbol || Meta.isexpr(statement, :tuple) ? _destructured_names(statement) : Symbol[]
end

# Render a stored docstring back to a String for the auto-generated
# property listing. Strings pass through; anything else (an `Expr` from
# string interpolation) gets `show_unquoted` to recover the source.
_doc_to_string(doc::AbstractString) = doc
_doc_to_string(doc) = sprint(Base.show_unquoted, doc)

# Property-macro accumulator: doc / cache_version / macros are the
# pieces of state the body-args parser threads through the
# `while Meta.isexpr(arg, :macrocall)` peeling loop. Bundling them into a
# small mutable struct lets per-macro logic live in dispatched methods of
# `_apply_property_macro!` (one method per macro shape) instead of in
# branch arms inside the loop body.
mutable struct _PropertyMacroState
    doc::Any
    cache_version::Any
    macros::Set{Symbol}
end

# Default: register the macro name in `state.macros` and unwrap to the
# inner expression so the loop continues peeling.
_apply_property_macro!(state::_PropertyMacroState, ::Val{name}, arg) where {name} =
    (push!(state.macros, name); arg.args[end])

# `@doc "str" <def>` — silently consume (don't push to macros) and capture
# the docstring. `length(arg.args) >= 4` matches Julia's lowered shape
# (`(:macrocall, :@doc, LNN, "str", <def>)`); shorter forms fall back to
# the default behavior.
function _apply_property_macro!(state::_PropertyMacroState, ::Val{Symbol("@doc")}, arg)
    if length(arg.args) >= 4
        docexpr = arg.args[end-1]
        (docexpr isa AbstractString || Meta.isexpr(docexpr, :string)) && (state.doc = docexpr)
        return arg.args[end]
    end
    push!(state.macros, Symbol("@doc"))
    arg.args[end]
end

# Capture an optional leading version tag (`@m v"N" <prop> = …` → length 4,
# version at `arg.args[3]`). Shared by the disk-cache markers `@cached` and
# `@mmap` so `v"N"` busts the cache identically for both formats.
_capture_cache_version!(state::_PropertyMacroState, arg) =
    length(arg.args) == 4 && (state.cache_version = _parse_cache_version(arg.args[3]))

# `@cached <prop> = …` (length 3) or `@cached v"…" <prop> = …` (length 4
# with a version argument).
function _apply_property_macro!(state::_PropertyMacroState, ::Val{Symbol("@cached")}, arg)
    push!(state.macros, Symbol("@cached"))
    _capture_cache_version!(state, arg)
    arg.args[end]
end

# `@mmap <prop>::T = …` (length 3) or `@mmap v"…" <prop>::T = …` (length 4).
# Mirrors `@cached`: `@mmap` owns a disk-cache path too, so a `v"N"` tag must
# bump `cache_version` the same way (otherwise the version is silently dropped
# by the generic handler — the disk path is shared, only the format differs).
function _apply_property_macro!(state::_PropertyMacroState, ::Val{Symbol("@mmap")}, arg)
    push!(state.macros, Symbol("@mmap"))
    _capture_cache_version!(state, arg)
    arg.args[end]
end

# Semantic descriptors are inferred from the ordinary property graph.  Reject
# the former metadata macro explicitly so stale consumers get a useful error
# instead of silently carrying an inert marker.
_apply_property_macro!(::_PropertyMacroState, ::Val{Symbol("@semantic")}, _) =
    error("@semantic was removed: DynamicObjects now reflects ordinary fields, property signatures, inferred dependencies, result annotations, Bool/Enum types, and cache markers directly")

# `@options <parameter> = <domain expression>` — an option-domain declaration,
# not a property. Captured here and consumed by the body loop, which routes it
# into `option_declarations(T)` instead of emitting a property. Takes no
# argument of its own, so anything but the bare 3-arg form is a mistake.
function _apply_property_macro!(state::_PropertyMacroState, ::Val{Symbol("@options")}, arg)
    length(arg.args) == 3 ||
        error("@options takes no arguments: write `@options <parameter> = <domain expression>`, got `$arg`")
    push!(state.macros, Symbol("@options"))
    arg.args[end]
end
_parse_cache_version(v::VersionNumber) = v
function _parse_cache_version(ver_expr::Expr)
    Meta.isexpr(ver_expr, :macrocall) && ver_expr.args[1] == Symbol("@v_str") ||
        error("cache version argument must be a version string like v\"2\", got: $ver_expr")
    VersionNumber(ver_expr.args[end])
end
_parse_cache_version(x) =
    error("cache version argument must be a version string like v\"2\", got: $x")

# Body-args metadata absorber: LineNumberNode / String / `:string` Expr
# args are not properties — they update the `lnn` / `doc` accumulators
# the next real property will pick up. Per-type method dispatch replaces
# the `if arg isa LineNumberNode … end; if arg isa String || Meta.isexpr
# (arg, :string) …` chain at the top of the body-args loop. Returns
# `true` when the arg was absorbed (caller `continue`s) and `false`
# otherwise. `ctx` is a NamedTuple of the struct's `type` name and the refs
# `lnn`, `doc`, `doc_lnn` (the line node before `doc`) and `doc_after` (that node belongs
# to the description before `doc`).
_absorb_body_metadata!(_, _) = false
_absorb_body_metadata!(arg::LineNumberNode, ctx) = (ctx.lnn[] = arg; true)
_absorb_body_metadata!(arg::AbstractString, ctx) = _absorb_description!(arg, ctx)
_absorb_body_metadata!(arg::Expr, ctx) = arg.head === :string && _absorb_description!(arg, ctx)
function _absorb_description!(doc, ctx)
    _warn_dropped_description(ctx)
    # Julia 1.12 and 1.13 put no line node between a string in a `struct` body and what is
    # directly below it. The second of two descriptions then has only the first one's line.
    ctx.doc_after[] = !isnothing(ctx.lnn[]) && ctx.lnn[] === ctx.doc_lnn[]
    ctx.doc[] = doc
    ctx.doc_lnn[] = ctx.lnn[]
    true
end

# A description belongs to the declaration after it. When another description or the end
# of the body comes first, nothing carries its text, so name the place it was written.
# A warning, not an error: a file that loaded before this check has to keep loading.
function _warn_dropped_description(ctx)
    isnothing(ctx.doc[]) && return
    lnn = ctx.doc_lnn[]
    loc = isnothing(lnn) ? "" : "$(ctx.doc_after[] ? " after the one" : "") at $(lnn.file):$(lnn.line)"
    text = first(eachsplit(strip(_doc_to_string(ctx.doc[])), '\n'))
    @warn "@dynamicstruct $(ctx.type): no declaration follows the description$loc, so no property gets its text. Move it directly above the declaration it describes, or make it a comment. It begins: \"$text\""
    nothing
end

# Normalise a `let` binding: a bare Symbol `x` becomes `x = x` (so the
# rest of the let-walker can treat every binding as an `Expr(:(=), …)`),
# already-`=`-shaped bindings pass through.
_normalize_let_binding(arg::Symbol) = Expr(:(=), arg, arg)
_normalize_let_binding(arg) = arg

# Names from an `lhs` that would shadow a property when assigned. Plain symbols
# match if they name a property and aren't already declared local; tuples
# expand to their symbol leaves; anything else can't shadow.
_shadowed_lhs(_, _, _) = Symbol[]
_shadowed_lhs(lhs::Symbol, properties, locals) =
    (lhs in properties) && !(lhs in locals) ? [lhs] : Symbol[]
function _shadowed_lhs(lhs::Expr, properties, locals)
    lhs.head === :tuple || return Symbol[]
    out = Symbol[]
    for s in lhs.args
        append!(out, _shadowed_lhs(s, properties, locals))
    end
    out
end

# ── Destructuring declarations ────────────────────────────────────────────────
#
# `(a, b) = rhs` and `(; a, b) = rhs` declare a property per name, read from a hidden
# group property that evaluates `rhs` once.

# The `name => field` pairs of a named destructure's element: `a` and `a::T` read the
# field `a`, `target <= source` reads `source`, and `prefix <= (a, b)` declares
# `prefixa` and `prefixb`.
_named_members(a) = error("unsupported destructuring element: $a")
_named_members(a::Symbol) = [a => a]
function _named_members(a::Expr)
    Meta.isexpr(a, :(::), 2) && return _named_members(a.args[1])
    Meta.isexpr(a, :call, 3) && a.args[1] === :(<=) && a.args[2] isa Symbol ||
        error("unsupported destructuring element: $a")
    _, target, source = a.args
    source isa Symbol && return [target => source]
    Meta.isexpr(source, :tuple) && all(s -> s isa Symbol, source.args) ||
        error("unsupported destructuring element: $a")
    [Symbol(target, field) => field for field in source.args]
end
_named_destructure(lhs) = Meta.isexpr(lhs, :tuple, 1) && Meta.isexpr(lhs.args[1], :parameters) ?
    Pair{Symbol,Symbol}[pair for arg in lhs.args[1].args for pair in _named_members(arg)] : nothing

# Every name a (nested) destructuring declares.
_destructured_names(e) = error("unsupported destructuring element: $e")
_destructured_names(e::Symbol) = Symbol[e]
function _destructured_names(e::Expr)
    Meta.isexpr(e, :(::), 2) && return _destructured_names(e.args[1])
    Meta.isexpr(e, :tuple) || error("unsupported destructuring element: $e")
    members = _named_destructure(e)
    members === nothing ? Symbol[n for arg in e.args for n in _destructured_names(arg)] : first.(members)
end

# The statements of a block; any other expression is one statement.
_statements(x) = Meta.isexpr(x, :block) ? Any[a for a in x.args if !(a isa LineNumberNode)] : Any[x]

# The code a declaration in `meta(T)` runs, as written: the defaults of its arguments
# and its body, in one block; `nothing` for a declaration without a body.
function _declared_code(info)
    rhs = get(info, :rhs, nothing)
    rhs === nothing && return nothing
    code = Expr(:block)
    _map_defaults(default -> (push!(code.args, default); default), Expr(:tuple, get(info, :indices, ())...))
    push!(code.args, rhs)
    code
end

# Peel `Core.@doc "text"` and then `@fresh` off an inline-struct declaration:
# `(wrappers, inner)`, outermost first. `_rewrap` puts them back around a rewrite.
function _peel_struct_wrappers(x)
    wrappers = Expr[]
    for (name, minargs) in ("@doc" => 4, "@fresh" => 2)
        Meta.isexpr(x, :macrocall) && length(x.args) >= minargs &&
            _resolve_macro_name(x.args[1]) === Symbol(name) || continue
        push!(wrappers, x)
        x = x.args[end]
    end
    wrappers, x
end
_rewrap(wrappers, x) = foldr((w, inner) -> Expr(:macrocall, w.args[1:end-1]..., inner), wrappers; init=x)

# The first property matching `found` that `name` reads, directly or through others;
# `nothing` if there is none.
function _first_dependency(found, dependencies, name)
    seen = Set{Symbol}()
    stack = collect(get(dependencies, name, ()))
    while !isempty(stack)
        dependency = pop!(stack)
        dependency in seen && continue
        push!(seen, dependency)
        found(dependency) && return dependency
        append!(stack, get(dependencies, dependency, ()))
    end
    nothing
end

# A property's declaration record, as `meta(T)` holds it.
_declaration(lhs, rhs, lnn; macros=Set{Symbol}(), dependson=Set{Symbol}(), locals=Set{Symbol}(),
             indices=(), indexed=false, cache_version=nothing, result_type=nothing, doc=nothing) =
    (; lhs, macros, rhs, lnn, dependson, locals, indices, indexed, cache_version, result_type, doc)

# The group property's name, `_tuple_a_b` for `(a, b)`.
const _DESTRUCTURE_GROUP = "_tuple_"
_is_destructure_group(name::Symbol) = startswith(String(name), _DESTRUCTURE_GROUP)
# Emit the group property of `lhs = rhs` and return its name. `kwargs` are what the
# declaration's markers set.
function _emit_destructure_group!(oproperties, docs, lhs, rhs, lnn; doc=nothing, kwargs...)
    names = _destructured_names(lhs)
    group = Symbol(_DESTRUCTURE_GROUP, join(names, "_"))
    push!(oproperties, group => _declaration(group, rhs, lnn; locals=Set{Symbol}((names..., group)), doc, kwargs...))
    push!(docs, group => (doc, true))
    group
end
# Emit a property per name `lhs` declares, each read from `source`. A nested tuple is a
# group of its own.
function _emit_destructured!(oproperties, docs, lhs, source, lnn)
    leaf!(name, rhs) = begin
        push!(oproperties, name => _declaration(name, rhs, lnn; locals=Set{Symbol}((name,))))
        push!(docs, name => (nothing, true))
    end
    members = _named_destructure(lhs)
    if members !== nothing
        foreach(((name, field),) -> leaf!(name, Expr(:., source, QuoteNode(field))), members)
        return
    end
    for (i, a) in enumerate(lhs.args)
        if Meta.isexpr(a, :tuple)
            group = _emit_destructure_group!(oproperties, docs, a, :($source[$i]), lnn)
            _emit_destructured!(oproperties, docs, a, group, lnn)
        else
            leaf!(only(_destructured_names(a)), :($source[$i]))
        end
    end
end

# Name of a single kwarg in a `:parameters` block: bare `Symbol`s are
# their own name, `Expr(:kw, name, default)` carries the name as
# `args[1]`, anything else has no name. Per-type methods replace the
# `kw isa Symbol ? … : (Meta.isexpr(kw, :kw) ? … : nothing)` ternary.
_kwarg_name(kw::Symbol) = kw
_kwarg_name(kw::Expr) = Meta.isexpr(kw, :kw) ? kw.args[1] : nothing
_kwarg_name(_) = nothing

# Name of a keyword argument written BEFORE the semicolon: Julia parses
# `Child(__status__ = nothing)` as an `Expr(:kw, …)` sitting in the positional
# argument list. There, and unlike inside a `:parameters` block, a bare `Symbol`
# is a positional VALUE — `Child(x)` passes `x`, it is not the `f(; x)`
# shorthand — so only an `Expr(:kw, …)` names a kwarg.
_positional_kwarg_name(a) = Meta.isexpr(a, :kw) ? a.args[1] : nothing

_include_status(name) = Expr(:call, compute_property, :__self__, :(Val(:__substatus__)), QuoteNode(name))

function _inject_include_kwargs!(call_expr, prop_name)
    params_idx = findfirst(a -> Meta.isexpr(a, :parameters), call_expr.args)
    if params_idx === nothing
        params = Expr(:parameters)
        insert!(call_expr.args, 2, params)
    else
        params = call_expr.args[params_idx]
    end
    has_parent = false
    has_status = false
    # A kwarg can arrive in either of two places, and both mean the same thing
    # to the callee: after the semicolon (the `:parameters` block) or before it
    # (an `Expr(:kw, …)` among the positional args). Scanning only `:parameters`
    # missed `Child(__status__ = nothing)`, injected a second `__status__`, and
    # the call site died with `keyword argument "__status__" repeated` — right
    # on the escape hatch for silencing a subtree's progress.
    for name in Iterators.flatten((
            (_kwarg_name(kw) for kw in params.args),
            (_positional_kwarg_name(a) for a in call_expr.args)))
        name === :__parent__ && (has_parent = true)
        name === :__status__ && (has_status = true)
    end
    has_parent || push!(params.args, Expr(:kw, :__parent__, :__self__))
    # Mounts the child under the parent's tree by OVERRIDING whatever
    # `__status__` default the child type declares — a constructor kwarg seeds
    # the PropertyCache, and that is how every property override works here.
    # `has_status` means the call site already said what it wants, so it wins:
    # `@include kid = Child(; __status__ = nothing)` silences the subtree.
    has_status || push!(params.args, Expr(:kw, :__status__, _include_status(prop_name)))
    call_expr
end

function _process_include_externals!(body)
    # Returned: (prop_name, type_expr) for each `@include`'d external. Used
    # to emit `_analysis_nested_type` so `analyze_structure` walks the
    # included type's tree even when the enclosing struct is
    # `@dynamicstruct` (and therefore HTMXObjects' route walker — which
    # would otherwise emit `_nested_struct_type` — never runs). For `@htmx`
    # structs HTMXObjects also emits `_nested_struct_type`, which
    # `_walk_nested_type` queries first; the duplicate `_analysis_nested_type`
    # entry is redundant but harmless.
    externals = Pair{Symbol, Any}[]
    for (i, arg) in enumerate(body.args)
        arg isa Expr || continue
        expr = arg
        parent_expr = nothing
        while Meta.isexpr(expr, :macrocall) && expr.args[1] != Symbol("@include")
            parent_expr = expr
            expr = expr.args[end]
        end
        Meta.isexpr(expr, :macrocall) && expr.args[1] == Symbol("@include") || continue
        inner = expr.args[end]
        Meta.isexpr(inner, :(=)) || continue
        lhs = inner.args[1]
        rhs = inner.args[2]
        # `@include name = begin … end` (inline sub-router) is an HTMXObjects
        # construct: under `@htmx`, `_convert_include_to_struct!` replaces the
        # block form with a `prop = struct …` inline child BEFORE `dynamicstruct`
        # runs, so a block-RHS `@include` reaching here means a plain
        # `@dynamicstruct` (no routes to mount). Silently degrading it to a
        # block-RHS property is a footgun — `o.name.subfield` then fails at
        # runtime (decision 2026-06-15T00-08-54-324-u2us9y). Error with the
        # route-less fix: `@struct`, which DO already lowers to an inline child.
        if Meta.isexpr(rhs, :block)
            error("`@include $lhs = begin … end` (inline sub-router) is only supported under `@htmx`. A plain `@dynamicstruct` has no routes to mount — use `@struct $lhs = begin … end` for a route-less inline sub-struct.")
        end
        Meta.isexpr(rhs, :call) || continue
        # LHS is a bare prop name `prop` for the classic non-indexed form, or a
        # call expression `prop(args…)` for the indexed-include form
        # (`@include foo(x, y) = External(x, y)`). Either way, the LHS expression
        # is preserved verbatim in the rewritten assignment so DO sees the
        # property as either bare or indexed accordingly.
        prop_name = if lhs isa Symbol
            lhs
        elseif Meta.isexpr(lhs, :call) && lhs.args[1] isa Symbol
            lhs.args[1]
        else
            continue
        end
        type_expr = rhs.args[1]
        push!(externals, prop_name => type_expr)
        _inject_include_kwargs!(rhs, prop_name)
        assignment = :($lhs = $rhs)
        if isnothing(parent_expr)
            body.args[i] = assignment
        else
            parent_expr.args[end] = assignment
        end
    end
    externals
end

# Detect an inline-method signature carrying `__self__` (short or long form,
# with `where` clauses, return annotations, qualified function names such as
# `Base.show`, and `__self__` at any positional index). Returns the original
# signature and where its `__self__` is, or `nothing` when this isn't a
# method-shaped definition with a positional `__self__`.
_detect_inline_method_lhs(_) = nothing
function _detect_inline_method_lhs(lhs::Expr)
    call = _method_call(lhs)
    isnothing(call) && return nothing
    self_idx = findfirst(call.args) do a
        Meta.isexpr(a, :(::), 2) ? a.args[1] === :__self__ : a === :__self__
    end
    # `args[1]` is the callee: `__self__(…)` is no `__self__` argument.
    isnothing(self_idx) || self_idx == 1 ? nothing : (; signature=lhs, self_idx)
end

include("struct_macro.jl")

include("remake.jl")

# The keyword arguments `obj` was constructed with. A remount view's own seed
# is its context, layered over the retained object's seed: `_restore_seeds!`
# restores both.
_construction_seed(obj) = _construction_seed(getfield(obj, :cache))
_construction_seed(pc::PropertyCache) = _construction_seed(pc.cache, pc.seed)
_construction_seed(c::MountedThreadsafeDict, seed) = merge(getfield(c.source, :cache).seed, seed)
_construction_seed(_, seed) = seed
# Identity is the retained object's (`_REMOUNT_INTRINSIC_KEYS` are shared), so a
# view's rebound context never enters it.
_identity_seed(c::MountedThreadsafeDict, _) = _identity_seed(getfield(c.source, :cache))

# --- immutable cache remounting ------------------------------------------------

# These properties define the retained object's disk/materialization identity or
# global cache policy. Rebinding one while sharing the intrinsic cache is a
# contradiction; `remake` is the operation for constructing a new identity.
const _REMOUNT_INTRINSIC_KEYS = (
    :__hash_fields__, :__hash__, :__identity_hash__, :__version_tag__,
    :__cache_base__, :__cache_path__, :__hold_recent_version__, :__strict__,
)

function _remount_source(obj)
    hasfield(typeof(obj), :cache) || error("remount: $(typeof(obj)) is not a @dynamicstruct type")
    pc = getfield(obj, :cache)
    pc isa PropertyCache || error("remount: $(typeof(obj)) does not carry a DynamicObjects PropertyCache")
    c = pc.cache
    if c isa MountedThreadsafeDict
        return c.source, c.shared
    elseif c isa ThreadsafeDict{Symbol,Any}
        return obj, c
    end
    error("remount: $(typeof(obj)) uses unsupported cache $(typeof(c)); remount requires the current threadsafe cache")
end

function _validate_remount_keys(source, changed)
    T = typeof(source)
    fixed = Set(fieldnames(T)[1:end-1])
    changed_fixed = sort!(collect(intersect(Set(changed), fixed)))
    isempty(changed_fixed) || error(
        "remount: fixed field(s) $(join(changed_fixed, ", ")) define object identity; use remake for fixed-field changes")
    intrinsic = sort!(collect(intersect(Set(changed), Set(_REMOUNT_INTRINSIC_KEYS))))
    isempty(intrinsic) || error(
        "remount: intrinsic cache/version property(s) $(join(intrinsic, ", ")) cannot be rebound while retaining cache identity; use remake")
    # Every object has a progress tree, also one whose declaration does not name it.
    unknown = sort!(Symbol[n for n in changed if n !== :__status__ && !_takes_input(source, n)])
    isempty(unknown) || error(
        "remount: unknown context property/properties $(join(unknown, ", ")) on $(nameof(T))")
    versioned = Set{Symbol}()
    for (name, info) in meta(T)
        Symbol("@versioned") in get(info, :macros, Set{Symbol}()) && push!(versioned, name)
    end
    changed_versioned = sort!(collect(intersect(Set(changed), versioned)))
    isempty(changed_versioned) || error(
        "remount: @versioned property/properties $(join(changed_versioned, ", ")) define persisted content identity; use remake")
    nothing
end

# A property whose RHS is exactly `__parent__.<name>` — every name an inline
# child forwards from its parent, and any authored equivalent — is an alias of
# that parent property.
_parent_alias(rhs) = _member_read(rhs, (:__parent__,))

# Aliases that stay context-independent when `__parent__` is rebound to
# `parent_view`, a view of this object's OWN retained parent (`_remount_child`):
# the alias then reads the identical shared value through either parent unless
# the parent view itself routes the target locally. No parent view (an explicit
# `__parent__=` rebinding to an arbitrary object) proves nothing.
_shared_parent_aliases(::Type, ::Nothing) = Dict{Symbol,Symbol}()
function _shared_parent_aliases(::Type{T}, parent_context::Set{Symbol}) where {T}
    aliases = Dict{Symbol,Symbol}()
    for (name, info) in meta(T)
        target = _parent_alias(get(info, :rhs, nothing))
        target === nothing || target in parent_context || (aliases[name] = target)
    end
    aliases
end

# Partition value routing and identify the inputs to seed in the view. `invalidated` is the
# sound transitive closure rooted at explicit context overrides, fresh progress
# state, opaque self-reaches, and nested children (which retain their parent
# object). `opaque` is the part of it reached only through opaque self-reaches:
# those properties MAY read context, so they stay view-local values, but they
# first try the remount namespace, which shares them while they provably read
# none (`_opaque_get!`). Indexed wrapper KEYS are always local so their `o` is
# the mounted object; an indexed property's per-argument subcache is shared only
# when that property is absent from `invalidated` (see the mounted `subcache`
# method above). Shared parent aliases (`_shared_parent_aliases`) are likewise
# local keys — re-read through the current parent — that join neither closure.
function _remount_partition(source, shared::ThreadsafeDict{Symbol,Any}, nt::NamedTuple,
                            forced_local=(), parent_view=nothing, refusing::Bool=false)
    T = typeof(source)
    changed = keys(nt)
    parent_context = parent_view === nothing ? nothing : _remount_context_names(parent_view)
    invalidated, opaque, aliases = _remount_context(T, changed, forced_local, parent_context, (), refusing)
    local_names = Set{Symbol}()
    for (name, info) in meta(T)
        get(info, :indexed, false) || continue
        value = get(shared, name, _missing_sentinel)
        (value === _missing_sentinel || value isa IndexableProperty) && push!(local_names, name)
    end
    # Only an input that the declaration would route locally can change routing.
    # Other construction keywords need neither a view seed nor another memo entry.
    kept = _kept_inputs(getfield(source, :cache).seed, invalidated, aliases, local_names,
                        nt, forced_local)
    if kept !== nothing
        invalidated, opaque, aliases = _remount_context(T, changed, forced_local, parent_context, keys(kept), refusing)
    end
    union!(local_names, invalidated, keys(aliases))
    # Progress is the view's own also when the declaration does not name it; the retained
    # object would otherwise keep a node per request. One built with `__status__ = nothing`
    # reports none, and neither do its views.
    get(getfield(source, :cache).seed, :__status__, missing) === nothing || push!(local_names, :__status__)
    invalidated, local_names, opaque, aliases, kept
end

# The static part of the partition, specialized to its rebound and kept names.
# A nested child instance is always per view, because it holds its parent. What
# depends on the child is not, when it is an inline child whose memoized cache
# every view shares: a sibling reading `pins.ap3` is per view exactly when that
# member reaches context (`_child_read_is_context`). That can depend on what the
# parent already routes per view, through a forwarded name, and adding a sibling
# can make another read context, so the two closures alternate until settled.
#
# The answer depends on the declaration and the rebound and kept names, never
# their values, so it is computed once per shape: `remount` runs per request
# and per child read. The result is shared, so no caller may mutate it. It is held
# per `meta(T)` object, which a re-expanded struct replaces.
const _REMOUNT_CONTEXTS = IdDict{Any,Dict{Any,Any}}()
const _REMOUNT_CONTEXTS_LOCK = ReentrantLock()
function _remount_context(::Type{T}, changed, forced_local, parent_context, kept, refusing::Bool=false) where {T}
    kept_key = isempty(kept) ? () : sort!(collect(Symbol, kept))
    key = (sort!(collect(Symbol, changed)), sort!(collect(Symbol, forced_local)), kept_key, parent_context, refusing)
    _remount_plan(meta(T), key) do
        context = _compute_remount_context(T, changed, forced_local, parent_context, kept, refusing)
        stored = (key[1], key[2], kept_key, parent_context === nothing ? nothing : copy(parent_context), refusing)
        stored, context
    end
end
function _remount_plan(build, declaration, key)
    known = lock(_REMOUNT_CONTEXTS_LOCK) do
        contexts = get(_REMOUNT_CONTEXTS, declaration, nothing)
        contexts === nothing ? nothing : get(contexts, key, nothing)
    end
    known === nothing || return known
    # Outside the lock: computing recurses into child types. A race computes twice.
    stored, context = build()
    lock(_REMOUNT_CONTEXTS_LOCK) do
        get!(() -> Dict{Any,Any}(), _REMOUNT_CONTEXTS, declaration)[stored] = context
    end
    context
end

# With `refusing`, the retained object refuses request context by itself, so what
# reads its parent or a nested child is opaque: shared unless it is refused.
function _compute_remount_context(::Type{T}, changed, forced_local, parent_context, kept, refusing) where {T}
    declarations = meta(T)
    dependencies = _dependency_map(declarations)
    names = Set{Symbol}(name for (name, _) in declarations)

    invalidated = union(Set{Symbol}(changed), Set{Symbol}(forced_local))
    # Progress/status is request-scoped state even when the caller doesn't pass
    # it explicitly. Keeping it local also prevents a mounted request from
    # relabelling/reparenting the retained graph's progress tree on cache hits.
    for name in (:__status__, :__substatus__)
        name in names && push!(invalidated, name)
    end
    # Every nested child retains `__parent__`; never share a child instance whose
    # parent is the retained source object with a mounted view.
    instances = Set{Symbol}(name for name in names if _nested_struct_type(T, Val(name)) !== nothing)
    if refusing
        :__parent__ in invalidated && push!(instances, pop!(invalidated, :__parent__))
    else
        union!(invalidated, instances)
        empty!(instances)
    end
    declared_opaque = _remount_opaque_properties(T)
    # An older expansion carries no opacity data: every computed property is context.
    if declared_opaque === nothing
        union!(invalidated, (name for (name, info) in declarations if get(info, :rhs, nothing) !== nothing))
    end
    # A kept keyword supplies its value even if its default is a child, an
    # alias, or opaque. No dependency of that unevaluated default reaches it.
    kept_names = Set{Symbol}(kept)
    setdiff!(invalidated, kept_names)
    setdiff!(instances, kept_names)
    aliases = filter!(p -> !(first(p) in invalidated || first(p) in kept_names),
                      _shared_parent_aliases(T, parent_context))
    shared_inputs = union(kept_names, keys(aliases))
    # A property whose reads of a child are recorded is decided by those reads, so
    # the child's name is no dependency of it here. `sync!` keeps the full graph.
    child_reads = refusing ? () : _remount_child_reads(T)
    for (name, paths) in child_reads
        deps = get(dependencies, name, nothing)
        deps === nothing && continue
        for path in paths
            child = first(path)
            # Replacing the child itself can change every member.
            child in changed || child in forced_local || delete!(deps, child)
        end
    end
    graph = _DependencyGraph(dependencies)
    while true
        _close_dependents!(invalidated, graph, shared_inputs)
        grew = false
        for (name, paths) in child_reads
            (name in invalidated || name in shared_inputs) && continue
            any(path -> _child_read_is_context(T, path, invalidated, kept_names), paths) || continue
            push!(invalidated, name)
            grew = true
        end
        grew || break
    end
    opaque = declared_opaque === nothing ? Set{Symbol}() :
        setdiff!(Set{Symbol}(declared_opaque), invalidated, shared_inputs)
    union!(opaque, instances)
    _close_dependents!(opaque, graph, union(invalidated, shared_inputs))
    setdiff!(opaque, instances)
    union!(invalidated, opaque, instances)
    invalidated, opaque, aliases
end

# Does reading `path` from the inline child `first(path)` of a `T` view reach
# context, given the `T` names routed per view? Uses the partition the child's own
# view gets (`_remount_child`), so the answer and the routing cannot disagree.
# Holding the instance itself, a name the child does not declare, and anything
# opaque count as context.
function _child_read_is_context(::Type{T}, path, parent_names, kept) where {T}
    first(path) in kept && return false
    length(path) == 1 && return true
    _source_shared_child(T, Val(first(path))) || return true
    C = _nested_struct_type(T, Val(first(path)))
    C === nothing && return true
    member = path[2]
    child_names = Set{Symbol}(first(p) for p in meta(C))
    member in child_names || return true
    changed = Symbol[]
    :__parent__ in child_names && push!(changed, :__parent__)
    :__req__ in child_names && any(p -> first(p) === :__req__, meta(T)) && push!(changed, :__req__)
    forced = (:__status__, (:__prefix__ in child_names ? (:__prefix__,) : ())...)
    # The child need not exist yet. Its declared defaults are conservative;
    # its forwarded names see what this particular parent view shares.
    context, = _remount_context(C, changed, forced, parent_names, ())
    if _source_shared_child(C, Val(member)) && length(path) > 2
        return _child_read_is_context(C, path[2:end], context, ())
    end
    member in context
end

# The names a parent routes per view: none unless it is itself a remount view.
const _NO_CONTEXT_NAMES = Set{Symbol}()
_remount_context_names(o) = begin
    hasfield(typeof(o), :cache) || return _NO_CONTEXT_NAMES
    pc = getfield(o, :cache)
    pc isa PropertyCache || return _NO_CONTEXT_NAMES
    c = pc.cache
    c isa MountedThreadsafeDict ? c.invalidated : _NO_CONTEXT_NAMES
end
_remount_invalidated(o, name::Symbol) = name in _remount_context_names(o)

# --- opaque remount sharing ----------------------------------------------------

# Progress state is observational: reading it never makes a value context-dependent.
const _REMOUNT_STATUS_NAMES = (:__status__, :__substatus__)

# A remount view is identified by its value overlay, which only it owns.
_requester_token(view) = getfield(view, :cache).cache.cache.overlay
_own_failure(e::_RemountContextDependent, requester) =
    e.error !== nothing && e.token.value === _requester_token(requester)

"""
    _OpaqueSubcache

The remount-namespace latch of one opaque property as one view (`requester`)
sees it. Its `AbstractThreadsafeDict` fields are the namespace's dictionaries,
so the ordinary get/`Pending` machinery runs every view on one computation;
`local_dict` holds the requester's own values for keys that read context — the
requester's value cache for a bare property, a per-argument subcache for an
indexed one. A `Pending` on it resolves to the requester's own value instead of
surfacing another view's context dependence.
"""
struct _OpaqueSubcache{L<:AbstractThreadsafeDict} <: AbstractThreadsafeDict{Any,Any}
    lock::ReentrantLock
    cache::_MemoValues
    status::Dict
    computing::Dict
    errors::Dict
    shared::ThreadsafeDict
    local_dict::L
    ns::_OpaqueNamespace
    name::Symbol
    requester::Any
end
_OpaqueSubcache(ns::_OpaqueNamespace, name::Symbol, requester, shared::ThreadsafeDict,
                local_dict::AbstractThreadsafeDict) =
    _OpaqueSubcache(shared.lock, shared.cache, shared.status, shared.computing, shared.errors,
                    shared, local_dict, ns, name, requester)

function Serialization.deserialize(s::Serialization.AbstractSerializer, T::Type{<:_OpaqueSubcache})
    fields = ntuple(_ -> Serialization.deserialize(s), fieldcount(T))
    shared, local_dict, ns, name, requester = fields[6:end]
    _OpaqueSubcache(ns, name, requester, shared, local_dict)
end

# A bare property is keyed by its name, an indexed one by `(indices, kwargs)`.
const _OpaqueBare = _OpaqueSubcache{<:MountedThreadsafeDict}
_taint_key(oc::_OpaqueBare, key) = oc.name
_taint_key(oc::_OpaqueSubcache, key) = (oc.name, key)
_opaque_compute(oc::_OpaqueBare, view, key, s) = _computeproperty(view, oc.name; __status__=s)
_opaque_compute(oc::_OpaqueSubcache, view, key, s) =
    _computeproperty(view, oc.name, key[1]...; __status__=s, key[2]...)
_opaque_substatus_f(oc::_OpaqueBare, key) = _bare_substatus_f(oc.requester, oc.name)
function _opaque_substatus_f(oc::_OpaqueSubcache, (indices, kwargs))
    o, name = oc.requester, oc.name
    () -> compute_property(o, Val(:__substatus__), name, indices...; __status__=o.__status__, __pending__=true, kwargs...)
end
_opaque_local!(oc::_OpaqueBare, key; fetch=Base.fetch, retry_failed=true, link=nothing) =
    _local_bare!(oc.requester, oc.name; fetch, retry_failed, link)
_opaque_local!(oc::_OpaqueSubcache, (indices, kwargs); fetch=Base.fetch, retry_failed=true, link=nothing) =
    _memoize_linked!(link, IndexableProperty(oc.name, oc.requester, oc.local_dict),
                     _property_call_of(indices, kwargs); fetch, retry_failed)
# Opaque names are view-local, so a bare value lands in the requester's overlay.
# Returns whether it stored `value` (a value already there is kept).
function _store_local!(oc::_OpaqueSubcache, key, value)
    c = oc.local_dict
    lock(c.lock) do
        cache = _scope_dict(c.cache, key)
        haskey(cache, key) && return false
        _scope_new_generation!(c, key, _Settling(identity, oc.requester, oc.name))
        cache[key] = value
        true
    end
end

_local_bare!(o, name::Symbol; fetch=Base.fetch, retry_failed=true, link=nothing) =
    get!(_bare_compute(o, name), getfield(o, :cache).cache, name;
         substatus=_bare_substatus_f(o, name), fetch, retry_failed, link)

# The call an opaque key stands for, as `property_settled` reports it.
_opaque_call(oc::_OpaqueBare, key) = ((), (;))
_opaque_call(oc::_OpaqueSubcache, (indices, kwargs)) = (indices, kwargs)

# The guarded `__self__` of one opaque computation for `requester`.
function _probe_view(requester, probe::_OpaqueProbe)
    T = typeof(requester)
    pc = getfield(requester, :cache)
    args = Any[getfield(requester, name) for name in fieldnames(T)[1:end-1]]
    T(_REMOUNT_TOKEN, PropertyCache(_probe_dict(pc.cache, probe), pc.seed), args...)
end

# Compute `key` at most once for every view on the shared latch, under a fresh
# guard. A computation that read context taints the key, gives its value to the
# requester alone, and fails the latch with `_RemountContextDependent`, so every
# other accessor computes the key in its own view.
function _opaque_shared!(oc::_OpaqueSubcache, key; fetch=Base.fetch, retry_failed=true, trace_t0=_trace_clock(), link=nothing)
    t0 = trace_t0
    hit = _peek_hit(oc, key)
    args, kwargs = _opaque_call(oc, key)
    if hit !== _missing_sentinel
        t0 == 0 || _trace_read!(oc.requester, oc.name, _trace_args(args, kwargs), Val(:hit), t0)
        _link_hit!(link, oc, key, hit)
        return hit
    end
    local_value = Ref{Any}(_missing_sentinel)
    compute = _Settling(oc.requester, oc.name, args, kwargs, local_value) do s
        guard = _publish_guard()   # read before `_opaque_compute` takes it
        probe = _OpaqueProbe(oc.requester, oc.name)
        context_dependent(error) = (_ns_taint!(oc.ns, _taint_key(oc, key));
            _RemountContextDependent(oc.name, WeakRef(_requester_token(oc.requester)), error))
        source = _refusing_source(oc)
        source === nothing || return try
            _opaque_compute(oc, source, key, s)
        catch e
            _context_refused(e) || rethrow()
            throw(context_dependent(nothing))
        end
        value = try
            _opaque_compute(oc, _probe_view(oc.requester, probe), key, s)
        catch e
            _seal!(probe) && throw(context_dependent(e))
            rethrow()
        end
        if _seal!(probe)
            # The requester's own value; reported once the latch has failed (`_failed!`).
            # Not stored if an invalidation retracted the computation meanwhile.
            _publishable(guard) && _store_local!(oc, key, value) && (local_value[] = value)
            throw(context_dependent(nothing))
        end
        value
    end
    get!(compute, oc, key; fetch, retry_failed, substatus=_opaque_substatus_f(oc, key), trace_t0=t0, link)
end

# The latch records a context-dependent computation as a failure; its progress
# node reflects what the computation itself did.
_fail_substatus!(s::Treebars.ProgressNode, e::_RemountContextDependent) =
    e.error === nothing ? _finalize_substatus!(s) : _fail_substatus!(s, e.error)

# The retained object of a view whose opaque work it computes itself, else `nothing`.
_refusing_source(oc::_OpaqueSubcache) = (c = getfield(oc.requester, :cache).cache; c.refusing ? c.source : nothing)
# Whether `e` is a computation of such an object that needed request context.
_context_refused(e) = unwrap_error(e) isa Union{RemountSharedContextError,_RemountContextDependent}
# Whether the shared computation of `key` failed because each view computes it for itself.
_needs_own_value(oc::_OpaqueSubcache, key, e) = e isa _RemountContextDependent ||
    (_refusing_source(oc) !== nothing && _context_refused(e) && (_ns_taint!(oc.ns, _taint_key(oc, key)); true))

# What `o` — a view, or the guarded `__self__` of one of its opaque computations — reads
# where the shared `value` of property `name` is a child built with `__parent__ = __self__`.
# That child's parent is the guard of the finished computation that built it, which refuses
# request context. `o` gets its own view of the child instead, with `o` as the parent: the
# child's work stays shared, and only what is refused is computed for `o` (`refusing`).
function _own_child(o, name::Symbol, value)
    _is_dynamic_object(value) || return value
    c = getfield(o, :cache).cache::MountedThreadsafeDict
    held = @lock c.lock get(c.children, value, nothing)
    held === nothing || return held
    child = _retained_object(value)
    builder = get(getfield(child, :cache).seed, :__parent__, nothing)
    shared = c.refusing ? builder === c.source :
        _is_dynamic_object(builder) && _remount_probe(builder) !== nothing && _retained_object(builder) === c.source
    shared || return value
    held = @lock c.lock get(c.children, child, nothing)
    held === nothing || return held
    seed = _own_child_seed(o, name, child, builder)
    view = _remount_child(child, o, seed; refusing=true)
    held = @lock c.lock get!(c.children, child, view)
    # Another task built it first: drop the node made for this one.
    node = get(seed, :__status__, nothing)
    node === get(getfield(held, :cache).seed, :__status__, nothing) || _finalize_substatus!(node)
    held
end
# The child's progress node in the tree of `o`, one per view. What its constructor call was
# given instead (`Child(; __status__ = node)`, or `nothing`) is kept.
function _own_child_seed(o, name::Symbol, child, builder)
    built = getfield(child, :cache).seed
    haskey(built, :__status__) || return (;)
    node = built.__status__
    _parent_node(node) === builder.__status__ || return (; __status__=node)
    probe = _remount_probe(o)
    probe === nothing || return (; __status__=getfield(_own_child(probe.requester, name, child), :cache).seed.__status__)
    (; __status__=_parent_node(node) === o.__status__ ? node : compute_property(o, Val(:__substatus__), name))
end

# Read opaque `key` through `oc`, on behalf of `reader` — the guard of an
# enclosing opaque computation, or `nothing` for the view itself.
function _opaque_get!(oc::_OpaqueSubcache, key, reader; fetch=Base.fetch, retry_failed=true,
                      trace_t0=_trace_clock(), link=nothing)
    # A guard reads values, never handles: a handle could resolve to the
    # requester's context-dependent value after the guard stopped watching.
    reader === nothing || (fetch = _blocking_selector(fetch))
    if !_ns_tainted(oc.ns, _taint_key(oc, key))
        try
            return _opaque_shared!(oc, key; fetch, retry_failed, trace_t0, link)
        catch e
            _needs_own_value(oc, key, e) || rethrow()
            if e isa _RemountContextDependent && _own_failure(e, oc.requester)
                reader === nothing || _taint!(reader, oc.name)
                throw(e.error)
            end
        end
    end
    # Context-dependent: the requester's own value, which is context to a guard.
    reader === nothing || _taint!(reader, oc.name)
    _opaque_local!(oc, key; fetch, retry_failed, link)
end

# `o` is what the property was read on: the view `requester`, or a guard of it (`reader`).
_opaque_bare!(o, requester, name::Symbol, reader; fetch=Base.fetch, link=nothing) = begin
    c = getfield(requester, :cache).cache
    _own_child(o, name, _opaque_get!(_OpaqueSubcache(c.namespace, name, requester, _opaque_store(c), c), name, reader; fetch, link))
end

function _opaque_status(oc::_OpaqueSubcache, key)
    c = _ns_tainted(oc.ns, _taint_key(oc, key)) ? oc.local_dict : oc
    lock(() -> get(c.status, key, nothing), c.lock)
end

# Every read through the guard of an opaque computation. Opaque state is read
# through the namespace on the requester's behalf. Context — anything the
# remount routes view-locally — is served from the requester and taints the
# computation. Everything else is provably context-independent.
function _probe_read(c::MountedThreadsafeDict, probe::_OpaqueProbe, o, name::Symbol; link=nothing)
    requester = probe.requester
    if name in c.opaque
        is_indexed_property(o, name) &&
            return IndexableProperty(name, o, getproperty(requester, name).cache)
        return _opaque_bare!(o, requester, name, probe; link)
    end
    name in c.invalidated && !(name in _REMOUNT_STATUS_NAMES) && _taint!(probe, name)
    link === nothing ? getproperty(requester, name) : _getorcompute_linked(requester, name, link)
end

function _mounted_fetchproperty(fetch, c::MountedThreadsafeDict, o, name::Symbol; retry_failed)
    probe = c.probe
    if probe !== nothing
        name in c.opaque && return fetch(_opaque_bare!(o, probe.requester, name, probe), nothing)
        name in c.invalidated && !(name in _REMOUNT_STATUS_NAMES) && _taint!(probe, name)
        return fetchproperty(fetch, probe.requester, name; retry_failed)
    end
    oc = _OpaqueSubcache(c.namespace, name, o, _opaque_store(c), c)
    rv = _own_child(o, name, _opaque_get!(oc, name, nothing; fetch=identity, retry_failed))
    fetch(rv, _opaque_status(oc, name))
end

_memoize_linked!(link, ip::IndexableProperty{name,<:Any,<:_OpaqueSubcache}, call::PropertyCall;
                 fetch=Base.fetch, retry_failed=true) where {name} = begin
    t0 = _trace_clock()   # before the key, so a traced hit's time includes hashing it
    value = _opaque_get!(ip.cache, _memo_key(call), _remount_probe(ip.o);
                         fetch=_declared_fetch(fetch, ip.o, Val(name)), retry_failed, trace_t0=t0, link)
    _own_child(ip.o, name, value)
end

getstatus(ip::IndexableProperty{<:Any,<:Any,<:_OpaqueSubcache}, indices...; kwargs...) =
    _opaque_status(ip.cache, _memo_key(_property_call(indices, (; kwargs...))))

function Base.fetch(p::Pending{<:_OpaqueSubcache})
    oc = p.cache
    try
        _own_child(oc.requester, oc.name, invoke(Base.fetch, Tuple{Pending}, p))
    catch e
        _needs_own_value(oc, p.key, e) || rethrow()
        e isa _RemountContextDependent && _own_failure(e, oc.requester) && throw(e.error)
        _opaque_local!(oc, p.key; fetch=_blocking_selector(p))
    end
end
Base.isready(p::Pending{<:_OpaqueSubcache}) = invoke(isready, Tuple{Pending}, p) ||
    (_ns_tainted(p.cache.ns, _taint_key(p.cache, p.key)) && haskey(p.cache.local_dict, p.key))

# Observers see each key where it lives: shared until it read context, then local.
function _raw_entries(ip::IndexableProperty{<:Any,<:Any,<:_OpaqueSubcache})
    oc = ip.cache
    shared = invoke(_raw_entries, Tuple{IndexableProperty{<:Any,<:Any,<:AbstractThreadsafeDict}}, ip)
    filter!(e -> !_ns_tainted(oc.ns, _taint_key(oc, e.key)), shared)
    map!(shared, shared) do e
        e.state === :done ? merge(e, (; value=_own_child(ip.o, oc.name, e.value))) : e
    end
    vcat(shared, _raw_entries(IndexableProperty(oc.name, oc.requester, oc.local_dict)))
end
cached_entries(ip::IndexableProperty{<:Any,<:Any,<:_OpaqueSubcache}) =
    [e.key => e.value for e in entries(ip) if e.state === :done]
maybepop!(oc::_OpaqueSubcache, key) = begin
    invoke(maybepop!, Tuple{AbstractThreadsafeDict,Any}, oc, key)
    maybepop!(oc.local_dict, key)
end
Base.empty!(oc::_OpaqueSubcache) = (empty!(oc.shared); empty!(oc.local_dict); oc)

_is_dynamic_object(value) = hasfield(typeof(value), :cache) &&
    getfield(value, :cache) isa PropertyCache

_retained_object(obj) = _is_dynamic_object(obj) ? first(_remount_source(obj)) : obj

# Bind the context DO itself understands structurally. `__req__` is identical
# through a routed request and can be copied from the current parent; `__prefix__`
# is route-relative, so mask the retained value and let the child's own generated
# property recompute it from its new `__parent__`. `seed` adds view-local
# construction context (an inline child's request progress node). When `parent`
# is a view of the child's own retained parent, aliases of parent properties
# that view shares stay shared (`_shared_parent_aliases`). `refusing`: the retained
# child refuses request context, as every child of such an object does.
function _remount_child(child, parent, seed::NamedTuple=(;); refusing::Bool=_refuses_context(parent, child))
    bindings = Pair{Symbol,Any}[]
    retained = _retained_object(child)
    _takes_input(retained, :__parent__) && push!(bindings, :__parent__ => parent)
    if hasproperty(child, :__req__) && hasproperty(parent, :__req__)
        push!(bindings, :__req__ => getproperty(parent, :__req__))
    end
    context = (; bindings...)
    forced = hasproperty(child, :__prefix__) ? (:__prefix__,) : ()
    parent_view = !refusing && _takes_input(retained, :__parent__) &&
        getproperty(retained, :__parent__) === _retained_object(parent) ? parent : nothing
    _remount_impl(child, context, forced, parent_view, seed, refusing)
end
# Whether `o` has property `name`: declared by its type, or given to its constructor. A child
# type need not declare `__parent__` to read the one its parent passes.
_takes_input(o, name::Symbol) = hasproperty(o, name) || haskey(getfield(o, :cache).seed, name)
function _refuses_context(parent, child)
    _is_dynamic_object(parent) || return false
    c = getfield(parent, :cache).cache
    c isa MountedThreadsafeDict && c.refusing &&
        get(getfield(_retained_object(child), :cache).seed, :__parent__, nothing) === c.source
end

"""    _inline_child(owner, ::Val{name}, ::Val{indexed}, args, kwargs, C, ctor)

Construct the inline `@struct` child `name` of `owner`: `C(; ctor...)` on an
ordinary object. On a [`remount`](@ref) view the child is instead resolved on
the retained source — `source.name` or `source.name(args...; kwargs...)`,
realizing and memoizing it there on first access and awaiting an in-flight
construction — and rebound to the view with `_remount_child`. Every view thus
shares one child cache, including in-flight work, rather than each building a
private copy. The view's own progress node from `ctor` seeds the rebound child,
so its progress still hangs under the request.
"""
_inline_child(owner, name::Val, indexed::Val, args, kwargs, ::Type{C}, ctor) where {C} =
    _inline_child(getfield(owner, :cache).cache, owner, name, indexed, args, kwargs, C, ctor)
_inline_child(::AbstractThreadsafeDict, owner, ::Val, ::Val, args, kwargs, ::Type{C}, ctor) where {C} =
    C(; ctor...)
function _inline_child(c::MountedThreadsafeDict, owner, ::Val{name}, indexed::Val, args, kwargs,
                       ::Type, ctor) where {name}
    child = _source_child(getproperty(c.source, name), indexed, args, kwargs)
    _remount_child(child, owner, _inline_child_seed(ctor))
end
_source_child(child, ::Val{false}, args, kwargs) = child
_source_child(ip, ::Val{true}, args, kwargs) = ip(args...; kwargs...)
_inline_child_seed(ctor::NamedTuple{names}) where {names} =
    :__status__ in names ? (; __status__=ctor.__status__) : (;)

# A registered child is always local in the remount partition because it
# holds its parent. To decide whether we can also construct it on the source,
# check its arguments against that partition. Cache only the direct reads of
# each constructor, never a request, a key or a constructed value.
function _can_realize_child(c::MountedThreadsafeDict, name)
    T = typeof(c.source)
    (c.refusing || _remount_opaque_properties(T) === nothing) && return false
    declarations = meta(T)
    constructors = _remount_plan(declarations, :constructors) do
        inputs = _dependency_map(declarations)
        for (n, info) in declarations
            haskey(inputs, n) || continue
            if _nested_struct_type(T, Val(n)) === nothing || !_direct_constructor(n, info)
                delete!(inputs, n)
            end
        end
        :constructors, inputs
    end
    deps = get(constructors, name, nothing)
    deps !== nothing && isdisjoint(deps, c.invalidated)
end

# Exempt just the parent and progress wiring of the outer call. A helper
# receiving __self__ in any other argument or default can read request data.
function _direct_constructor(name, info)
    info.rhs === nothing && return false
    Symbol("@fresh") in info.macros && return false
    body = _statements(info.rhs)
    length(body) == 1 && Meta.isexpr(only(body), :call) || return false
    deps = Set{Symbol}()
    any(arg -> _collect_self_deps!(deps, arg), info.indices) && return false
    for arg in only(body).args
        for input in (Meta.isexpr(arg, :parameters) ? arg.args : (arg,))
            if Meta.isexpr(input, :kw, 2)
                key, value = input.args
                key === :__parent__ && value === :__self__ && continue
                key === :__status__ && value == _include_status(name) && continue
            end
            _collect_self_deps!(deps, input) && return false
        end
    end
    true
end

"""    _adopt_source_child(o, name, key, child)

The nested child `o` stores for property `name` (memo `key` for an indexed one,
`nothing` for a bare one), given the `child` its own constructor call just
built. On an ordinary object that is `child`. On a `remount` view, a child
registered through `_nested_struct_type` (an external `@include`) is the
retained source's settled child for the same key, rebound to the view with
`_remount_child`, when the two were constructed alike (`_same_construction`):
the view then shares that child's caches. A direct, context-independent
constructor can realize that child on the source on first read. A child that the view's context
constructs differently — a constructor argument read rebound context — stays
the view's own. Inline `@struct` children are resolved on the source by
`_inline_child` instead.
"""
# Guard the remount-only dispatch inline: `o.cache` is typed abstract `PropertyCache`, so
# calling the 5-arg method unconditionally forces a runtime dispatch on ordinary objects
# whenever `typeof(o)` declares any nested child (`_nested_struct_type` non-nothing).
# Compiled once for all owners, keys and results, since an ordinary object only passes them on.
Base.@nospecializeinfer function _adopt_source_child(@nospecialize(o), name::Symbol, @nospecialize(key),
                                                      @nospecialize(child))
    hasfield(typeof(o), :cache) || return child
    pc = getfield(o, :cache)
    pc isa PropertyCache{<:MountedThreadsafeDict} ?
        _adopt_source_child(pc, o, Val(name), key, child) : child
end
function _adopt_source_child(pc::PropertyCache{<:MountedThreadsafeDict}, o, ::Val{name}, key,
                             child) where {name}
    T = typeof(o)
    (_nested_struct_type(T, Val(name)) === nothing || _source_shared_child(T, Val(name))) &&
        return child
    c = pc.cache
    _is_dynamic_object(child) || return child
    get(getfield(child, :cache).seed, :__parent__, o) === o || return child
    settled = _source_entry(c, name, key)
    if settled === _missing_sentinel && _can_realize_child(c, name)
        # Use the normal retained read to join a concurrent constructor and
        # respect its publication and invalidation rules. Never publish a view.
        settled = _source_child(getproperty(c.source, name), key)
    end
    _is_dynamic_object(settled) || return child
    _same_construction(child, settled, o, c.source) || return child
    _remount_child(settled, o, _child_context_seed(child))
end

_source_child(child, ::Nothing) = child
_source_child(ip, key::_MemoKey) = ip(key.args...; key.kwargs...)

# Probe without running a constructor that may require request context.
_source_entry(c::MountedThreadsafeDict, name::Symbol, ::Nothing) = get(c.shared, name, _missing_sentinel)
function _source_entry(c::MountedThreadsafeDict, name::Symbol, key::_MemoKey)
    ip = get(c.shared, name, _missing_sentinel)
    ip isa IndexableProperty ? get(ip.cache, key, _missing_sentinel) : _missing_sentinel
end

# Request-scoped creation kwargs, which are not part of a child's construction
# identity. `_remount_child` routes them view-locally together with everything
# derived from them, and an adopted child keeps the view's own.
const _CHILD_CONTEXT_SEEDS = (:__status__, :__req__, :__prefix__)
_child_context_seed(child) = let seed = getfield(child, :cache).seed
    (; (name => seed[name] for name in _CHILD_CONTEXT_SEEDS if haskey(seed, name))...)
end

# Whether `fresh`, built by a view's own constructor call, and the source's
# `settled` child were constructed alike: the same type, fixed fields and
# creation kwargs, where `__parent__` names the view and the source respectively.
function _same_construction(fresh, settled, view, source)
    T = typeof(fresh)
    typeof(settled) === T || return false
    for name in fieldnames(T)[1:end-1]
        _same_input(getfield(fresh, name), getfield(settled, name)) || return false
    end
    a, b = getfield(fresh, :cache).seed, getfield(settled, :cache).seed
    names = Set{Symbol}(name for name in keys(a) if !(name in _CHILD_CONTEXT_SEEDS))
    names == Set{Symbol}(name for name in keys(b) if !(name in _CHILD_CONTEXT_SEEDS)) ||
        return false
    all(names) do name
        name === :__parent__ ? a[name] === view && b[name] === source : _same_input(a[name], b[name])
    end
end
_same_input(a, b) = a === b || isequal(a, b)

"""
    remount(obj; context...)

Return an immutable, same-type view of `obj` with fresh context properties while
retaining the cache identity of unrelated model work. This is the request/job
counterpart to [`remake`](@ref): `remake` constructs a new value and copies only
settled dependency-safe results, whereas `remount` keeps the retained cache's
settled values, in-flight latches/[`Pending`](@ref) handles, mmap values, version
identity, and indexed subcaches for every property proven independent of the
rebound context.

The keyword names are existing non-fixed properties such as `__parent__`,
`__req__`, or `__prefix__`. They, every transitive dependent in `meta(T)`,
progress state, and nested child are routed to a fresh mount-local cache. Each
mounted `IndexableProperty` wrapper is recreated with the mounted owner; its
per-argument cache is shared only when the property is context-independent.
Context-dependent `@cached`/`@mmap` properties bypass their intrinsic disk entry
because the rebound context is intentionally not part of the retained disk
identity.

Each view has its own progress tree, which its children and the shared work it
waits for show in. `remount(obj; __status__=node)` makes the view report into
`node`, and the views of an object built with `__status__ = nothing` report no
progress.

A keyword `obj` was constructed with is an input, not a computed value, and a
view keeps it: `remount(T(; a=0.4); ctx=1).a` is `0.4`, also when the declared
default of `a` reads `ctx`, hands `__self__` to other code, copies a parent
property or builds a nested child. A name the call rebinds takes the rebound
value, and the request-scoped `__status__`, `__req__` and `__prefix__` are
always the view's own. A kept keyword cuts the dependency on its declared
default: if `b = 10a` and the retained object was constructed with `a=0.4`,
the object and its views share `b`. A view that rebinds `a` computes its own `b`.

What reads a nested child is decided by the read. Reading a member of a memoized
inline `@struct` child, `pins.ap3`, makes a property per view only when that member
reaches rebound context, directly, through a forwarded parent name, or through a
nested child; otherwise the property is shared like any other. Holding the child
itself (`f(pins)`) is per view, because the instance holds its view, and so is
reading an opaque member.

An opaque property — one that hands a bare `__self__` to code the dependency
scan cannot follow, such as `fit(key) = run(__self__, key)` — and its dependents
are decided by what they actually read. Views that rebind the same context
names share one computation of each such key, including an in-flight one, so a
poll from a later view awaits the first view's work. That computation receives
a guarded `__self__`: reading rebound context through it (or anything derived
from that context) makes the key context-dependent, so the requesting view keeps
the value it computed and every other view, now and later, computes the key
itself. A shared value that retained its `__self__` cannot read request context
through it afterwards (`RemountSharedContextError`). The retained
object's own computations stay separate from its views'.

A nested child instance is view-local because it holds its parent, but its own
cache is shared: the view's child is the retained source's child remounted onto
the view. A memoized inline `@struct` child read first through a view is
realized on the retained source, so later views reuse it and its settled and
in-flight work; a `@fresh` child stays a fresh view-local child per call. A
child that an opaque property builds with `__parent__ = __self__`, as an
`@include` in a plain `@dynamicstruct` does, is built once for all views. Each
view reads its own view of that child: work that reads rebound context through
the parent is computed for the view, and all other work is shared. An external
`@include` child that is registered as nested, as `@htmx` does, is what its
constructor call builds under the view. If the arguments are independent of
context, the first view can also realize the retained child for that key.
When an argument may read request data, the view only checks an already settled
child. In either case it shares work only if the constructions match (the
parent and request-scoped `__status__`, `__req__` and `__prefix__` aside).
Inside the remounted
child, a `__parent__.<name>` alias (every bare parent name an inline child
reads) of a parent property the view shares is still shared, so child work
built on context-independent parent state is reused too.

Fixed fields, `@versioned` properties, and cache/hash/path dunders are rejected:
changing any of those means the object identity changed, so use `remake`.

"""
function _remount_impl(obj, nt::NamedTuple, forced_local=(), parent_view=nothing,
                      local_seed::NamedTuple=(;), refusing::Bool=false)
    source, shared = _remount_source(obj)
    changed = keys(nt)
    _validate_remount_keys(source, changed)
    # `local_seed` is internal view-local construction state (`_remount_child`'s
    # progress node). It is not a declared property, so it skips validation, but
    # like forced keys it is view-specific: local and invalidated.
    invalidated, local_names, opaque, aliases, kept = _remount_partition(source, shared,
        nt, (forced_local..., keys(local_seed)...), parent_view, refusing)
    # Views rebinding the same context share one namespace for their opaque work.
    namespace = isempty(opaque) ? nothing :
        _opaque_namespace(shared, setdiff(invalidated, opaque))
    seed = kept === nothing ? merge(nt, local_seed) : merge(kept, nt, local_seed)
    mounted = MountedThreadsafeDict(shared, source, local_names, invalidated, seed,
                                    opaque, namespace, aliases,
                                    kept === nothing ? () : keys(kept), refusing)
    # The request context and the kept inputs are this view's creation inputs:
    # record them as the seed so `clear_mem_caches!` on the view restores them
    # into the overlay, and no invalidation drops them.
    pc = PropertyCache(mounted, seed)
    T = typeof(source)
    fixed = fieldnames(T)[1:end-1]
    args = Any[getfield(source, name) for name in fixed]
    applicable(T, _REMOUNT_TOKEN, pc, args...) || error(
        "remount: $(nameof(T)) was expanded before remount support; re-expand its @dynamicstruct/@htmx definition")
    T(_REMOUNT_TOKEN, pc, args...)
end

# The construction inputs of the retained object (`inputs`, its `PropertyCache.seed`)
# that a view keeps. A name the view shares needs nothing: the view reads the
# retained object's seeded value. A name the declaration routes locally would
# be recomputed from its declared default, read again through the view's parent,
# or rebuilt as a nested child, so the view is seeded with the retained object's
# value instead. What the view binds itself stays the view's own: the rebound
# context (`nt`), masked names (`forced_local`), its own construction state
# (`local_seed`) and request-scoped state (`_CHILD_CONTEXT_SEEDS`, progress).
# `nothing` when the view keeps none, which is what most views do.
function _kept_inputs(@nospecialize(inputs::NamedTuple), invalidated, aliases, wrappers,
                      @nospecialize(nt::NamedTuple), forced_local)
    names = nothing
    for name in keys(inputs)
        (name in invalidated || haskey(aliases, name) || name in wrappers) || continue
        (haskey(nt, name) || name in forced_local ||
         name in _CHILD_CONTEXT_SEEDS || name in _REMOUNT_STATUS_NAMES) && continue
        names === nothing ? (names = Symbol[name]) : push!(names, name)
    end
    names === nothing && return nothing
    NamedTuple{Tuple(names)}(Tuple(inputs[name] for name in names))
end

function remount(obj; kwargs...)
    _remount_impl(obj, values(kwargs))
end
@doc (@doc _remount_impl) remount

# --- Error display for property computations ---

"""
    PropertyComputationError <: Exception

Wraps an error that occurred during lazy property computation, adding context
about which property failed (property name, type, indices/kwargs). The original
exception and backtrace are stored in the `cause` field.
"""
struct PropertyComputationError <: Exception
    type_name::String
    property::Symbol
    indices::Tuple
    kwargs::Tuple  # tuple of pairs
    cause::Any
end
_property_error(o, name::Symbol, args::Tuple, kwargs, err, bt=nothing) =
    PropertyComputationError(string(nameof(typeof(o))), name, args, Tuple(pairs(kwargs)), (err, bt))

"""
    unwrap_error(e)

Recursively unwrap `TaskFailedException`, `CompositeException`,
`CapturedException` (thrown by `asyncmap`) and `PropertyComputationError`
wrappers to find the root cause exception. For a
computation that ran in a worker process (`configure_queue!(; workers=1)`) that
is the worker's exception itself, of its type and with its fields. An exception
that could not cross returns a `DynamicObjects.RemoteComputationError` holding
the worker's printout, which says why.
"""
unwrap_error(e::Base.TaskFailedException) = unwrap_error(e.task.exception)
unwrap_error(e::CompositeException) = unwrap_error(first(e.exceptions))
unwrap_error(e::CapturedException) = unwrap_error(e.ex)
unwrap_error(e::PropertyComputationError) = unwrap_error(_cause_error(e))
unwrap_error(e) = e

# Extract the exception from cause (which may be a (exception, backtrace) tuple)
_cause_error(e::PropertyComputationError) = _unwrap_cause(e.cause)
_unwrap_cause(c::Tuple) = first(c)
_unwrap_cause(c) = c
_cause_bt(c::Tuple) = length(c) >= 2 ? c[2] : nothing
_cause_bt(_) = nothing

# Compact, truncated repr for error messages — avoids dumping huge DataFrames/
# arrays that happen to be passed as property arguments. Small values (numbers,
# strings, symbols) render identically to `repr`; large/multi-line values
# collapse to a one-line `summary`-style snippet.
function _short_repr(v; limit=120)
    s = sprint(show, v; context=(:limit => true, :compact => true, :displaysize => (3, limit)))
    nl = findfirst('\n', s)
    isnothing(nl) || (s = summary(v))
    length(s) > limit ? first(s, limit - 1) * "…" : s
end

function _format_property_key(name, indices, kwargs)
    s = string(name)
    pos_parts = !isempty(indices) ? _short_repr.(collect(indices)) : String[]
    kw_parts = ["$k=$(_short_repr(v))" for (k, v) in kwargs]
    all_parts = isempty(pos_parts) && !isempty(kw_parts) ?
        ["; " * join(kw_parts, ", ")] :
        vcat(pos_parts, isempty(kw_parts) ? String[] : ["; " * join(kw_parts, ", ")])
    isempty(all_parts) ? s : s * "(" * join(all_parts, ", ") * ")"
end

function Base.showerror(io::IO, e::PropertyComputationError)
    key = _format_property_key(e.property, e.indices, e.kwargs)
    print(io, "PropertyComputationError: computing `$key` on $(e.type_name)\n")
    cause_err = _cause_error(e)
    cause_bt = _cause_bt(e.cause)
    print(io, "  Caused by: ")
    _show_cause(io, cause_err, cause_bt)
end
# PropertyComputationError prints its own filtered backtrace via the 2-arg
# showerror; nested ones must use that path. Otherwise prefer the 3-arg form
# when a backtrace is available.
_show_cause(io, err, bt) =
    err isa PropertyComputationError || bt === nothing ? showerror(io, err) : showerror(io, err, bt)

include("structure.jl")

include("reflection.jl")

# --- governed semantic materialization ---------------------------------------
#
# Applications do not construct a store. A semantic framework hands DO the root
# it already retained plus a pure-data `(scope, key, retention)` context. DO
# then executes through the ordinary property machinery, so the existing
# ThreadsafeDict memoization, per-path disk locks, cache identity, @versioned
# layout, atomic serialization, and mmap validation remain the only storage
# implementation. This registry owns lifecycle metadata only; it is not a
# second value cache.

mutable struct _MaterializationOwner
    id::String
    registry_key::Tuple{UInt,Symbol,String}
    root_type::Type
    scope::Symbol
    key_digest::String
    identity::String
    version::String
    retention::Any
    handle::WeakRef
    active::Int
    released::Bool
    release_reason::Union{Nothing,Symbol}
    last_access::Float64
    owned_paths::Dict{String,String}
    unowned_paths::Set{String}
end

const _MATERIALIZATION_OWNERS_LOCK = ReentrantLock()
const _MATERIALIZATION_OWNERS = Dict{Tuple{UInt,Symbol,String},_MaterializationOwner}()
const _MATERIALIZATION_PROCESS_TOKEN = Ref{Union{Nothing,String}}(nothing)
const _MATERIALIZATION_MARKER = ".dynamicobjects-owner"

function _materialization_process_token()
    token = _MATERIALIZATION_PROCESS_TOKEN[]
    token === nothing || return token
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        token = _MATERIALIZATION_PROCESS_TOKEN[]
        if token === nothing
            token = persistent_hash((getpid(), time_ns(), objectid(current_task())))
            _MATERIALIZATION_PROCESS_TOKEN[] = token
        end
        token
    end
end

function _materialization_context(context::NamedTuple)
    haskey(context, :scope) || error(
        "materialization context must contain `scope`")
    haskey(context, :key) || error(
        "materialization context must contain `key`")
    scope = context.scope
    scope isa Symbol || error(
        "materialization context `scope` must be a Symbol, got $(typeof(scope))")
    retention = get(context, :retention, nothing)
    if retention !== nothing
        retention isa NamedTuple || error(
            "materialization context `retention` must be `nothing` or a NamedTuple")
        unknown = setdiff(Set(keys(retention)), Set((:max_entries, :ttl)))
        isempty(unknown) || error(
            "unknown materialization retention fields: $(join(sort!(string.(collect(unknown))), ", "))")
        max_entries = get(retention, :max_entries, nothing)
        ttl = get(retention, :ttl, nothing)
        (max_entries === nothing || (max_entries isa Integer && max_entries > 0)) ||
            error("materialization retention `max_entries` must be a positive integer or nothing")
        (ttl === nothing || (ttl isa Real && ttl > 0)) ||
            error("materialization retention `ttl` must be a positive number of seconds or nothing")
        retention = (;max_entries, ttl)
    end
    key_digest = try
        persistent_hash(context.key)
    catch e
        error("materialization context `key` must have a stable serializable identity: $(sprint(showerror, e))")
    end
    (;scope, key_digest, retention)
end

function _materialization_handle(root)
    hasfield(typeof(root), :cache) || error(
        "governed materialization root $(typeof(root)) is not a @dynamicstruct")
    property_cache = getfield(root, :cache)
    property_cache isa PropertyCache || error(
        "governed materialization root $(typeof(root)) has no DynamicObjects PropertyCache")
    cache = property_cache.cache
    cache = cache isa MountedThreadsafeDict ? cache.shared : cache
    # ThreadsafeDict itself is immutable, so WeakRef does not track its
    # reachability reliably. Its mutable value Dict has the same lifetime and
    # is retained by every mounted view of the shared cache.
    cache isa ThreadsafeDict ? cache.cache : cache
end

function _materialization_identity(root)
    try
        (;
            identity=string(root.__identity_hash__),
            version=string(root.__version_tag__),
            path=normpath(abspath(_disk_directory(root))),
        )
    catch e
        error("governed materialization root $(typeof(root)) has no usable cache identity: $(sprint(showerror, e))")
    end
end

_materialization_marker(path::AbstractString) =
    joinpath(path, _MATERIALIZATION_MARKER)

function _read_materialization_marker(marker)
    isfile(marker) || return nothing
    try
        strip(read(marker, String))
    catch
        nothing
    end
end

function _contest_materialization_marker!(marker, existing, claimant)
    isdir(dirname(marker)) || return nothing
    try
        open(marker, "w") do io
            println(io, "contested")
            existing === nothing || println(io, existing)
            println(io, claimant)
        end
    catch
        # A marker that cannot be made explicitly contested is still unowned;
        # cleanup requires an exact token match and therefore stays fail-closed.
    end
    nothing
end

function _claim_materialization_path!(owner::_MaterializationOwner, path)
    path in owner.unowned_paths && return false
    haskey(owner.owned_paths, path) && return true
    if ispath(path)
        marker = _materialization_marker(path)
        existing = _read_materialization_marker(marker)
        if existing == owner.id
            owner.owned_paths[path] = marker
            return true
        end
        existing === nothing ||
            _contest_materialization_marker!(marker, existing, owner.id)
        push!(owner.unowned_paths, path)
        return false
    end
    marker = _materialization_marker(path)
    mkpath(dirname(path))
    try
        # Claim the data directory itself atomically. Keeping the marker inside
        # it matters for @versioned roots: stale-version pruning removes sibling
        # directories, so an out-of-tree marker would be mistaken for a stale
        # version and deleted before governance could prove ownership.
        mkdir(path)
    catch
        existing = _read_materialization_marker(marker)
        existing === nothing ||
            _contest_materialization_marker!(marker, existing, owner.id)
        push!(owner.unowned_paths, path)
        return false
    end
    open(marker, "w") do io
        write(io, owner.id)
    end
    owner.owned_paths[path] = marker
    true
end

function _new_materialization_owner(root, normalized, handle, identity)
    registry_key = (objectid(handle), normalized.scope, normalized.key_digest)
    owner_id = persistent_hash((
        _materialization_process_token(), registry_key,
        typeof(root), identity.identity, identity.version,
    ))
    _MaterializationOwner(
        owner_id, registry_key, typeof(root), normalized.scope,
        normalized.key_digest, identity.identity, identity.version,
        normalized.retention, WeakRef(handle), 0, false, nothing, time(),
        Dict{String,String}(), Set{String}(),
    )
end

function _materialization_owner_locked(root, context; create::Bool)
    normalized = _materialization_context(context)
    handle = _materialization_handle(root)
    registry_key = (objectid(handle), normalized.scope, normalized.key_digest)
    owner = get(_MATERIALIZATION_OWNERS, registry_key, nothing)
    if owner === nothing
        create || return nothing, normalized
        identity = _materialization_identity(root)
        owner = _new_materialization_owner(root, normalized, handle, identity)
        _MATERIALIZATION_OWNERS[registry_key] = owner
    else
        owner.handle.value === handle || error(
            "materialization ownership identity was reused after its root became unreachable; run `materialization_gc!()` and retry")
        isequal(owner.retention, normalized.retention) || error(
            "materialization retention changed for a live $(owner.scope) owner")
    end
    owner, normalized
end

function _cleanup_materialization_owner!(owner::_MaterializationOwner)
    deleted = String[]
    preserved = String[]
    for (path, marker) in owner.owned_paths
        if _read_materialization_marker(marker) != owner.id || islink(path)
            push!(preserved, path)
            continue
        end
        try
            ispath(path) && rm(path; recursive=true, force=true)
            push!(deleted, path)
        catch
            push!(preserved, path)
        end
    end
    append!(preserved, owner.unowned_paths)
    (;deleted, preserved)
end

function _materialization_gc_locked!()
    collected = String[]
    deleted = String[]
    preserved = String[]
    for (key, owner) in collect(_MATERIALIZATION_OWNERS)
        owner.released || continue
        owner.active == 0 || continue
        owner.handle.value === nothing || continue
        cleanup = _cleanup_materialization_owner!(owner)
        append!(deleted, cleanup.deleted)
        append!(preserved, cleanup.preserved)
        push!(collected, owner.id)
        delete!(_MATERIALIZATION_OWNERS, key)
    end
    (;collected, deleted_paths=deleted, preserved_paths=preserved)
end

"""
    materialization_gc!()

Collect storage owned by semantic roots that their provider has released and
that are no longer reachable or executing. Framework lifecycle hooks call this
opportunistically; applications do not need a cleanup loop. Cache directories
that pre-date governance, are symlinks, or have conflicting ownership markers
are preserved.
"""
materialization_gc!() = lock(_MATERIALIZATION_OWNERS_LOCK) do
    _materialization_gc_locked!()
end

function _begin_materialization!(context, root)
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        _materialization_gc_locked!()
        owner, _ = _materialization_owner_locked(root, context; create=true)
        identity = _materialization_identity(root)
        (owner.identity == identity.identity && owner.version == identity.version) ||
            error("materialization cache identity/version changed for a retained root")
        owner.active += 1
        owner.last_access = time()
        owner
    end
end

# The root's cache directory is claimed only when an automatic value is about
# to be written into it. An execution that stores nothing — a fresh request
# root, a callback-form operation, a memory-tier result — must not create the
# directory or its marker: the default `__cache_base__` is relative to the
# process cwd, and a claim made by an owner that never stores would contest the
# directory against a later owner that does.
function _claim_materialization_root!(owner::_MaterializationOwner, root)
    path = _materialization_identity(root).path
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        _claim_materialization_path!(owner, path)
    end
end

function _end_materialization!(owner::_MaterializationOwner)
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        owner.active > 0 || error("materialization lease underflow")
        owner.active -= 1
        # `retention=nothing` is the HTMX fresh-request contract: there is no
        # provider-held root and therefore no later eviction callback.
        if owner.retention === nothing
            owner.released = true
            owner.release_reason = :request
        end
        _materialization_gc_locked!()
    end
    nothing
end

function _with_materialization_owner(f::F, context::NamedTuple, root) where {F}
    owner = _begin_materialization!(context, root)
    try
        f(owner)
    finally
        _end_materialization!(owner)
    end
end

function _execute_materialization_target(target, name::Symbol, descriptor, call::PropertyCall, fetch)
    if descriptor.indexed
        property = getproperty(target, name)
        fetch === Base.fetch && return _call_property(property, call)
        descriptor.fixed && error(
            "constructor input `$name` does not accept a fetch selector")
        _never_cache(target, Val(name)) && error(
            "property `$name` is declared `@fresh` and does not accept a fetch selector")
        return memoize!(property, call; fetch)
    end
    fetch === Base.fetch || error(
        "non-indexed property `$name` does not accept a fetch selector")
    (isempty(call.args) && isempty(call.kwargs)) || error(
        "non-indexed property `$name` does not accept operation arguments")
    getproperty(target, name)
end

function _timed_materialization_target(target, name::Symbol, descriptor, call::PropertyCall, fetch)
    # This is the same compiler counter Base.@time uses. Its enable/disable
    # operations nest, so concurrent/nested governed executions do not turn
    # collection off underneath one another.
    Base.cumulative_compile_timing(true)
    compile_started = first(Base.cumulative_compile_time_ns())
    wall_started = time_ns()
    try
        value = _execute_materialization_target(target, name, descriptor, call, fetch)
        wall_ns = time_ns() - wall_started
        compile_ns =
            first(Base.cumulative_compile_time_ns()) - compile_started
        (;
            value,
            elapsed_seconds=_effective_compute_seconds(wall_ns, compile_ns),
        )
    finally
        Base.cumulative_compile_timing(false)
    end
end

function _materialization_path_within(root::AbstractString, path::AbstractString)
    relative = relpath(normpath(abspath(path)), normpath(abspath(root)))
    relative == "." && return true
    isabspath(relative) && return false
    parts = splitpath(relative)
    isempty(parts) || first(parts) != ".."
end

function _automatic_materialization_eligible(owner::_MaterializationOwner,
        target, name::Symbol, descriptor)
    owner.retention === nothing && return false
    descriptor.fixed && return false
    descriptor.output.materialization.tier === :automatic || return false
    !_remount_invalidated(target, name)
end

_automatic_materialization_owned(owner::_MaterializationOwner,
        path::AbstractString) =
    any(owner.owned_paths) do (root, marker)
        _read_materialization_marker(marker) == owner.id &&
            _materialization_path_within(root, path)
    end

_automatic_materialization_allowed(owner::_MaterializationOwner,
        target, name::Symbol, descriptor, path::AbstractString) =
    _automatic_materialization_eligible(owner, target, name, descriptor) &&
        _automatic_materialization_owned(owner, path)

function _automatic_materialization_slot(target, name::Symbol, descriptor,
        args, kwargs::NamedTuple)
    if descriptor.indexed
        property = getproperty(target, name)
        property isa IndexableProperty || return nothing
        return property.cache, _memo_key(Tuple(args), kwargs)
    end
    hasfield(typeof(target), :cache) || return nothing
    property_cache = getfield(target, :cache)
    property_cache isa PropertyCache || return nothing
    property_cache.cache, name
end

function _set_automatic_materialization_cache!(target, name, descriptor,
        args, kwargs, value)
    slot = _automatic_materialization_slot(
        target, name, descriptor, args, kwargs)
    slot === nothing && return false
    cache, key = slot
    if cache isa AbstractThreadsafeDict
        # Computed stores publish directly into the wrapped dictionary rather
        # than through `setindex!`: mounted caches use the same distinction to
        # preserve shared-vs-request-local routing, and plain ThreadsafeDicts do
        # not expose a public `setindex!` mutation path.
        lock(cache.lock) do
            if haskey(cache.cache, key) || haskey(cache.computing, key)
                _on_hit!(cache, key)
            else
                _scope_new_generation!(cache, key, _Settling(identity, target, name))
            end
            cache.cache[key] = value
        end
    else
        cache[key] = value
    end
    true
end

# Replace the memory value of `name(args...; kwargs...)` with `replacement` — or drop it
# (`_missing_sentinel`) so it reloads from disk — only while it still holds `value`.
# Returns whether it did (`true` when the slot cannot be located: nothing to guard).
function _swap_automatic_slot!(target, name, descriptor, args, kwargs, value, replacement)
    slot = _automatic_materialization_slot(target, name, descriptor, args, kwargs)
    slot === nothing && return true
    cache, key = slot
    swap() = begin
        _holds_value(cache, key, value) || return false
        if replacement === _missing_sentinel
            maybepop!(cache, key)
        elseif replacement !== value
            if cache isa AbstractThreadsafeDict
                # Replacing a value with its mmap representation keeps the
                # ownership of the original generation, including other readers.
                _on_hit!(cache, key)
                cache.cache[key] = replacement
            else
                cache[key] = replacement
            end
        end
        true
    end
    cache isa AbstractThreadsafeDict ? lock(swap, cache.lock) : swap()
end

_holds_value(cache, key, value) = get(cache, key, _missing_sentinel) === value
_holds_value(cache::AbstractThreadsafeDict, key, value) =
    get(cache.cache, key, _missing_sentinel) === value
# On a remount view a bare opaque value is shared through the view's namespace, not the
# retained object's cache (a context-dependent one, held by the view alone, is not shared).
_holds_value(cache::MountedThreadsafeDict, key::Symbol, value) =
    key in cache.opaque && cache.namespace !== nothing ?
        get(_opaque_store(cache), key, _missing_sentinel) === value :
        get(cache.cache, key, _missing_sentinel) === value

function _clear_automatic_materialization_cache!(target, name, descriptor,
        args, kwargs)
    slot = _automatic_materialization_slot(
        target, name, descriptor, args, kwargs)
    slot === nothing && return false
    cache, key = slot
    maybepop!(cache, key)
    true
end

function _drop_automatic_materialization!(cache_path)
    rm(cache_path; force=true)
    rm(_automatic_materialization_path(cache_path); force=true)
    nothing
end

# Automatic storage may change where a value lives, never its type: a reload
# must have exactly the computed value's type. Metadata records that type at
# write time, and an entry that reloads as anything else is deleted so the
# caller recomputes. A legacy mmap entry written before the type was recorded
# may hold a densified wrapper, so it is not trusted either; legacy serialized
# entries are, since serialization round-trips types. A usable value comes back
# wrapped in `Some` so a stored `nothing` stays distinguishable from "unusable".
function _read_automatic_materialization!(metadata, cache_path)
    expected = get(metadata, :value_type, nothing)
    value = try
        expected === nothing && metadata.format === :mmap ? nothing :
            Some(load(Val(metadata.format), cache_path, nothing))
    catch e
        _drop_automatic_materialization!(cache_path)
        @warn "Automatic materialization cache read failed; deleting it and recomputing" cache_path exception=e
        return nothing
    end
    if value === nothing ||
            (expected !== nothing && typeof(something(value)) !== expected)
        _drop_automatic_materialization!(cache_path)
        @warn "Automatic materialization entry does not reload as its computed type; deleting it and recomputing" cache_path recorded_type=expected
        return nothing
    end
    value
end

function _load_automatic_materialization!(owner, target, name, descriptor,
        args, kwargs::NamedTuple)
    loading = _wait_clock()   # a read's time includes naming its entry
    cache_path = get_cache_path(target, name, args...; kwargs...)
    _automatic_materialization_allowed(
        owner, target, name, descriptor, cache_path) || return nothing
    path_lock = get_path_lock!(
        _AUTOMATIC_MATERIALIZATION_DISK_LOCKS, cache_path)
    lock(path_lock) do
        metadata = _automatic_materialization_metadata(cache_path)
        metadata === nothing && return nothing
        get_cache_status(cache_path) === :ready || return nothing
        read = try
            _read_automatic_materialization!(metadata, cache_path)
        finally
            loading == 0 || _observe_wait!(:disk_load, loading)
        end
        read === nothing && return nothing
        value = something(read)
        _set_automatic_materialization_cache!(
            target, name, descriptor, args, kwargs, value) || return nothing
        (;tier=metadata.format === :mmap ? :mmap : :serialized, value)
    end
end

function _automatic_materialization_choice(value, elapsed_seconds)
    value isa Union{Pending,Task,Channel} &&
        return (;tier=:memory, format=nothing, estimated_bytes=nothing)
    estimated_bytes = _observed_bytes(value)
    large = estimated_bytes !== nothing &&
        estimated_bytes >= _AUTOMATIC_MATERIALIZATION_MIN_BYTES
    expensive = elapsed_seconds >= _AUTOMATIC_MATERIALIZATION_MIN_SECONDS
    (large || expensive) ||
        return (;tier=:memory, format=nothing, estimated_bytes)
    # Memory-mapping pays off only for a large value: pages load lazily and are
    # shared through the OS page cache instead of copied into the heap. A small
    # value promoted only for being slow is read back whole either way, and a
    # mapping per tiny file just costs mapping slots, so it serializes.
    format = large && _automatic_mmap_eligible(value) ? :mmap : :serial
    (;tier=format === :mmap ? :mmap : :serialized, format, estimated_bytes)
end

function _persist_automatic_materialization!(owner, root, target, name,
        descriptor, args, kwargs::NamedTuple, value, elapsed_seconds)
    _automatic_materialization_eligible(owner, target, name, descriptor) ||
        return value
    choice = _automatic_materialization_choice(value, elapsed_seconds)
    choice.format === nothing && return value
    # A value an invalidation dropped, or whose computation it retracted, is stale: not
    # persisted, and the memory slot is replaced or dropped only while it still holds it.
    holds() = _swap_automatic_slot!(target, name, descriptor, args, kwargs, value, value)
    holds() || return value
    cache_path = get_cache_path(target, name, args...; kwargs...)
    _claim_materialization_root!(owner, root)
    _automatic_materialization_owned(owner, cache_path) || return value
    path_lock = get_path_lock!(
        _AUTOMATIC_MATERIALIZATION_DISK_LOCKS, cache_path)
    lock(path_lock) do
        existing = _automatic_materialization_metadata(cache_path)
        if existing !== nothing && get_cache_status(cache_path) === :ready
            # Another writer stored it meanwhile: read that entry instead.
            loading = _wait_clock()
            read = try
                _read_automatic_materialization!(existing, cache_path)
            finally
                loading == 0 || _observe_wait!(:disk_load, loading)
            end
            if read !== nothing
                if existing.format === :mmap
                    stored = something(read)
                    _swap_automatic_slot!(
                        target, name, descriptor, args, kwargs, value, stored) || return value
                    return stored
                end
                _swap_automatic_slot!(
                    target, name, descriptor, args, kwargs, value, _missing_sentinel)
                return value
            end
        end

        metadata_path = _automatic_materialization_path(cache_path)
        saving = 0.0
        try
            holds() || return value
            saving = _wait_clock()
            mkpath(dirname(cache_path))
            format = choice.format
            stored = nothing
            if format === :mmap && !_try_save_automatic_mmap(cache_path, value)
                format = :serial
            end
            if format === :mmap
                stored = load(Val(:mmap), cache_path, nothing)
                if typeof(stored) !== typeof(value)
                    # The type's mmap format does not round-trip this value's
                    # exact type (e.g. a `TreeData` whose leaves are views).
                    # Serialization does, so use it; warn once per type pair.
                    @warn "Automatic mmap would reload $(typeof(value)) as $(typeof(stored)); serializing instead" cache_path _id=hash((typeof(value), typeof(stored))) maxlog=1
                    finalize(stored)   # unmap before replacing the file
                    stored = nothing
                    format = :serial
                end
            end
            format === :serial && _atomic_save(Val(:serial), cache_path, value)
            metadata = (;
                format,
                estimated_bytes=choice.estimated_bytes,
                compute_seconds=elapsed_seconds,
                value_type=typeof(value),
            )
            _atomic_save(Val(:serial), metadata_path, metadata)
            saving == 0 || _observe_wait!(:disk_save, saving)
            saving = 0.0
            # Invalidated while saving: the entry would outlive the invalidation.
            if !_swap_automatic_slot!(target, name, descriptor, args, kwargs, value,
                    format === :mmap ? stored : _missing_sentinel)
                stored === nothing || finalize(stored)   # unmap before removing the file
                _drop_automatic_materialization!(cache_path)
                return value
            end
            format === :mmap && return stored
        catch e
            saving == 0 || _observe_wait!(:disk_save, saving)
            _drop_automatic_materialization!(cache_path)
            @warn "Automatic materialization persistence failed; keeping the computed value in memory" cache_path exception=e
        end
        value
    end
end

"""
    execute_materialization(f, context, root)
    execute_materialization(context, root) do
        # explicitly selected DynamicObjects access mode
    end
    execute_materialization(context, root, target, property, args...; kwargs...)
    execute_materialization(context, object, property, args...; kwargs...)
    execute_materialization(context, root, target, property, call::PropertyCall; fetch)
    execute_materialization(context, object, property, call::PropertyCall; fetch)

Execute a DynamicObjects property under framework-owned storage governance.
`context` is the pure-data `(; scope, key, retention)` record supplied by a
semantic host; ordinary applications call their operations normally and never
construct a store. `root` is the retained application root and `target` is the
mounted object that owns `property`. Omit `target` to execute on the root itself.
For example, `execute_materialization(context, root, :result, :draft)` executes
`root.result(:draft)` under the same policy as the explicit root-and-target form.
An indexed constructor input such as `transform(i)` without a body calls the
supplied function directly. Only memoized indexed properties accept a
non-default `fetch` selector for deferred execution. The selector
reaches the property cache without entering the application argument key
or automatic storage path. Pass a [`PropertyCall`](@ref) when the property has a
keyword of its own named `fetch`.

The executor adds an active lease around the existing DO property machinery.
For an ordinary property on a retained root it observes the actual result and
automatically keeps small/cheap values in memory, serializes large or expensive
values, and memory-maps large plain `Array`s of supported isbits eltypes. Fresh
request roots recompute across requests. The root's cache directory and its
ownership marker are created only when a value is actually written to disk, so
an execution that stores nothing — any fresh request root, the callback form, a
result kept in memory — touches no files. Existing `@fresh`, `@cached`, and
`@mmap` declarations remain compatibility overrides; applications do not need
them for governed execution.

Governance covers exactly the executed `property` on `target`. Properties it
reads while computing — siblings, nested DO objects, `@struct` children — run
through their ordinary declaration-site semantics and are never automatically
promoted; only the executed property's own returned value is observed.

The callback form applies the same active lease and root ownership while
leaving value access to the semantic host. It performs no automatic storage
read or write itself. Hosts use it with an explicit access mode such as
`fresh(property, args...)` or `maybeprogress!(progress, property, args...)`
when one operation must recompute without changing the property's declaration
or its ordinary memoized value. The callback's return value is passed through,
and its lease is released even if the callback throws.
"""
function execute_materialization(f::F, context::NamedTuple, root) where {F}
    _with_materialization_owner(context, root) do _
        f()
    end
end

execute_materialization(context::NamedTuple, root, target, name::Symbol,
        args...; kwargs...) =
    _execute_materialization(context, root, target, name, args; kwargs...)

execute_materialization(context::NamedTuple, object, name::Symbol,
        args...; kwargs...) =
    _execute_materialization(context, object, object, name, args; kwargs...)

# A Symbol cannot own a DynamicObjects property. When both positions are
# Symbols, they name the root's property and its first index, respectively.
execute_materialization(context::NamedTuple, object, name::Symbol,
        index::Symbol, args...; kwargs...) =
    _execute_materialization(context, object, object, name, (index, args...); kwargs...)

function _execute_materialization(context, root, target, name, args;
        fetch=Base.fetch, kwargs...)
    descriptor = property_descriptor(typeof(target), name)
    descriptor === nothing && error(
        "$(typeof(target)) has no DynamicObjects property `$name`")
    call = _property_call(args, (; kwargs...))
    args, property_kwargs = call.args, call.kwargs
    _with_materialization_owner(context, root) do owner
        automatic = _load_automatic_materialization!(
            owner, target, name, descriptor, args, property_kwargs)
        if automatic !== nothing
            value = _execute_materialization_target(target, name, descriptor, call, fetch)
            automatic.tier === :serialized &&
                _clear_automatic_materialization_cache!(
                    target, name, descriptor, args, property_kwargs)
            return value
        end
        timed = _timed_materialization_target(target, name, descriptor, call, fetch)
        _persist_automatic_materialization!(owner, root, target, name,
            descriptor, args, property_kwargs, timed.value,
            timed.elapsed_seconds)
    end
end

"""
    release_materialization!(context, root; reason=:released)

Mark a retained semantic root as released by its provider. Cleanup is deferred
until active executions finish and the root's shared cache becomes unreachable.
An unknown or mismatched owner is reported as `:unowned` and nothing is deleted.
"""
function release_materialization!(context::NamedTuple, root;
        reason::Symbol=:released)
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        owner, _ = _materialization_owner_locked(root, context; create=false)
        owner === nothing && return (;
            state=:unowned, released=false, reason, owner=nothing)
        owner.released = true
        owner.release_reason = reason
        owner.last_access = time()
        _materialization_gc_locked!()
        (;
            state=owner.active == 0 ? :deferred : :executing,
            released=true,
            reason,
            owner=owner.id,
        )
    end
end

"""
    materialization_ownership(context, root)

Inspect framework storage ownership without computing a property. Returns
`:unowned`, `:active`, or `:released`, including lease/reachability and the
derived cache identity/version used for fail-closed cleanup.
"""
function materialization_ownership(context::NamedTuple, root)
    lock(_MATERIALIZATION_OWNERS_LOCK) do
        _materialization_gc_locked!()
        owner, normalized = _materialization_owner_locked(
            root, context; create=false)
        owner === nothing && return (;
            state=:unowned,
            scope=normalized.scope,
            key_digest=normalized.key_digest,
        )
        (;
            state=owner.released ? :released : :active,
            owner=owner.id,
            scope=owner.scope,
            key_digest=owner.key_digest,
            identity=owner.identity,
            version=owner.version,
            retention=owner.retention,
            active=owner.active,
            reachable=owner.handle.value !== nothing,
            owned_paths=sort!(collect(keys(owner.owned_paths))),
            unowned_paths=sort!(collect(owner.unowned_paths)),
            release_reason=owner.release_reason,
        )
    end
end

# --- tracked file values and in-place invalidation -----------------------------
#
# A file-backed input needs no marker at its declaration site. It is an ordinary
# property whose VALUE is a `TrackedFile` or a `TrackedDirectory`; each owns its
# lock, its version and its observers, and reading it polls the filesystem, so a
# change made by another process is observed without a watcher. `sync!` turns an
# observed change into cache invalidation for exactly the properties that read the
# changed value — transitively, through nested objects and indexed entries.
#
# Version-and-sync rather than a push from the write site: a file another process
# rewrote has no write site in this one, and a tracked value cannot know which
# objects hold it. Comparing one number per tracked value at a request boundary
# leaves the property read path untouched.
#
# This is in-place invalidation. `remake`/`remount` build a NEW object and carry
# over the entries a change provably cannot affect; `sync!` keeps the object and
# drops the entries a tracked value provably CAN affect, using the same
# `dependson` graph inverted.

mutable struct _TrackedState
    lock::ReentrantLock
    version::UInt64
    # The version at the value's first observation, 0 until then. Every reader saw
    # at least this version, so it is the baseline `sync!` compares against for a
    # holder it has not stamped yet: a change landing between a dependent's compute
    # and the holder's first sync is a change, never "nothing to compare against".
    observed::UInt64
    observers::Vector{Any}
end

# Set when the first tracked value is constructed, or when an invalidation
# (`clear_cache!`, `clear_mem_caches!`) first moves an object's version
# (`_version_moved!`). Until then no `sync!` can observe anything (object
# versions move only through those drops), so it returns at once and an
# application that uses none of them pays nothing.
const _TRACKED_IN_USE = Threads.Atomic{Bool}(false)

function _TrackedState()
    _TRACKED_IN_USE[] = true
    _TrackedState(ReentrantLock(), UInt64(1), UInt64(0), Any[])
end

# Bump under the lock, notify outside it: an observer that reads the value it was
# notified about must not deadlock against the writer, and a throwing observer
# must not undo a change that already happened.
function _bump!(state::_TrackedState)
    version, observers = lock(state.lock) do
        state.version += UInt64(1)
        state.version, copy(state.observers)
    end
    _notify_observers(observers)
    version
end

function _notify_observers(observers)
    for observer in observers
        try
            observer()
        catch err
            @error "tracked-value observer threw; the change it was told about already happened" exception=(err, catch_backtrace())
        end
    end
    nothing
end

_note_observed!(state::_TrackedState) = lock(state.lock) do
    state.observed == 0 && (state.observed = state.version)
    nothing
end

include("tracked_collections.jl")

"""
    TrackedFile(path; read=Base.read, version=:mtime)

One file, observed rather than re-read.

`read(file)` returns `read(path)`'s result, memoized until the file changes. Pass
`read=JSON.parsefile` (any `path -> value`) to track parsed content instead of
bytes. `version` selects the change probe, run on every access:

- `:mtime` — one `stat`; the stamp is the file's mtime, ctime, size and inode, so
  an in-place rewrite and an atomic replace (a new inode) both register;
- `:hash` — the hash of the file's bytes (reads the file; exact);
- `:git` — the file's git blob id, falling back to `:hash` without git.

A missing file is not an error: it stamps as absent, has a stable version, and
starts producing changes when it appears. `read` on a missing file throws, as
`Base.read` would.

There is no watcher: the probe runs when someone reads the file or asks for its
[`tracked_version`](@ref) — [`sync!`](@ref) does, once per call.
"""
mutable struct TrackedFile
    state::_TrackedState
    path::String
    reader::Any
    probe::Symbol
    stamp::String
    value::Any
    has_value::Bool
end
function TrackedFile(path::AbstractString; read=Base.read, version::Symbol=:mtime)
    _check_tracked_probe(version, "TrackedFile")
    TrackedFile(_TrackedState(), String(path), read, version, "", nothing, false)
end

"""
    TrackedDirectory(path; match=Returns(true), key=path -> Symbol(basename(path)),
                     read=identity, version=:mtime)

The entries of one directory, as an `AbstractDict` that observes membership and
content as ONE version: an entry appearing, disappearing or changing all move
[`tracked_version`](@ref) the same way, so a listing never disagrees with the
contents.

`match` filters absolute entry paths (`isdir` selects subdirectories), `key`
names each entry, and `read` turns a path into the value — the default
`identity` yields the path. Values are memoized per entry and dropped only for
entries that changed; a value that is itself a `@dynamicstruct` object (e.g.
`read = path -> Run(; path)`) is reached by [`sync!`](@ref), so tracked files
inside it are observed too.

Each matched entry is probed like a [`TrackedFile`](@ref). A subdirectory's
`:mtime` stamp moves when an entry inside it is added, removed or renamed (an
atomic write-and-rename included), not when a nested file is rewritten in place:
track a nested file you rewrite in place with its own `TrackedFile`. A missing
directory is empty, not an error. Keys iterate in sorted path order.
"""
mutable struct TrackedDirectory <: AbstractDict{Any,Any}
    state::_TrackedState
    path::String
    match::Any
    key::Any
    reader::Any
    probe::Symbol
    stamps::Dict{String,String}
    order::Vector{Any}
    paths::Dict{Any,String}
    values::Dict{Any,Any}
end
function TrackedDirectory(path::AbstractString;
        match=Returns(true), key=path -> Symbol(basename(path)),
        read=identity, version::Symbol=:mtime)
    _check_tracked_probe(version, "TrackedDirectory")
    TrackedDirectory(_TrackedState(), String(path), match, key, read, version,
        Dict{String,String}(), Any[], Dict{Any,String}(), Dict{Any,Any}())
end

const TrackedValue = Union{TrackedFile,TrackedDirectory,TrackedDict}

_check_tracked_probe(version::Symbol, what) = version in (:mtime, :hash, :git) ||
    throw(ArgumentError("$what: unknown version probe `$(repr(version))` — use :mtime, :hash or :git."))

# What a probe stamps. A directory (a TrackedDirectory entry selected by `isdir`)
# is stamped by its metadata whatever the probe: there are no bytes to hash.
function _tracked_stamp(path::AbstractString, probe::Symbol)
    info = stat(path)
    ispath(info) || return ""
    if probe === :mtime || isdir(info)
        string(info.mtime, ':', info.ctime, ':', info.size, ':', info.inode)
    else
        file_version(path; by=probe)
    end
end

_tracked_state(t::TrackedValue) = t.state

function _poll!(f::TrackedFile)
    stamp = _tracked_stamp(f.path, f.probe)
    changed = lock(f.state.lock) do
        stamp == f.stamp && return false
        f.stamp = stamp
        f.value = nothing
        f.has_value = false
        true
    end
    changed && _bump!(f.state)
    _note_observed!(f.state)
    nothing
end

function _poll!(d::TrackedDirectory)
    entries = isdir(d.path) ? sort!(readdir(d.path; join=true)) : String[]
    matched = filter(d.match, entries)
    stamps = Dict{String,String}(path => _tracked_stamp(path, d.probe) for path in matched)
    changed = lock(d.state.lock) do
        stamps == d.stamps && return false
        # Keep the memoized value of every entry that did not change; drop the
        # ones that did and the ones that are gone.
        for (key, path) in d.paths
            get(stamps, path, nothing) == get(d.stamps, path, nothing) || delete!(d.values, key)
        end
        d.stamps = stamps
        d.order = Any[d.key(path) for path in matched]
        d.paths = Dict{Any,String}(d.key(path) => path for path in matched)
        keep = Set{Any}(d.order)
        for key in collect(keys(d.values))
            key in keep || delete!(d.values, key)
        end
        true
    end
    changed && _bump!(d.state)
    _note_observed!(d.state)
    nothing
end

"""
    tracked_version(x) -> Union{UInt64,Nothing}

Observable version of a [`TrackedFile`](@ref), [`TrackedDirectory`](@ref) or
[`TrackedDict`](@ref), or `nothing` for a value that is not tracked. File-backed
values poll the filesystem first; a dictionary reports its mutation version.

Monotone: any observed change produces a strictly greater number. Equal versions
mean "nothing this value can see has changed"; the number is not comparable
across values.
"""
tracked_version(::Any) = nothing
tracked_version(t::TrackedValue) = (_poll!(t); lock(t.state.lock) do; t.state.version; end)

"""
    tracked_path(tracked) -> String

The path a [`TrackedFile`](@ref) or [`TrackedDirectory`](@ref) observes. A
different path is a different tracked value, not a mutation of this one.
"""
tracked_path(t::Union{TrackedFile,TrackedDirectory}) = t.path

"""
    on_change!(f, tracked) -> f

Register a zero-argument `f` to run after `tracked` changes — when a file poll
observes a change, a [`TrackedDict`](@ref) mutates, or on [`notify_change!`](@ref).

Runs outside the value's lock, so `f` may read the value. A throwing `f` is
logged with its backtrace and skipped: the change already happened. Observers
are never removed; register them once, at wiring time. This is the push
counterpart to [`sync!`](@ref). File observers fire only when something polls
or explicitly notifies; dictionary mutations notify immediately.
"""
function on_change!(f, tracked)
    state = _tracked_state(tracked)
    lock(state.lock) do
        push!(state.observers, f)
    end
    f
end

"""
    notify_change!(tracked) -> UInt64

Bump `tracked`'s version and run its observers, returning the new version.

For a writer that knows it changed a file and does not want to rely on the
probe — a rewrite that preserves size within one mtime tick, for instance. The
next [`sync!`](@ref) drops everything derived from `tracked`, and a memoized
`read` is dropped too, so the next read re-reads the file.

For a [`TrackedDict`](@ref), use this after changing an ordinary mutable value
in place. It keeps all entries. Nested tracked values and dynamic objects are
already reached by `sync!` and do not need a manual notification.
"""
function notify_change!(t::TrackedValue)
    lock(t.state.lock) do
        _forget_contents!(t)
    end
    _bump!(t.state)
end
_forget_contents!(f::TrackedFile) = (f.value = nothing; f.has_value = false; nothing)
_forget_contents!(d::TrackedDirectory) = (empty!(d.values); nothing)

"""
    read(file::TrackedFile)

The file's content through its reader, memoized until the file changes. Polls
first, so a change since the last read is picked up here.
"""
function Base.read(f::TrackedFile)
    _poll!(f)
    lock(f.state.lock) do
        f.has_value && return f.value
        # Under the lock: two tasks must not both run the reader and disagree about
        # which result is the memoized one.
        f.value = f.reader(f.path)
        f.has_value = true
        f.value
    end
end
Base.stat(f::TrackedFile) = stat(f.path)
Base.isfile(f::TrackedFile) = isfile(f.path)
Base.ispath(f::TrackedFile) = ispath(f.path)
Base.show(io::IO, f::TrackedFile) =
    print(io, "TrackedFile(", repr(f.path), "; version=", repr(f.probe), ")")
Base.show(io::IO, ::MIME"text/plain", f::TrackedFile) = show(io, f)

Base.length(d::TrackedDirectory) = (_poll!(d); lock(d.state.lock) do; length(d.order); end)
Base.isempty(d::TrackedDirectory) = length(d) == 0
# `identity.` narrows the element type to what `key` produced (`Vector{Symbol}`).
Base.keys(d::TrackedDirectory) = (_poll!(d); lock(d.state.lock) do; identity.(d.order); end)
Base.haskey(d::TrackedDirectory, key) = (_poll!(d); lock(d.state.lock) do; haskey(d.paths, key); end)
Base.stat(d::TrackedDirectory) = stat(d.path)
Base.isdir(d::TrackedDirectory) = isdir(d.path)

function Base.getindex(d::TrackedDirectory, key)
    _poll!(d)
    lock(d.state.lock) do
        haskey(d.values, key) && return d.values[key]
        haskey(d.paths, key) || throw(KeyError(key))
        d.values[key] = d.reader(d.paths[key])
    end
end
Base.get(d::TrackedDirectory, key, default) = haskey(d, key) ? d[key] : default
Base.values(d::TrackedDirectory) = [d[key] for key in keys(d)]

"""
    tracked_paths(dir::TrackedDirectory) -> Dict

Each key's path, for a consumer that needs the entry rather than its value.
"""
tracked_paths(d::TrackedDirectory) = (_poll!(d); lock(d.state.lock) do; copy(d.paths); end)

# Sorted-key snapshot, then a read per key: an entry appearing mid-sweep does not
# change what this sweep yields.
function Base.iterate(d::TrackedDirectory)
    snapshot = keys(d)
    isempty(snapshot) && return nothing
    (snapshot[1] => d[snapshot[1]]), (snapshot, 2)
end
function Base.iterate(d::TrackedDirectory, state::Tuple{Vector,Int})
    snapshot, i = state
    i > length(snapshot) && return nothing
    (snapshot[i] => d[snapshot[i]]), (snapshot, i + 1)
end

Base.show(io::IO, d::TrackedDirectory) =
    print(io, "TrackedDirectory(", repr(d.path), "; version=", repr(d.probe), ")")
Base.show(io::IO, ::MIME"text/plain", d::TrackedDirectory) = show(io, d)

include("invalidation.jl")

# --- Walking and pruning in-memory caches --------------------------------------------------
#
# `mem_cache_entries` lists what a graph of objects holds in memory; `prune_mem_caches!` evicts
# the derived entries a caller does not want kept. Eviction is not invalidation: an evicted
# value is still correct, so nothing derived from it is dropped, no disk entry is touched and
# `object_version` does not move. The next read recomputes it, or reloads an explicit
# `@cached`/`@mmap` entry from disk.

"""
    DynamicObjects.MemCacheEntry

The element type of [`mem_cache_entries`](@ref): a `NamedTuple`
`(; object, property, key, value, path, role)`.
"""
const MemCacheEntry = NamedTuple{(:object, :property, :key, :value, :path, :role),
                                 Tuple{Any,Symbol,Any,Any,Tuple,Symbol}}

# Where a listed entry is stored: the dictionaries `lock` guards (a `ThreadsafeDict`'s own,
# or a remount view's overlay) and the key the entry is stored under there.
struct _MemSlot
    lock::ReentrantLock
    cache::AbstractDict
    computing::AbstractDict
    status::AbstractDict
    key::Any
end

# The walk: objects still to visit (each queued once, with its path), the entries of the one
# being listed, and every property cache and subcache already queued or listed.
mutable struct _MemWalk
    const queue::Vector{Tuple{Any,Tuple}}
    head::Int
    const entries::Vector{Tuple{MemCacheEntry,_MemSlot}}
    next::Int
    const seen::Base.IdSet{Any}
    objects::Int
end

function _mem_walk(root, caller::Symbol)
    _is_dynamic_object(root) ||
        throw(ArgumentError("$caller: $(typeof(root)) is not a @dynamicstruct object"))
    walk = _MemWalk(Tuple{Any,Tuple}[], 1, Tuple{MemCacheEntry,_MemSlot}[], 1, Base.IdSet{Any}(), 0)
    _enqueue!(walk, root, ())
    walk
end

function _enqueue!(walk::_MemWalk, o, path::Tuple)
    pc = getfield(o, :cache)
    pc in walk.seen && return nothing
    push!(walk.seen, pc)
    push!(walk.queue, (o, path))
    nothing
end

# The next `(entry, slot)`, listing the next queued object when the current one is done.
function _next_entry!(walk::_MemWalk)
    while walk.next > length(walk.entries)
        walk.head > length(walk.queue) && return nothing
        o, path = walk.queue[walk.head]
        walk.queue[walk.head] = (nothing, ())
        walk.head += 1
        empty!(walk.entries)
        walk.next = 1
        _visit!(walk, o, path)
    end
    item = walk.entries[walk.next]
    walk.next += 1
    item
end

function _visit!(walk::_MemWalk, o, path::Tuple)
    walk.objects += 1
    pc = getfield(o, :cache)
    c = pc.cache
    T = typeof(o)
    roles = (; inputs=keys(pc.seed), state=_state_names(T), versions=_computed_version_names(T))
    if c isa MountedThreadsafeDict
        # A view serves its retained object's entries, except the ones it holds itself.
        _enqueue!(walk, c.source, path)
        _visit_store!(walk, o, path, (c.lock, c.cache.overlay, c.computing.overlay, c.status.overlay), roles)
    elseif c isa ThreadsafeDict
        _visit_store!(walk, o, path, (c.lock, c.cache, c.computing, c.status), roles)
        # The opaque work this object's remount views share is held here.
        for ns in _remount_namespaces(c)
            shared = ns.cache
            _visit_store!(walk, o, path, (shared.lock, shared.cache, shared.computing, shared.status), roles)
            for (name, sub) in lock(() -> collect(ns.subcaches), ns.lock)
                _visit_subcache!(walk, o, path, name, sub, _indexed_role(roles, name))
            end
        end
    else
        throw(ArgumentError("mem_cache_entries: $T uses unsupported cache $(typeof(c))"))
    end
    nothing
end

# A computation in flight is not an entry: its key is skipped until it settles.
function _visit_store!(walk::_MemWalk, o, path::Tuple, (lk, cache, computing, status), roles)
    settled = lock(lk) do
        Pair{Any,Any}[name => value for (name, value) in cache if !haskey(computing, name)]
    end
    for (name, value) in settled
        if _own_wrapper(o, name, value)
            # The wrapper stays: holders share its subcache. Its entries are listed instead,
            # under the object that holds them.
            holder = _subcache_holder(o, name, value.cache)
            _visit_subcache!(walk, holder, path, name, value.cache, _indexed_role(roles, name))
        else
            entry = MemCacheEntry((o, name, nothing, value, path, _bare_role(roles, name)))
            _push_entry!(walk, entry, _MemSlot(lk, cache, computing, status, name))
        end
    end
    nothing
end

# Who holds the entries of `sub`, the subcache `o`'s own wrapper of `name` reads. A remount
# view's wrapper of a context-independent property reads its retained object's subcache
# (`subcache`), so the retained object holds those entries: one slot per key, which the
# object and every view read, and which the view's walk lists under the retained object as
# for its other shared work. Listed under each view instead, a census that walks each kept
# view counted one slot once per view (snag `worker-remount-v-0f760831`).
function _subcache_holder(o, name::Symbol, sub)
    c = getfield(o, :cache).cache
    c isa MountedThreadsafeDict || return o
    held = get(getfield(c.source, :cache).cache, name, nothing)
    held isa IndexableProperty && held.cache === sub ? c.source : o
end

function _visit_subcache!(walk::_MemWalk, o, path::Tuple, name::Symbol, sub, role::Symbol)
    # A view's opaque subcache: its shared half is the retained object's namespace subcache.
    sub isa _OpaqueSubcache && return _visit_subcache!(walk, o, path, name, sub.local_dict, role)
    sub isa ThreadsafeDict || throw(ArgumentError(
        "mem_cache_entries: indexed property `$name` of $(typeof(o)) uses unsupported subcache $(typeof(sub))"))
    sub in walk.seen && return nothing
    push!(walk.seen, sub)
    settled = lock(sub.lock) do
        Pair{Any,Any}[key => value for (key, value) in sub.cache if !haskey(sub.computing, key)]
    end
    for (key, value) in settled
        entry = MemCacheEntry((o, name, _plain_key(key), value, path, role))
        _push_entry!(walk, entry, _MemSlot(sub.lock, sub.cache, sub.computing, sub.status, key))
    end
    nothing
end

# Objects held by derived values and state are walked next; inputs (`__parent__` among them)
# and DO's own entries are not followed.
function _push_entry!(walk::_MemWalk, entry::MemCacheEntry, slot::_MemSlot)
    push!(walk.entries, (entry, slot))
    entry.role in (:derived, :state) || return nothing
    path = (entry.path..., (entry.property, entry.key))
    _foreach_held_object(held -> _enqueue!(walk, held, path), entry.value)
    nothing
end

function _bare_role(roles, name::Symbol)
    name in roles.inputs && return :input
    _indexed_role(roles, name)
end
function _indexed_role(roles, name::Symbol)
    name in roles.state && return :state
    (_is_dunder(name) || name in roles.versions) && return :internal
    :derived
end

# Reads the Symbol's bytes in place (no `String` allocation); a Symbol is never freed.
function _is_dunder(name::Symbol)
    n = sizeof(name)
    p = Base.unsafe_convert(Ptr{UInt8}, name)
    n > 4 && unsafe_load(p, 1) == UInt8('_') && unsafe_load(p, 2) == UInt8('_') &&
        unsafe_load(p, n - 1) == UInt8('_') && unsafe_load(p, n) == UInt8('_')
end

# The objects a cached value holds, by the rule `sync!` reaches nested objects with: the value
# itself, the memoized values of a `TrackedDirectory`, or either as an element of an array,
# tuple or dict (one level). A `TrackedFile`'s memoized read is data and is not followed.
function _foreach_held_object(f, value)
    if _is_dynamic_object(value) || value isa TrackedValue
        _foreach_held_element(f, value)
    else
        foreach(element -> _foreach_held_element(f, element), _container_elements(value))
    end
    nothing
end
_foreach_held_element(f, value) = (_is_dynamic_object(value) && f(value); nothing)
function _foreach_held_element(f, d::TrackedDirectory)
    memoized = lock(() -> collect(values(d.values)), d.state.lock)
    foreach(value -> _is_dynamic_object(value) && f(value), memoized)
    nothing
end
function _foreach_held_element(f, d::TrackedDict)
    foreach(value -> _is_dynamic_object(value) && f(value), values(d))
    nothing
end

# Evict `value` from its slot unless the slot moved on since it was listed: a computation
# started there, or it now holds a different value.
function _evict!(slot::_MemSlot, value)
    lock(slot.lock) do
        haskey(slot.computing, slot.key) && return false
        get(slot.cache, slot.key, _missing_sentinel) === value || return false
        delete!(slot.cache, slot.key)
        delete!(slot.status, slot.key)
        true
    end
end

"""
    mem_cache_entries(root)

Iterate the settled in-memory cache entries of `root` and of every `@dynamicstruct` object it
derived, without computing anything. Each element is a `DynamicObjects.MemCacheEntry`
`(; object, property, key, value, path, role)`:

- `object`: the object holding the entry, `property` its property name, `value` the
  memoized value;
- `key`: `nothing` for a bare property, `(args, kwargs)` for an indexed-property entry (as
  [`cached_entries`](@ref) reports it);
- `path`: how the walk reached `object` from `root`, one `(property, key)` step per entry that
  held the next object; `()` for `root`'s own entries;
- `role`, what the entry is to its object:
  - `:derived`: a memoized derivation, which [`prune_mem_caches!`](@ref) may evict;
  - `:input`: a constructor input (`__parent__` wiring, an inline child's index arguments, a
    constructor or [`remake`](@ref) override, a [`remount`](@ref) view's request context);
  - `:state`: an `@state` value;
  - `:internal`: DO's own `__…__` entries (progress root, hash, cache path, `@options`
    domains, …) and computed `@versioned` properties, from which the disk cache path derives.

An indexed property is listed entry by entry, never as its wrapper.

Which objects are walked: `root`, then every `@dynamicstruct` object held by a `:derived` or
`:state` entry, recursively. An entry holds an object directly, as a memoized
`TrackedDirectory` value, or as an element of an array, tuple or dict (one level; deep data
is never walked). Constructor inputs and fixed fields are not followed, so neither
`__parent__` back-references nor objects an object was merely given are walked. Each object
is listed once, so aliases and cycles terminate. `root`'s own entries come first, then
breadth-first.

A [`remount`](@ref) view lists the entries it holds itself (its request context and what
reads it) and walks its retained object, which lists the work its views share: the shared
properties, the entries of every shared indexed property, also one a view has read, and the
opaque work. Each shared entry is one slot, listed under the retained object however many
views read it.

The walk is lazy: each object's entries are read under that object's cache lock when the walk
reaches it, so `first`, `Iterators.take` or a `break` stop it early. A computation in flight
is not an entry.
"""
function mem_cache_entries(root)
    _is_dynamic_object(root) ||
        throw(ArgumentError("mem_cache_entries: $(typeof(root)) is not a @dynamicstruct object"))
    MemCacheEntries(root)
end

# The lazy iterator `mem_cache_entries` returns; each `iterate` from the start walks afresh.
struct MemCacheEntries
    root::Any
end
Base.IteratorSize(::Type{MemCacheEntries}) = Base.SizeUnknown()
Base.eltype(::Type{MemCacheEntries}) = MemCacheEntry
function Base.iterate(entries::MemCacheEntries, walk::_MemWalk=_mem_walk(entries.root, :mem_cache_entries))
    item = _next_entry!(walk)
    item === nothing ? nothing : (first(item), walk)
end
Base.show(io::IO, entries::MemCacheEntries) =
    print(io, "mem_cache_entries(::", typeof(entries.root), ")")

"""
    prune_mem_caches!(keep, root) -> (objects, kept, evicted)

Walk already materialized memory entries and evict derived entries for which
`keep(entry)` is false. The entry record is the same as in
[`mem_cache_entries`](@ref). Inputs, state, progress roots and in-flight work are
kept. The traversal computes nothing and does not force disk or lazy loads.

Eviction leaves disk files and dependency versions unchanged: this is memory
reclamation, not semantic invalidation. Values may still be referenced elsewhere,
so eviction does not guarantee an immediate reduction in process memory.
Removing an indexed value leaves its wrapper attached. Use
[`@clear_cache!`](@ref) when dependents must also be invalidated.
"""
function prune_mem_caches!(keep, root)
    walk = _mem_walk(root, :prune_mem_caches!)
    kept = evicted = 0
    while (item = _next_entry!(walk)) !== nothing
        entry, slot = item
        entry.role === :derived || continue
        if keep(entry)
            kept += 1
        elseif _evict!(slot, entry.value)
            evicted += 1
        end
    end
    (; objects=walk.objects, kept, evicted)
end

export print_structure, structure
export tree_children_map, lint_index, lookup_type, callers_by_name, property_source_info, property_signature, property_doc, LintMessage
export metafirst, metaall
export static_domain, property_descriptor, property_descriptors, type_descriptor,
    option_declarations, has_option_declaration, property_options,
    option_domain, option_records
export declaration_metadata, declaration_graph, declaration_selection, declaration_node_id,
    declaration_observations
export materialization_observation, materialization_state
export with_compute_trace, ComputeTrace, compute_trace_rows
export execute_materialization, release_materialization!, materialization_ownership, materialization_gc!
export TrackedFile, TrackedDirectory, TrackedDict, tracked_version, tracked_path, tracked_paths,
    on_change!, notify_change!, sync!, object_version, dependents

include("compute_scope.jl")
include("workers.jl")
include("worker_early.jl")
export with_compute_scope, compute_targets, prune_worker_mem_caches!

include("precompile_indexed.jl")
include("precompile.jl")

end
