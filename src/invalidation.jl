# --- downstream invalidation ----------------------------------------------------

"""
    dependents(T::Type, name::Symbol) -> Vector{Symbol}

Every property of `T` whose value can change when `name`'s does, transitively —
the inverse of the `dependson` walk the macro runs on every property body. Exact
for source-visible sibling reads; a value reached some other way (a global, or
`__self__` handed to foreign code) is invisible to it, exactly as for
[`remake`](@ref)'s carry-over. Sorted; excludes `name` itself.
"""
dependents(T::Type, name::Symbol) = sort!(collect(_dependents_of(T, (name,))))

# Union over `names` of each one's transitive dependents. A name in `names` is
# included only when it depends on ANOTHER name in the set: a changed slot keeps
# its own value (the same container observed the change), but a slot derived from
# a different changed one is stale like any other dependent.
_dependents_of(T::Type, names) = _dependents_in(_dependency_map(T), names)

function _dependency_map(T::Type)
    dependencies = Dict{Symbol,Set{Symbol}}()
    for (name, info) in meta(T)
        deps = get(info, :dependson, nothing)
        deps === nothing || union!(get!(() -> Set{Symbol}(), dependencies, name), deps)
    end
    dependencies
end

# A targeted clear can invalidate a child between syncs. For a container, keep
# the exact generation changes the holder has already handled until the next
# comparison. A combined stamp alone cannot be advanced one element at a time.
struct _SyncStamp
    id::UInt
    version::Union{Nothing,UInt64}
    advances::Union{Nothing,Dict{UInt,Tuple{UInt64,UInt64}}}
end

# Per-object sync state, anchored on the retained cache's lock: a DO object is an
# immutable struct and cannot be weakly referenced, its cache lock can. A remount
# view resolves to its retained source, so the source and every view share one
# record — the shared cache is what holds the derived values.
mutable struct _SyncRecord
    # slot (`name`, or `(name, indexed key)`) => last observation and pending advances
    stamps::Dict{Any,_SyncStamp}
    generation::UInt64
end

const _SYNC_LOCK = ReentrantLock()
const _SYNC_RECORDS = WeakKeyDict{ReentrantLock,_SyncRecord}()

_sync_record(shared::ThreadsafeDict) = lock(_SYNC_LOCK) do
    get!(() -> _SyncRecord(Dict{Any,_SyncStamp}(), UInt64(1)), _SYNC_RECORDS, shared.lock)
end

function _stamp(record, slot, id)
    stamp = get(record.stamps, slot, nothing)
    stamp !== nothing && stamp.id == id ? stamp : _SyncStamp(id, nothing, nothing)
end

# An invalidation dropped values or failures of `record`'s object: its version moves, so a
# holder drops what it derived from the object on its next `sync!`, which from
# now on has a version to observe. Call under `_SYNC_LOCK`.
function _version_moved!(record::_SyncRecord)
    record.generation += UInt64(1)
    _TRACKED_IN_USE[] = true
    nothing
end

# `clear_mem_caches!(o)` dropped the derived values `dropped`: their sync stamps go
# with them, as `_drop_targets!` forgets a dropped slot's, and `o`'s version moves.
# After the clear, never before it: a holder synced in between would recompute from
# the values about to be dropped and stamp the moved version.
function _object_cleared!(o, dropped)
    lock(_SYNC_LOCK) do
        source, shared = _remount_source(o)
        record = _sync_record(shared)
        filter!(p -> !(_slot_name(first(p)) in dropped), record.stamps)
        _version_moved!(record)
        _drop_other_reads!(source, shared, dropped, (); stored=false, repath=false,
                           verb=:clear_mem_caches!, facts=IdDict{Type,Any}(), syncwalk=nothing)
    end
end

"""
    object_version(o) -> UInt64

Monotone count of the changes [`sync!`](@ref) has observed through `o` — a
tracked value it holds moving, or a nested object it holds changing — and of
the invalidations that dropped values or failures of `o` (`DynamicObjects.clear_cache!`,
[`clear_mem_caches!`](@ref)). The aggregate a holder watches: `sync!` stamps
each child's version per holder, so a child shared by several parents reports
its change to each, whenever each looks. A remount view reports its retained
object's number. Eviction ([`prune_mem_caches!`](@ref)) does not move it.
"""
function object_version(o)
    _is_dynamic_object(o) ||
        throw(ArgumentError("object_version: $(typeof(o)) is not a @dynamicstruct object"))
    _sync_record(last(_remount_source(o))).generation
end

"""
    sync!(o) -> Vector{Symbol}

Bring `o`'s cache up to date with the tracked values it holds, and return the
names of `o`'s properties dropped (sorted).

Every fixed field and every already-computed property of `o` — including each
settled entry of an indexed property — is examined:

- a [`TrackedFile`](@ref) / [`TrackedDirectory`](@ref) is polled and its
  [`tracked_version`](@ref) compared with the one seen last time;
- a [`TrackedDict`](@ref) reports membership and replacement changes, and its
  values are examined for nested dynamic objects and tracked values;
- a nested `@dynamicstruct` object (directly, as an indexed-property entry, as
  a `TrackedDirectory` value, or as an element of an array, tuple or dict) is
  synced in the same call, and its [`object_version`](@ref) compared the same way.

Where a version moved, the transitive [`dependents`](@ref) of that property are
dropped — memory, and the disk entry of a `@cached` / `@mmap` dependent — so the
next read recomputes them. The changed slot itself is kept: it is the same
container (or object) that observed the change. So is every input of `o`: a
property `o` was constructed with a keyword for (`T(root; mode = "kept")`, or
one [`remake`](@ref) kept) holds that value until `o` is rebuilt, even where its
declared default reads the changed value, a child or a computed `@versioned`
version; on a [`remount`](@ref) view, so is the context the view rebinds. The
properties declared to read such an input still drop with the other dependents.

The children `o` holds — inline `@struct` children, and any object constructed
with `__parent__ = o` held where `sync!` looks — drop what they read of a dropped
or changed property of `o`, and what they derived from it. A child reads a parent
property through a forwarded (bare) name, `__parent__.name`,
`__self__.__parent__.name` or `(; name) = __parent__`; a forwarded copy still
holding the very value `o` keeps stays. The child instance, its inputs and its
`@state` are kept, and `o` drops what it derived from a child that dropped
something in the same call. A dropped indexed property loses
all its entries. A file changing under one entry of `@struct run(id) = …` drops
only that child's own derived properties, plus whatever the parent derived from
`run`. A `@state` property is never dropped, even when a fixed field its
initializer read moved; what reads the state still drops when the state's own
value observes a change.

On an object with a computed `@versioned` property, dropping anything also drops
that property, what reads it (memory only) and the cache path, so the next read
re-derives the version and publishes recomputed values under it; its children's
cache paths, which extend it, move with it. A fixed
`@versioned` field is kept: move it with [`remake`](@ref).

A slot `sync!` has not stamped yet compares against the version its value had
when it was first read, so a change between a dependent's computation and the
first `sync!` is still a change.

Computes nothing: only values already in memory are examined, at the cost of one
probe per tracked file plus a walk of the cached entries. Each object is synced
once per call however many parents hold it; `__parent__` back-references are not
followed. Cycles settle in one call: each changed object's version advances at
most once, and an unchanged second call leaves both caches and versions alone.
When a parent changes, children held elsewhere also lose their cached reads
of those properties. A separate holder drops its own dependent results when
it next syncs. A live child view re-reads changed parent data even when a
different request synced the retained object. Its request inputs stay local.
On a [`remount`](@ref) view it syncs the retained object and then
drops the view's own copies of the dropped names, and its child views' copies
of what they read of them. `sync!` of a value that is not
a `@dynamicstruct` object returns `Symbol[]`: it holds no property cache.

Call it where a host decides what to serve. HTMXObjects' root provider calls it
on every request root. In-flight semantics follow [`invalidate!`](@ref): a
compute running when its entry is dropped stores nothing, and the next read
recomputes.
"""
function sync!(o)
    (_TRACKED_IN_USE[] && _is_dynamic_object(o)) || return Symbol[]
    _with_worker_invalidation(o) do address
        dropped = lock(_SYNC_LOCK) do
            _sync!(o)
        end
        isempty(dropped) || _forward_invalidation(address, :sync!)
        dropped
    end
end

const _SYNC_BACKREFS = (:__parent__, :__self__)

_settled_snapshot(c::AbstractThreadsafeDict) = lock(c.lock) do; collect(pairs(c.cache)); end

# One call observes the retained graph before dropping anything. Object-version
# nodes notify their readers through a work queue, so a back edge discovered
# before its object changes is not lost. Each node notifies once and each object
# advances once; final stamps are written only after propagation settles.
mutable struct _SyncNode
    source::Union{Nothing,_SyncRecord,Tuple{UInt64,UInt64}}
    children::Vector{_SyncNode}
    readers::Vector{_SyncNode}
    slots::Vector{Any}
    moved::Bool
    building::Bool
end
_SyncNode(source) = _SyncNode(source, _SyncNode[], _SyncNode[], Any[], false, false)

mutable struct _SyncVisit
    object::Any
    shared::ThreadsafeDict
    record::_SyncRecord
    changed::Set{Symbol}
    pending::Set{Symbol}
    dropped::Vector{Symbol}
    stale::Set{Symbol}
    bumped::Bool
    queued::Bool
end

struct _SyncSlot
    visit::_SyncVisit
    slot::Any
    name::Symbol
    id::UInt
    node::_SyncNode
end

struct _SyncWalk
    visits::IdDict{_SyncRecord,_SyncVisit}
    nodes::IdDict{Any,Any}
    slots::Vector{_SyncSlot}
    queue::Vector{_SyncVisit}
    views::IdDict{Any,_SyncVisit}
    facts::IdDict{Type,Any}
end
_SyncWalk() = _SyncWalk(IdDict{_SyncRecord,_SyncVisit}(), IdDict{Any,Any}(),
    _SyncSlot[], _SyncVisit[], IdDict{Any,_SyncVisit}(), IdDict{Type,Any}())

function _sync_changed!(walk, visit, name)
    name in visit.changed && return
    push!(visit.changed, name)
    push!(visit.pending, name)
    if !visit.queued
        visit.queued = true
        push!(walk.queue, visit)
    end
    nothing
end

function _sync_moved!(walk::_SyncWalk, visit::_SyncVisit)
    visit.bumped && return
    visit.bumped = true
    visit.record.generation += UInt64(1)
    node = get(walk.nodes, visit.record, nothing)
    node === nothing && return
    pending = _SyncNode[node]
    while !isempty(pending)
        observed = pop!(pending)
        observed.moved && continue
        observed.moved = true
        for slot in observed.slots
            _sync_changed!(walk, slot.visit, slot.name)
        end
        append!(pending, observed.readers)
    end
    nothing
end

function _sync_collect!(o, walk)
    source, shared = _remount_source(o)
    record = _sync_record(shared)
    visit = get(walk.visits, record, nothing)
    if visit === nothing
        visit = _SyncVisit(source, shared, record, Set{Symbol}(), Set{Symbol}(),
                           Symbol[], Set{Symbol}(), false, false)
        walk.visits[record] = visit # before following children: object cycle guard
        for field in fieldnames(typeof(source))
            (field === :cache || field in _SYNC_BACKREFS) && continue
            _sync_slot!(walk, visit, field, field, getfield(source, field))
        end
        for (name, value) in _settled_snapshot(shared)
            name in _SYNC_BACKREFS && continue
            if value isa IndexableProperty
                for (key, entry) in _settled_snapshot(value.cache)
                    _sync_slot!(walk, visit, (name, key), name, entry)
                end
            else
                _sync_slot!(walk, visit, name, name, value)
            end
        end
    end
    source === o || (walk.views[o] = visit)
    visit
end

function _sync_slot!(walk, visit, slot, name, value)
    node = _observe(value, walk)
    node === nothing && return
    observed = _SyncSlot(visit, slot, name, objectid(value), node)
    push!(node.slots, observed)
    push!(walk.slots, observed)
    nothing
end

function _sync!(o)
    walk = _SyncWalk()
    root = _sync_collect!(o, walk)
    versions = IdDict{_SyncNode,Tuple{UInt64,UInt64}}()
    for slot in walk.slots
        stamp = _stamp(slot.visit.record, slot.slot, slot.id)
        # A correction belongs to just this holder and slot. Other holders
        # compare against the real generations, as does the final stamp below.
        current, baseline = stamp.advances === nothing ? _sync_versions(slot.node, versions) :
            _sync_versions(slot.node, empty(versions), stamp.advances)
        reference = something(stamp.version, baseline)
        reference == current || _sync_changed!(walk, slot.visit, slot.name)
    end
    next = 1
    while next <= length(walk.queue)
        visit = walk.queue[next]
        next += 1
        visit.queued = false
        changed = visit.pending
        visit.pending = Set{Symbol}()
        isempty(changed) && continue
        _sync_moved!(walk, visit)
        facts = _type_facts(walk.facts, typeof(visit.object))
        targets = setdiff!(_dependents_in(facts.dependencies, changed), facts.state, visit.stale)
        dropped, stale = _drop_targets!(visit.object, visit.shared, visit.record, targets;
                                       moved=changed, facts=walk.facts, syncwalk=walk)
        append!(visit.dropped, dropped)
        union!(visit.stale, stale)
        isempty(dropped) || _trace_invalidation!(:sync!, visit.object, dropped)
    end
    # Evaluate the frozen observations with their objects' final generations.
    # No second filesystem poll, object walk, or whole-graph fixed-point pass.
    empty!(versions)
    for slot in walk.slots
        slot.name in slot.visit.stale && continue
        slot.visit.record.stamps[slot.slot] = _SyncStamp(slot.id, first(_sync_versions(slot.node, versions)), nothing)
    end
    local_dropped = Symbol[]
    for (view, visit) in walk.views
        dropped = _drop_view_copies!(view, visit.stale)
        isempty(dropped) || _trace_invalidation!(:sync!, view, dropped)
        _drop_view_child_reads!(view, union(visit.stale, visit.changed), :sync!)
        view === o && append!(local_dropped, dropped)
    end
    sort!(unique!(append!(copy(root.dropped), local_dropped)))
end

function _sync_versions(node::_SyncNode, memo, advances=nothing)
    get!(memo, node) do
        source = node.source
        if source isa _SyncRecord
            current = source.generation
            if advances !== nothing
                move = get(advances, objectid(source), nothing)
                move !== nothing && last(move) == current && (current = first(move))
            end
            return (current, UInt64(1))
        end
        current = baseline = UInt64(0)
        for child in node.children
            c, b = _sync_versions(child, memo, advances)
            current = UInt64(hash(c, UInt(current)))
            baseline = UInt64(hash(b, UInt(baseline)))
        end
        source === nothing && return (current, baseline)
        isempty(node.children) && return source
        (UInt64(hash(first(source), UInt(current))), UInt64(hash(last(source), UInt(baseline))))
    end
end

# Drop `targets` from a retained object (`_drop_property!`) and forget their sync
# stamps. The children it holds drop what they read of those names and of the
# `moved` ones — slots whose kept value observed a change — (`_drop_child_reads!`),
# and then this object drops what it derived from those children, until nothing
# more is stale. Dropping anything re-keys a computed `@versioned` version; a
# re-keyed object, or one whose parent's cache path moved (`repath`), drops its
# cache path after every disk drop, and so do the children whose path derives
# from it. `stored` also removes the disk entries that are not in memory, as
# `clear_cache!` does. The object's inputs (`PropertyCache.seed`: construction
# keywords, the overrides `remake` kept, `__parent__`) are never dropped, whichever
# of these steps names them: their declared bodies never ran, and
# `clear_mem_caches!` restores them. Returns `(dropped, stale)`: the names that
# held a value (in memory, or on disk with `stored`) or a failure, and every name now unset.
function _drop_targets!(o, shared::ThreadsafeDict, record::_SyncRecord, targets;
                        moved=(), stored::Bool=false, repath::Bool=false, verb::Symbol=:sync!, clearing=nothing,
                        facts=IdDict{Type,Any}(), syncwalk=nothing)
    T = typeof(o)
    f = _type_facts(facts, T)
    inputs = keys(getfield(o, :cache).seed)
    targets = setdiff(targets, inputs)
    dropped = Symbol[]
    stale = Set{Symbol}()
    reach = union(Set{Symbol}(moved), targets)
    rekeyed = false
    while !isempty(reach)
        stored && append!(dropped, (n for n in sort!(collect(targets)) if _drop_stored_entries!(o, shared, n)))
        filter!(p -> !(_slot_name(first(p)) in targets), record.stamps)
        disk = verb !== :clear_mem_caches!
        append!(dropped, (n for n in sort!(collect(targets)) if _drop_property!(o, shared, n; disk)))
        union!(stale, targets)
        # After the drops above: their disk entries live under the current cache path.
        rekey = rekeyed || isempty(stale) ? nothing : _version_rekey(T, stale, inputs)
        if rekey !== nothing
            filter!(p -> !(_slot_name(first(p)) in rekey), record.stamps)
            append!(dropped, (n for n in sort!(collect(rekey)) if _drop_property!(o, shared, n; disk=false)))
            union!(stale, rekey)
            union!(reach, rekey)
            rekeyed = true
        end
        holders = _drop_child_reads!(o, shared, record, reach; stored, verb, facts, syncwalk, clearing)
        targets = setdiff!(_dependents_in(f.dependencies, holders), f.state, inputs, stale)
        reach = copy(targets)
    end
    repath = repath && f.derives_path
    rekeyed && maybepop!(shared, :__version_tag__)
    (rekeyed || repath) && maybepop!(shared, :__cache_path__)
    (rekeyed || repath) && _drop_child_reads!(o, shared, record, (); stored, repath=true, verb, facts, syncwalk)
    (sort!(unique!(dropped)), stale)
end

# What the children `o` holds read of its properties named in `reach`. A child is
# a `@dynamicstruct` object constructed with `__parent__ = o` (an inline `@struct`
# child, an `@include`d struct, `File(; __parent__=__self__, path)`), held where
# `sync!` looks (`_held_children`). Each drops its reads and what it derived from
# them (`_drop_parent_reads!`), recursively, and its `object_version` moves when
# anything went. Returns the names of `o`'s slots holding a child that dropped
# something: what `o` derived from those slots is stale too.
function _drop_child_reads!(o, shared::ThreadsafeDict, record::_SyncRecord, reach;
                            stored::Bool, repath::Bool=false, verb::Symbol, facts, syncwalk=nothing, clearing=nothing)
    holders = Set{Symbol}()
    isempty(reach) && !repath && return holders
    moves = IdDict{Any,Any}()
    for (slot, name, value, child) in _held_children(o, shared)
        if syncwalk !== nothing && !haskey(syncwalk.visits, _sync_record(last(_remount_source(child))))
            # A tracked observer or concurrent compute may realize a child
            # after the initial snapshot. Include its holder before dropping
            # parent reads, so its final generation is stamped in this call.
            _sync_slot!(syncwalk, syncwalk.visits[record], slot, name, value)
            _sync_collect!(child, syncwalk)
        end
        from = get!(moves, child) do
            _drop_parent_reads!(child, o, shared, reach; stored, repath, verb, facts, syncwalk)
        end
        from === nothing && continue
        push!(holders, name)
        # A sync walk stamps the final versions itself after propagation.
        syncwalk === nothing && _advance_stamp!(record, slot, value, child, from)
    end
    _drop_other_reads!(o, shared, reach, keys(moves); stored, repath, verb, facts, syncwalk, clearing)
    holders
end

# Register once on a child's first memo computation, before it can read its
# parent. Registration and the snapshot use only the parent's lock. Never hold
# it across a child drop, or follow a parent back-reference in the sync walk.
function _register_parent_reader!(child)
    pc = getfield(child, :cache)
    parent = get(pc.seed, :__parent__, nothing)
    _is_dynamic_object(parent) || return
    c = pc.cache
    c isa MountedThreadsafeDict && c.probe !== nothing && return
    store = c isa MountedThreadsafeDict ? c.cache.overlay : c.cache
    (@atomic store.parent_reader) === nothing || return
    shared = last(_remount_source(parent))
    lock(shared.lock) do
        (@atomic store.parent_reader) === nothing || return
        readers = shared.cache.readers
        if readers === nothing
            readers = shared.cache.readers = WeakKeyDict{_ParentReader,Nothing}()
        end
        reader = _ParentReader(child)
        readers[reader] = nothing
        @atomic store.parent_reader = reader
    end
    nothing
end

# A child can outlive its parent's memo, belong to a different holder, or be
# local to another request. Invalidate only what it read of this parent. A
# separate holder sees the child's generation move when it next synchronizes.
function _drop_other_reads!(o, shared, reach, handled; stored, repath, verb, facts, syncwalk, clearing=nothing)
    children = lock(shared.lock) do
        readers = shared.cache.readers
        # WeakKeyDict has unknown iteration size. Its keys view advertises a
        # length that GC can shrink, leaving unassigned slots in the snapshot.
        readers === nothing ? () : Any[r.child for (r, _) in readers]
    end
    isempty(children) && return
    refreshed = Base.IdSet{Any}()
    for child in children
        child in handled && continue
        pc = getfield(child, :cache)
        parent = pc.seed.__parent__
        names = parent === o ? reach : setdiff(reach, keys(getfield(parent, :cache).seed))
        # A child can read a view-local expression of the changed data.
        # The initiating view reports its own drops through the usual path.
        if parent !== o && parent !== clearing && !(parent in refreshed) &&
                (syncwalk === nothing || !haskey(syncwalk.views, parent))
            push!(refreshed, parent)
            dropped = _drop_view_copies!(parent, names)
            isempty(dropped) || _trace_invalidation!(verb, parent, dropped)
        end
        if pc.cache isa MountedThreadsafeDict
            _drop_view_reads!(child, parent, names, verb, facts)
        else
            # Only a child already in this walk has slots to notify in it.
            walk = syncwalk !== nothing && haskey(syncwalk.visits, _sync_record(pc.cache)) ? syncwalk : nothing
            _drop_parent_reads!(child, parent, getfield(parent, :cache).cache, names;
                                stored, repath, verb, facts, syncwalk=walk)
        end
    end
end

# Drop `child`'s properties that read a parent property named in `reach`, and
# what it derived from them. An alias (`_parent_alias`) still holding the very
# value its parent keeps — a tracked value that observed the change, an indexed
# wrapper emptied in place — stays; only what derives from it goes. Inputs
# (`__parent__`, index arguments, overrides) and `@state` stay. Returns the
# child's `object_version` before it moved, or `nothing` when nothing went.
function _drop_parent_reads!(child, parent, pshared::AbstractThreadsafeDict, reach;
                             stored::Bool, repath::Bool, verb::Symbol, facts, syncwalk=nothing)
    source, shared = _remount_source(child)
    targets = _parent_read_targets(_type_facts(facts, typeof(source)), source, shared, parent, pshared, reach)
    isempty(targets) && !repath && return nothing
    record = _sync_record(shared)
    dropped, stale = _drop_targets!(source, shared, record, targets; stored, repath, verb, facts, syncwalk)
    isempty(dropped) && return nothing
    _trace_invalidation!(verb, source, dropped)
    from = record.generation
    if syncwalk === nothing
        record.generation += UInt64(1)
    else
        visit = syncwalk.visits[record]
        append!(visit.dropped, dropped)
        union!(visit.stale, stale)
        _sync_moved!(syncwalk, visit)
    end
    from
end

# What the drop step needs of a type, computed once per `sync!` / `clear_cache!`.
struct _TypeFacts
    dependencies::_DependencyGraph
    reads::Vector{Tuple{Symbol,Set{Symbol},Union{Symbol,Nothing}}}
    state::Vector{Symbol}
    derives_path::Bool
end

_type_facts(facts::IdDict{Type,Any}, T::Type) = get!(facts, T) do
    _TypeFacts(_DependencyGraph(_dependency_map(T)), _parent_read_table(T), collect(Symbol, _state_names(T)),
               _derives_parent_path(T))
end::_TypeFacts

# `(name, parent reads, alias target)` for each property of `T` whose code reads
# its parent's properties as `__parent__.name` or `__self__.__parent__.name`:
# every name an inline child forwards, any authored read, and a destructure
# `(; a, b) = __self__.__parent__`, which binds the parent to a temporary first.
# The alias target is the name a body that is exactly such a read copies. A
# parent handed to other code is opaque here, as `__self__` is to `dependents`.
function _parent_read_table(T::Type)
    declarations = meta(T)
    handles = Set{Any}(_PARENT_REFS)
    for (name, info) in declarations
        get(info, :rhs, nothing) in _PARENT_REFS && push!(handles, name, :(__self__.$name))
    end
    table = Tuple{Symbol,Set{Symbol},Union{Symbol,Nothing}}[]
    for (name, info) in declarations
        names = _member_reads!(Set{Symbol}(), _declared_code(info), handles)
        isempty(names) || push!(table, (name, names, _member_read(get(info, :rhs, nothing), handles)))
    end
    table
end

const _PARENT_REFS = (:__parent__, :(__self__.__parent__))

# The name `ex` reads off one of `handles` (`handle.name`), and all that code reads off them.
_member_read(ex, handles) = Meta.isexpr(ex, :., 2) && ex.args[2] isa QuoteNode &&
    ex.args[2].value isa Symbol && ex.args[1] in handles ? ex.args[2].value : nothing

_member_reads!(names, _, handles) = names
function _member_reads!(names, ex::Expr, handles)
    target = _member_read(ex, handles)
    target === nothing || push!(names, target)
    foreach(arg -> _member_reads!(names, arg, handles), _evaluated_args(ex))
    names
end

# An inline child's cache path extends its parent's (`joinpath(__parent__.__cache_path__, …)`).
_derives_parent_path(T::Type) = any(((n, info),) -> n === :__cache_path__ &&
    :__cache_path__ in _member_reads!(Set{Symbol}(), get(info, :rhs, nothing), _PARENT_REFS), meta(T))

# What `child` (cache `c`) must drop when its parent's (`pc`) names in `reach`
# moved: its properties reading one of them, and what derives from those. An alias
# still holding the very value its parent holds stays (only what derives from it
# goes); inputs and `@state` stay.
function _parent_read_targets(f::_TypeFacts, child, c, parent, pc, reach)
    inputs = keys(getfield(child, :cache).seed)
    reads = Set{Symbol}()
    kept = Set{Symbol}()
    for (name, names, target) in f.reads
        (name in inputs || isdisjoint(names, reach)) && continue
        holds = target !== nothing && _same_value(_peek(child, c, name), _peek(parent, pc, target))
        push!(holds ? kept : reads, name)
    end
    setdiff!(union!(_dependents_in(f.dependencies, union(reads, kept)), reads), f.state, inputs)
end

# A value of an object without computing it: a fixed field, or what its cache
# (`c`, a view's routing local and shared names) holds; `_missing_sentinel` when nothing.
_peek(o, c::AbstractThreadsafeDict, name::Symbol) = name !== :cache && hasfield(typeof(o), name) ?
    getfield(o, name) : get(c, name, _missing_sentinel)
_same_value(a, b) = a !== _missing_sentinel && a === b

# Only a contiguous sequence of changes already handled here can be skipped.
# Any prior unseen change or subsequent independent move still invalidates.
function _advance_stamp!(record::_SyncRecord, slot, value, child, from)
    stamp = _stamp(record, slot, objectid(value))
    child_record = _sync_record(last(_remount_source(child)))
    to = child_record.generation
    if value === child
        something(stamp.version, UInt64(1)) == from &&
            (record.stamps[slot] = _SyncStamp(stamp.id, to, nothing))
    else
        advances = stamp.advances
        if advances === nothing
            advances = Dict{UInt,Tuple{UInt64,UInt64}}()
            record.stamps[slot] = _SyncStamp(stamp.id, stamp.version, advances)
        end
        id = objectid(child_record)
        start, stop = get(advances, id, (from, from))
        stop == to || (advances[id] = (stop == from ? start : from, to))
    end
    nothing
end

# The children a retained cache holds, as `(slot, name, value, child)`: each object
# constructed with `__parent__` set to its owner, found where `sync!` looks — a
# property value or indexed entry (`value` is what the slot holds), a
# `TrackedDirectory` value, or an element of an array, tuple or dict.
function _held_children(o, shared::ThreadsafeDict)
    held = Tuple{Any,Symbol,Any,Any}[]
    for (name, value) in _settled_snapshot(shared)
        name in _SYNC_BACKREFS && continue
        if _own_wrapper(o, name, value)
            for (key, entry) in _settled_snapshot(value.cache)
                _push_children!(held, shared, (name, key), name, entry)
            end
        else
            _push_children!(held, shared, name, name, value)
        end
    end
    held
end

function _push_children!(held, shared, slot, name, value)
    for object in _held_objects(value)
        _parent_cache(object) === shared && push!(held, (slot, name, value, object))
    end
end

_held_objects(value) = _is_dynamic_object(value) ? (value,) : _contained_objects(_container_elements(value))
_held_objects(d::TrackedDirectory) = _element_objects(d)
_held_objects(d::TrackedDict) = _element_objects(d)
_contained_objects(::Tuple{}) = ()
_contained_objects(elements) = Any[object for element in elements for object in _element_objects(element)]
_element_objects(value) = _is_dynamic_object(value) ? (value,) : ()
_element_objects(d::TrackedDirectory) =
    Any[v for v in lock(() -> collect(values(d.values)), d.state.lock) if _is_dynamic_object(v)]
_element_objects(d::TrackedDict) = Any[v for v in values(d) if _is_dynamic_object(v)]

function _parent_cache(object)
    parent = get(getfield(object, :cache).seed, :__parent__, nothing)
    _is_dynamic_object(parent) ? last(_remount_source(parent)) : nothing
end

# `clear_cache!(o, name)`: drop `name` and its transitive dependents, keeping the
# object's inputs (fixed fields, construction/`remake` overrides). Unlike `sync!`,
# the drop reaches disk entries that are not in memory — a forced property must
# not reload what an earlier process stored — and `name` itself goes too. The
# version moves only when something was dropped, so holders drop their own
# dependents of this object on their next `sync!`.
function _invalidate_property!(o, name::Symbol)
    source, shared = _remount_source(o)
    T = typeof(source)
    _check_invalidatable(T, name)
    # `_drop_targets!` keeps the inputs, and `_drop_view_copies!` a view's own.
    targets = push!(_dependents_of(T, (name,)), name)
    result = lock(_SYNC_LOCK) do
        record = _sync_record(shared)
        dropped, stale = _drop_targets!(source, shared, record, targets; stored=true, verb=:clear_cache!, clearing=o)
        if source !== o
            append!(dropped, _drop_view_copies!(o, stale))
            _drop_view_child_reads!(o, stale, :clear_cache!)
        end
        result = sort!(unique!(dropped))
        isempty(result) || _version_moved!(record)
        result
    end
    _trace_invalidation!(:clear_cache!, o, result)
    result
end

function _check_invalidatable(T::Type, name::Symbol)
    infos = [info for (n, info) in meta(T) if n === name]
    isempty(infos) &&
        throw(ArgumentError("clear_cache!: $(nameof(T)) declares no property `$name`"))
    all(isfixed, infos) && throw(ArgumentError(
        "clear_cache!: `$name` is a fixed field of $(nameof(T)) — an input, not a cached value; " *
        "construct the object with a new value via `remake(obj; $name=…)`"))
    nothing
end

# Every disk entry `name` has — in memory or not, every indexed key — wherever
# `name` is stored on disk at all. Returns whether a file was removed.
function _drop_stored_entries!(o, shared::ThreadsafeDict, name::Symbol)
    _stored_on_disk(o, shared, name) || return false
    T = typeof(o)
    if any(((n, info),) -> n === name && get(info, :indexed, false), meta(T))
        dir = _disk_directory(o)
        isdir(dir) || return false
        owners = _disk_owner_names(T)
        removed = false
        for file in readdir(dir)
            stem = _cache_file_stem(file)
            (stem === nothing || _disk_owner(owners, stem) !== name) && continue
            path = joinpath(dir, file)
            isfile(path) || continue
            rm(path; force=true)
            removed = true
        end
        removed
    else
        path = get_cache_path(o, name)
        removed = isfile(path) || isfile(_automatic_materialization_path(path))
        _remove_disk_entry!(o, name)
        removed
    end
end

# A cache file's stem includes the property prefix and call digest (`cache_segment`).
# Temporary files of an in-flight write are not entries.
function _cache_file_stem(file::AbstractString)
    endswith(file, ".sjl") && return chop(file; tail=4)
    auto = ".sjl" * _AUTOMATIC_MATERIALIZATION_SUFFIX
    endswith(file, auto) && return chop(file; tail=ncodeunits(auto))
    nothing
end

# Build each ownership prefix once, not once per stored file. The digest separates
# names whose readable hints share a prefix or become equal after sanitizing/truncating.
_disk_owner_names(T::Type) =
    [_disk_prefix(n) => n for n in unique!(Symbol[n for (n, _) in meta(T)])]

function _disk_owner(owners, stem::AbstractString)
    for (prefix, n) in owners
        startswith(stem, prefix) && return n
    end
    nothing
end

# A versioned object keys its disk entries by version, and a computed `@versioned`
# property is memoized like any other: without this, a dependent `sync!` drops is
# recomputed and published under the version the OLD content had, so a later
# process whose input matches that version reads the new value. So once anything
# is dropped, drop the computed version properties and what reads them too (memory
# only — their disk entries are valid for the old version), then the cache path:
# the next read re-derives the version and publishes under it. A fixed `@versioned`
# field is the caller's claim and cannot be re-derived (`remake` moves it).
# A computed version the object was constructed with a keyword for is an input
# (`inputs`), kept like a fixed one. Returns the names to drop besides `targets`,
# or `nothing` when there is no computed version to re-derive.
function _version_rekey(T::Type, targets, inputs=())
    isempty(targets) && return nothing
    versions = setdiff(_computed_version_names(T), inputs)
    isempty(versions) && return nothing
    setdiff!(union!(Set{Symbol}(versions), _dependents_of(T, versions)), targets, inputs)
end

# `T`'s computed `@versioned` properties: what its cache path derives from besides the
# fixed fields. A fixed `@versioned` field is an input and not among them.
_computed_version_names(T::Type) = has_versioned_fields(T) ?
    Symbol[name for (name, info) in meta(T) if !isfixed(info) && Symbol("@versioned") in info.macros] :
    Symbol[]

_slot_name(slot::Symbol) = slot
_slot_name(slot::Tuple) = first(slot)

# The children a view holds are views too, each with its own copies of what it
# read of the view: drop those of `reach`, and so on down. (Their shared work is
# the retained children's, which `_drop_child_reads!` reached.)
function _drop_view_child_reads!(view, reach, verb::Symbol, facts=IdDict{Type,Any}())
    isempty(reach) && return nothing
    c = getfield(view, :cache).cache
    for child in _view_children(view, c)
        _drop_view_reads!(child, view, reach, verb, facts)
    end
end

function _drop_view_reads!(child, view, reach, verb, facts)
    c = getfield(view, :cache).cache
    cc = getfield(child, :cache).cache
    targets = _parent_read_targets(_type_facts(facts, typeof(child)), child, cc, view, c, reach)
    dropped = _drop_view_copies!(child, targets)
    isempty(dropped) || _trace_invalidation!(verb, child, dropped)
    _drop_view_child_reads!(child, targets, verb, facts)
end

# The child views `view` holds in its own (view-local) entries, deduplicated.
function _view_children(view, c::MountedThreadsafeDict)
    entries = lock(() -> collect(Any, Iterators.flatten((values(c.cache.overlay), values(c.children)))), c.lock)
    children = IdDict{Any,Nothing}()
    for value in entries
        values_held = value isa IndexableProperty ? last.(_settled_snapshot(value.cache)) : (value,)
        for held in values_held, object in _held_objects(held)
            get(getfield(object, :cache).seed, :__parent__, nothing) === view && (children[object] = nothing)
        end
    end
    collect(keys(children))
end
_view_children(view, ::AbstractThreadsafeDict) = ()

# A view's seed (its rebound context, and the inputs it keeps of its retained
# object) is its own input: kept like the retained object's.
function _drop_view_copies!(view, targets)
    pc = getfield(view, :cache)
    c = pc.cache
    local_dropped = Symbol[]
    for name in targets
        (name in c.local_names && !haskey(pc.seed, name)) || continue
        value, failed, in_flight = lock(c.lock) do
            (get(c.cache.overlay, name, _missing_sentinel), haskey(c.errors.overlay, name),
             haskey(c.computing.overlay, name))
        end
        if _own_wrapper(view, name, value)
            _holds_outcome(value.cache) && push!(local_dropped, name)
            empty!(value.cache)
        elseif value !== _missing_sentinel || failed || in_flight
            maybepop!(c, name)   # a computation in flight publishes nothing
            (value !== _missing_sentinel || failed) && push!(local_dropped, name)
        end
    end
    local_dropped
end

# Snapshots share tracked nodes, so a file is polled once and a tracked
# collection containing itself terminates. Object nodes read only generations;
# their fields are collected separately by `_sync_collect!`.
function _observe(value, walk)
    observed = _observe_element(value, walk)
    observed === nothing || return observed
    elements = _container_elements(value)
    isempty(elements) ? nothing : _observe_elements(elements, walk)
end

function _observe_element(value, walk)
    if _is_dynamic_object(value)
        source, shared = _remount_source(value)
        record = _sync_record(shared)
        node = get!(() -> _SyncNode(record), walk.nodes, record)
        _sync_collect!(value, walk)
        return node
    end
    _observe_tracked(value, walk)
end

_observe_tracked(::Any, walk) = nothing
_observe_tracked(f::TrackedFile, walk) = get!(walk.nodes, f.state) do
    _SyncNode((tracked_version(f), lock(f.state.lock) do; f.state.observed; end))
end

function _observe_tracked(d::TrackedDirectory, walk)
    haskey(walk.nodes, d.state) && return walk.nodes[d.state]
    version = tracked_version(d)
    baseline, elements = lock(d.state.lock) do
        d.state.observed, collect(values(d.values))
    end
    _observe_collection(d.state, elements, walk, (version, baseline))
end

function _observe_tracked(d::TrackedDict{K,V}, walk) where {K,V}
    haskey(walk.nodes, d.state) && return walk.nodes[d.state]
    version, baseline, elements = _read_tracked(d) do entries
        (d.state.version, d.state.observed,
            _may_hold_observable(V) ? collect(values(entries)) : ())
    end
    _observe_collection(d.state, elements, walk, (version, baseline))
end

function _observe_collection(state, elements, walk, source)
    node = _SyncNode(source)
    node.building = true
    # Publish before following objects: a held object's slot can observe this
    # same collection. Only collection-to-collection back edges are omitted.
    walk.nodes[state] = node
    _observe_elements(elements, walk, node)
    node.building = false
    node
end

function _observe_elements(elements, walk, node=nothing)
    for element in elements
        child = _observe_element(element, walk)
        child === nothing && continue
        node === nothing && (node = _SyncNode(nothing))
        node.source !== nothing && child.building && continue
        push!(node.children, child)
        push!(child.readers, node)
    end
    node
end

# One level only: the elements of an array, tuple or dict that may be objects or
# tracked values. Deep data (parsed JSON trees, tables) is never walked, and a
# `TrackedDirectory` is observed as a tracked value, never iterated (iterating it
# reads its entries).
_container_elements(value::Union{AbstractArray,Tuple}) =
    _may_hold_observable(eltype(value)) ? value : ()
_container_elements(value::AbstractDict) =
    _may_hold_observable(valtype(value)) ? values(value) : ()
_container_elements(::TrackedDirectory) = ()
_container_elements(::TrackedDict) = ()
_container_elements(::Any) = ()

_may_hold_observable(::Type{T}) where {T} = !isconcretetype(T) || T <: TrackedValue ||
    (hasfield(T, :cache) && fieldtype(T, :cache) <: PropertyCache)

# Drop one property of a retained object: its memory value or recorded failure
# (every entry of an indexed property, emptied in place so a mounted view or
# destructured handle sharing the subcache sees it) and any computation of it in
# flight, its disk entries unless `disk=false`, and its shared opaque-remount
# work. Memory goes first: a computation in flight then publishes nothing, and a
# disk entry it saved before noticing is removed here (`_save_if_publishable!`).
# Returns whether a value or failure was in memory: what read a failure failed
# with it, so holders must follow that drop too.
function _drop_property!(o, shared::ThreadsafeDict, name::Symbol; disk::Bool=true)
    value, failed, in_flight = lock(shared.lock) do
        (get(shared.cache, name, _missing_sentinel), haskey(shared.errors, name),
         haskey(shared.computing, name))
    end
    dropped = if _own_wrapper(o, name, value)
        held, entry_keys = lock(value.cache.lock) do
            held = union(keys(value.cache.cache), keys(value.cache.errors))
            (held, union(held, keys(value.cache.computing)))
        end
        empty!(value.cache)
        disk && _drop_disk_entries!(o, shared, name, entry_keys)
        !isempty(held)
    elseif value !== _missing_sentinel || failed || in_flight
        maybepop!(shared, name)
        disk && _drop_disk_entries!(o, shared, name, (((), (;)),))
        value !== _missing_sentinel || failed
    else
        false
    end
    _drop_opaque_work!(shared, name) || dropped
end

# Disk entries exist only for an explicit `@cached`/`@mmap` property, or for an
# object whose cache path is already computed (governed automatic storage).
_stored_on_disk(o, shared::ThreadsafeDict, name::Symbol) =
    any(((n, info),) -> n === name && _is_disk_cached(get(info, :macros, ())), meta(typeof(o))) ||
    haskey(shared, :__cache_path__)

function _drop_disk_entries!(o, shared::ThreadsafeDict, name::Symbol, entry_keys)
    _stored_on_disk(o, shared, name) || return nothing
    for (indices, kwargs) in entry_keys
        _remove_disk_entry!(o, name, indices...; kwargs...)
    end
    nothing
end

# The opaque-work namespaces a retained cache holds for its remount views.
_remount_namespaces(shared::ThreadsafeDict) = lock(shared.lock) do
    byset = get(shared.status, _REMOUNT_NAMESPACES_KEY, nothing)
    byset === nothing ? _OpaqueNamespace[] : collect(values(byset))
end

function _drop_opaque_work!(shared::ThreadsafeDict, name::Symbol)
    dropped = false
    for ns in _remount_namespaces(shared)
        sub = lock(() -> get(ns.subcaches, name, nothing), ns.lock)
        if sub !== nothing
            dropped |= lock(sub.lock) do
                held = _holds_outcome(sub)
                # Even one without an outcome may hold computations. Retract
                # those too, so no pre-invalidation work can publish.
                empty!(sub)
                held
            end
        end
        dropped |= lock(ns.cache.lock) do
            held = haskey(ns.cache.cache, name) || haskey(ns.cache.errors, name)
            maybepop!(ns.cache, name)
            held
        end
    end
    dropped
end

