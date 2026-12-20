module DataFramesArrowExt

using DynamicObjects, Arrow, DataFrames
import Mmap
@static if pkgversion(Arrow) >= v"3"
    using MappedArrays: ReadonlyMappedArray
    using Arrow.DataStrings: DataString
    using Arrow.Dates: DateTime, Millisecond, Period, TimeType
    using Arrow.Durations: Timestamp
end

# Arrow-backed `@mmap` for a `DataFrame` property. Slots under the existing
# `:mmap` disk-format token by value-type dispatch — no new marker, no macro
# change. A property declared `@mmap tbl::DataFrame = …` emits
# `_disk_format = Val(:mmap)` + `_disk_eltype = DataFrame`, so the disk path
# dispatches `save(Val(:mmap), path, ::DataFrame)` on write and
# `load(Val(:mmap), path, ::Type{DataFrame})` on read. Both win unambiguously
# over the core `::AbstractArray` / `::Type{<:AbstractArray}` / `::Any` methods
# (DataFrame and AbstractArray are disjoint).
#
# The loaded columns are read-only views of the memory-mapped file (assigning
# into one is an error) — the same contract as the array `@mmap` path. Their
# data lives in the OS page cache, not the GC heap.
#
# This method is also what makes a `DataFrame` eligible for governed automatic
# mmap: DO checks for a type's own `save` method. A `SubDataFrame` has none (and
# would reload as a `DataFrame`), so it serializes, keeping its type.
DynamicObjects.save(::Val{:mmap}, path::AbstractString, df::DataFrame) =
    _write_frame(path, df)

# A frame must come back from the cache with the element types it was saved with:
# callers dispatch on them, `canonical_hash` covers them, and automatic storage
# promises not to change a value's type.
#
# Arrow 2 and Arrow 3 misread some of each other's columns, without an error. So a
# file written through Arrow 3 is marked, and what the other version could misread
# is recomputed.
const _ARROW3_MARK = "DynamicObjects" => "Arrow 3"
function _arrow3_wrote(table)
    metadata = Arrow.getmetadata(table)
    metadata !== nothing && get(metadata, first(_ARROW3_MARK), "") == last(_ARROW3_MARK)
end

# Windows cannot unlink a mapped cache file. Only release a rejected read,
# before any column has escaped. From Julia 1.11 Mmap attaches its finalizer
# to the backing Memory instead of the vector.
function _unmap(bytes::Vector{UInt8})
    @static if VERSION >= v"1.11"
        finalize(bytes.ref.mem)
    else
        finalize(bytes)
    end
end

@static if pkgversion(Arrow) < v"3"

# Arrow 2 restores the saved element types itself.
_write_frame(path, df) = Arrow.write(path, df)
function _read_frame(path, bytes)
    table = Arrow.Table(bytes)
    if _arrow3_wrote(table)
        _unmap(bytes)
        error("@mmap DataFrame: $path was written through Arrow 3, which stores e.g. UUID and Day columns in a way Arrow $(pkgversion(Arrow)) misreads; throwing so DynamicObjects recomputes.")
    end
    DataFrame(table; copycols=false)
end

else

# One batch holds every row, so each loaded column is one contiguous view. By
# default Arrow splits a longer frame and reads its columns back in chunks.
_write_arrow(path, df) =
    Arrow.write(path, df; batchsize=max(nrow(df), 1), metadata=[_ARROW3_MARK])

# Arrow 3 checks every string (including nested and pooled values) as it writes.
# It exposes this failure as an ArgumentError with a column and optional row.
# Recognize only that diagnostic, without scanning valid strings a second time.
_invalid_utf8(err) = err isa ArgumentError && startswith(err.msg, "column ") &&
    occursin(" holds a string that is not valid UTF-8", err.msg)

function _write_frame(path, df)
    try
        bad = [n for n in names(df) if !_restores(df[!, n], n)]
        isempty(bad) || error("@mmap DataFrame: Arrow $(pkgversion(Arrow)) cannot restore column $(join(bad, ", ")): it loses tuples, records and Dicts that hold a type it labels, such as Symbol, UUID, Char or Day, and tuples that hold `missing`. Store this property with `@cached` instead.")
        _write_arrow(path, df)
    catch err
        _invalid_utf8(err) || rethrow()
        throw(ArgumentError("@mmap DataFrame: $(err.msg). Store this property with `@cached` instead."))
    end
end

# Arrow 3 reads a tuple, record or `Dict` back as a plain list when a value inside it
# carries a type label, and a tuple also when it can hold `missing`. In a file that
# Arrow 2 wrote, dates and times carry a label too, and the list does not say what
# it was; so a nested column of such a file is recomputed.
const _NESTED = Union{AbstractVector,AbstractDict,NamedTuple,Tuple}
_is_nested(T) = any(Base.uniontypes(nonmissingtype(T))) do t
    t !== Union{} && (t <: _NESTED || isabstracttype(t))
end

# Whether `c` will be read back with the same nesting, found by writing one row, or
# every row if the element type is abstract and says nothing about the values.
const _FLAT = Union{Missing,Number,AbstractString,AbstractChar,Symbol,TimeType,Period}
function _restores(c, name="rows")
    S = eltype(c)
    S <: _FLAT && return true
    rows = first(c, 1)
    if isabstracttype(nonmissingtype(S))
        rows = c
        S = mapreduce(typeof, (a, b) -> Union{a,b}, c; init=Union{})
    end
    io = IOBuffer()
    Arrow.write(io, DataFrame(name => rows; copycols=false))
    _same_nesting(S, eltype(Arrow.Table(take!(io))[1]))
end
function _same_nesting(S, R)
    S, R = nonmissingtype(S), nonmissingtype(R)
    (S === Union{} || R === Union{}) && return true
    S isa Union && return !_is_nested(S) && !_is_nested(R)
    for K in (AbstractVector, AbstractDict, NamedTuple, Tuple)
        S <: K && return R <: K && all(splat(_same_nesting), zip(_inner(S), _inner(R)))
    end
    !(R <: Vector || isabstracttype(R))   # e.g. a struct, which comes back as a record
end
_inner(T) = T <: AbstractVector ? (eltype(T),) : T <: AbstractDict ? (keytype(T), valtype(T)) : fieldtypes(T)

# Automatic storage serializes a frame that Arrow cannot restore or write.
DynamicObjects._automatic_mmap_eligible(df::DataFrame) =
    try all(_restores, eachcol(df)) catch; false end

# Eligibility already checked nesting. A later row can still fail Arrow's
# UTF-8 check. Let the atomic write discard its temporary file before retrying.
function DynamicObjects._try_save_automatic_mmap(path, df::DataFrame)
    try
        DynamicObjects._atomic_write(tmp -> _write_arrow(tmp, df), path)
    catch err
        _invalid_utf8(err) || rethrow()
        false
    end
end

# Arrow 3 reads strings, timestamps and nested values as types of its own. Its
# conversions (`stringtype=String`, `select=[:at => DateTime]`) copy the whole
# column onto the heap, so convert each value as it is read instead. (Arrow 3
# itself keeps 16 bytes per string in memory; the text stays in the file.)
_saved_value(x) = x
_saved_value(x::DataString) = String(x)
_saved_value(x::Timestamp{Millisecond}) = DateTime(x)   # what a `DateTime` is written as
_saved_value(x::Arrow.ListValue) = _saved_column(x)
_saved_value(x::Tuple) = map(_saved_value, x)
_saved_value(x::T) where {T<:NamedTuple} = _saved_type(T)(map(_saved_value, Tuple(x)))
_saved_value(x::T) where {T<:Arrow.MapValue} =
    _saved_type(T)(_owned_value(k) => _owned_value(v) for (k, v) in x)
# A `Dict` is rebuilt in memory, and so are the lists in it.
_owned_value(x) = _saved_value(x)
_owned_value(x::Arrow.ListValue{T}) where {T} = _owned_type(T)[_owned_value(y) for y in x]

# The types those functions return. Spelled out, because inference gives up on a
# record in a record. Foldable, so that reading a value needs no type computation.
Base.@assume_effects :foldable _saved_type(T) =
    T isa Union ? Union{_saved_type(T.a),_saved_type(T.b)} :
    T === Union{} ? T :
    T === DataString ? String :
    T === Timestamp{Millisecond} ? DateTime :
    T <: Arrow.ListValue ? _list_type(T, _saved_type(eltype(T))) :
    T <: Arrow.MapValue ? Dict{_owned_type(keytype(T)),_owned_type(valtype(T))} :
    T <: NamedTuple ? NamedTuple{fieldnames(T),_saved_type(Tuple{fieldtypes(T)...})} :
    T <: Tuple ? Tuple{map(_saved_type, fieldtypes(T))...} : T
Base.@assume_effects :foldable _owned_type(T) =
    T isa Union ? Union{_owned_type(T.a),_owned_type(T.b)} :
    T !== Union{} && T <: Arrow.ListValue ? Vector{_owned_type(eltype(T))} : _saved_type(T)
_list_type(L, S) = S === eltype(L) ? L : _mapped_type(L, S)
_mapped_type(L, S) = ReadonlyMappedArray{S,1,L,_Saved{S}}

struct _Saved{T} <: Function end
(::_Saved{T})(x) where {T} = _saved_value(x)::T

function _saved_column(c::AbstractVector)
    S = _saved_type(eltype(c))
    S === eltype(c) ? c : _mapped_type(typeof(c), S)(_Saved{S}(), c)
end

# Arrow 3 normally unmaps a file on a parse error. With a caller-owned
# buffer it leaves that step to us (e.g. for a damaged footer).
function _arrow3_table(bytes; kwargs...)
    try
        Arrow.Table(bytes; kwargs...)
    catch
        _unmap(bytes)
        rethrow()
    end
end

function _read_frame(path, bytes)
    table = _arrow3_table(bytes)
    columns = AbstractVector[table[i] for i in 1:length(names(table))]
    bad = _arrow3_wrote(table) ? [] : [n for (n, c) in zip(names(table), columns) if _is_nested(eltype(c))]
    if !isempty(bad)
        _unmap(bytes)
        error("@mmap DataFrame: $path was written through Arrow 2, and Arrow $(pkgversion(Arrow)) can misread its nested column $(join(bad, ", ")); throwing so DynamicObjects recomputes.")
    end
    # For a pooled column `stringtype=String` converts only the distinct values, and
    # the column keeps the pool that grouping uses, which a converting view would hide.
    pooled = findall(c -> c isa Arrow.DictEncoded, columns)
    if !isempty(pooled)
        strings = _arrow3_table(bytes; stringtype=String, select=pooled)
        for (k, i) in enumerate(pooled)
            columns[i] = strings[k]
        end
    end
    DataFrame(map!(_saved_column, columns, columns), names(table); copycols=false)
end

end # Arrow version

# Checked before parsing: a wrong or truncated cache file (a stale Serialization
# `.sjl` left at the same path, a disk that filled mid-write) must throw, so that
# DO deletes it and recomputes.
const _ARROW_MAGIC = (0x41, 0x52, 0x52, 0x4f, 0x57, 0x31)  # b"ARROW1"

# `@mmap df = …` with NO `::DataFrame` annotation: the disk path calls
# `load(Val(:mmap), path, nothing)`, which sniffs the file's leading magic and
# routes here instead of into DO's own `DOMM` array container. Registered from
# `__init__` because a top-level `push!` into DynamicObjects' registry would run
# at precompile time and not survive into the loading process.
__init__() = DynamicObjects.register_mmap_container!(collect(UInt8, _ARROW_MAGIC),
    path -> DynamicObjects.load(Val(:mmap), path, DataFrame))

function DynamicObjects.load(::Val{:mmap}, path::AbstractString, ::Type{DataFrame})
    bytes = open(path, "r") do io
        fsz = filesize(io)
        fsz >= 2 * length(_ARROW_MAGIC) ||
            error("@mmap DataFrame: $path is $fsz bytes — too short to be an Arrow file; throwing so DynamicObjects recomputes.")
        magic = ntuple(_ -> eof(io) ? 0x00 : read(io, UInt8), 6)
        magic == _ARROW_MAGIC ||
            error("@mmap DataFrame: $path is not an Arrow file (bad magic $magic, expected b\"ARROW1\") — likely a stale cache in a different format; throwing so DynamicObjects recomputes.")
        # An Arrow IPC file repeats the magic after its footer, so a truncated file
        # keeps the leading magic and loses the trailing one.
        seek(io, fsz - length(_ARROW_MAGIC))
        tail = ntuple(_ -> read(io, UInt8), 6)
        tail == _ARROW_MAGIC ||
            error("@mmap DataFrame: $path is truncated — missing the trailing b\"ARROW1\" magic (found $tail). A partial cache file (e.g. the disk filled mid-write); it will be deleted and recomputed.")
        # Both Arrow readers borrow the bytes. A successful frame keeps the
        # mapping alive through its columns, including any pooled columns.
        Mmap.mmap(io, Vector{UInt8}, fsz, 0; grow=false)
    end
    _read_frame(path, bytes)
end

# Content-canonical hash key for a bare `DataFrame` in `hash_fields`. Without
# this, the generic `_hash_replace(x) = x` fallthrough serializes the df
# whole — including its `colindex` Dict, table/col metadata, and any
# view/lazy column wrappers, all of which are process-varying structural
# state, not content. Reducing to names + densified columns strips that
# state while keeping logical content — the same collapse a `Matrix(df)`
# workaround relies on, but keeps column names and doesn't `Any`-promote
# heterogeneous columns. `collect` deliberately keeps `CategoricalValue`s
# as-is (no CategoricalArrays dep here) — they hash stably through
# Serialization. This is cross-process stability only; cross-version
# stability is out of scope.
DynamicObjects._hash_replace(df::AbstractDataFrame) =
    (string.(names(df)), [collect(c) for c in eachcol(df)])

end
