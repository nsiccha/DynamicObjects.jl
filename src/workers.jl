# --- Worker process: `@queued` computations in a separate Julia process --------------------
#
# With `configure_queue!(; workers=1)` every computation the job queue admits — a memoized
# computation of a `@queued` property (`DeferredCompute`) or a fresh one (`QueuedCall`) —
# runs in a long-lived worker process instead of on a `:default` task of this one, so a
# compile, a GC pause or a deadlock in heavy work never stalls the process serving pages.
#
# What travels is an address, never an object: the root's type, fixed fields and construction
# inputs, the `(property, key)` steps from the root to the computing object, and a `remount`
# view's context. The worker builds the same root (same package, same environment), keeps it
# by what it was built from (`_root_digest`: `__hash__`, plus the construction inputs that
# identity leaves out), walks the same memoized steps, and computes the property through its
# own ordinary memoized path. The result comes back through the cache's own guarded path
# (`run!(produce, d)`), so the in-flight fence, `property_settled`, waiters and
# `Pending.resolve` behave as for a local computation. A disk-tier value (`@cached`, `@mmap`)
# is published by the worker under the same `base/<__hash__>/…` path and loaded here; a
# memory-tier value is serialized back.
#
# Transport is Malt.jl. Malt's host side is not thread-safe (a `Worker`'s message counter and
# reply table are plain fields its receive loop reads concurrently), and its loops are tasks
# pinned to the thread that created the worker. So every Malt call of one worker runs on one
# actor task (`_WorkerConn.actor`), on an interactive thread when there is one; callers on any
# thread hand it closures and wait for their reply. Malt has no worker-to-host calls: the
# worker queues its events (log records, requester messages, results) and an event pump on the
# actor's thread long-polls them, in order.

"""
    DynamicObjects.RemoteComputationError(pid, message, exception=nothing)

The failure of a computation that ran in the worker process `pid`. `message` holds the
exception and its backtrace as the worker printed them; `exception` holds the exception itself,
rebuilt in this process, or `nothing` when it could not cross (`message` then says why). It
arrives wrapped in a [`PropertyComputationError`](@ref) for the property this process asked
for. [`unwrap_error`](@ref) returns `exception` when there is one, as it returns the original
exception of a failure in this process, and this error otherwise.
"""
struct RemoteComputationError <: Exception
    pid::Int
    message::String
    exception::Any
end
RemoteComputationError(pid, message) = RemoteComputationError(pid, message, nothing)
Base.showerror(io::IO, e::RemoteComputationError) =
    print(io, "RemoteComputationError: in worker process ", e.pid, ":\n", e.message)
unwrap_error(e::RemoteComputationError) = e.exception === nothing ? e : e.exception

# --- Addresses -------------------------------------------------------------------------------

# Construction inputs that cannot travel: the request itself and the progress root.
const _LOCAL_SEED_NAMES = (:__status__, :__req__)

struct _RootAddress
    type::Type
    fixed::Tuple
    seed::NamedTuple
    digest::Any        # what the worker keeps the root by: `__hash__`, or a `_ContextDigest`
end

# The digest of a root built from inputs its `__hash__` leaves out: the identity plus a
# canonical hash of those inputs (`_root_digest`).
struct _ContextDigest
    identity::Any
    context::String
end
Base.:(==)(a::_ContextDigest, b::_ContextDigest) = isequal(a.identity, b.identity) && a.context == b.context
Base.hash(d::_ContextDigest, h::UInt) = hash(d.context, hash(d.identity, hash(:_ContextDigest, h)))
struct _ChildAddress
    parent::Any        # an address
    name::Symbol
    indexed::Bool
    args::Tuple
    kwargs::NamedTuple
end
struct _ViewAddress
    base::Any          # the address of the retained object
    context::NamedTuple
end
const _Address = Union{_RootAddress,_ChildAddress,_ViewAddress}

# Why an object cannot be sent to a worker.
struct _NotAddressable <: Exception
    msg::String
end
Base.showerror(io::IO, e::_NotAddressable) = print(io, e.msg)

# The address of DO object `o`. `strict`: no fallback for a child its parent does not hold
# (an invalidation forwards only to what the worker can find by walking).
function _address(o; strict::Bool=false)
    pc = getfield(o, :cache)
    parent = get(pc.seed, :__parent__, nothing)
    if _is_dynamic_object(parent)
        step = _child_step(parent, o)
        step === nothing || return _ChildAddress(_address(parent; strict), step...)
    end
    c = pc.cache
    if c isa MountedThreadsafeDict
        # The inputs a view keeps are its retained object's, which the base address carries.
        context = Base.structdiff(pc.seed, NamedTuple{c.inputs})
        return _ViewAddress(_address(c.source; strict), _wire(_without_local(context)))
    end
    strict && parent !== nothing && _is_dynamic_object(parent) && throw(_NotAddressable(
        "$(typeof(o)) is not held by its parent"))
    _root_address(o)
end

function _root_address(o)
    T = typeof(o)
    root = Base.moduleroot(parentmodule(T))
    if root === Main || Base.PkgId(root).uuid === nothing
        throw(_NotAddressable("`$(T)` is defined in `$(root)`, which a worker process cannot " *
            "load. Define the type in a package (the worker loads the package that defines " *
            "the root object's type), or run with `DynamicObjects.configure_queue!(; workers=0)`."))
    end
    fixed = Tuple(_wire(getfield(o, n)) for n in fieldnames(T)[1:end-1])
    seed = _wire(_without_local(_construction_seed(o)))
    _RootAddress(T, fixed, seed, _root_digest(o, fixed, seed))
end

_without_local(seed::NamedTuple) = Base.structdiff(seed, NamedTuple{_LOCAL_SEED_NAMES})

# What the worker keeps a root by. `__hash__` is the root's disk identity, and it leaves out
# construction inputs on purpose: request context (`__prefix__`, a page parameter), the cache
# placement (`__cache_base__`, `__strict__`), `@state` and `@versioned` overrides, a fixed
# field a declared `__hash_fields__`/`__hash__` omits, and a nested object's own such inputs.
# Those inputs still travel and still decide what the worker computes, so two roots that
# share `__hash__` but not them must not share one worker root: the second used to compute
# with the first one's inputs (snag `fresh-root-worke-beeaa921`). A root built from nothing
# beyond its identity keeps `__hash__`, so the worker keeps it as before.
function _root_digest(o, fixed::Tuple, seed::NamedTuple)
    T = typeof(o)
    declared = _declares_identity(T)
    extra = declared ? seed : Base.structdiff(seed, NamedTuple{_identity_input_names(T)})
    haskey(extra, :__parent__) && extra.__parent__ === nothing &&
        (extra = Base.structdiff(extra, NamedTuple{(:__parent__,)}))
    nested = _contextual_keys!(Any[], declared ? () : (fixed, seed))
    !declared && isempty(extra) && isempty(nested) && return o.__hash__
    uncovered = declared ? (fixed, extra) : (extra, nested)
    _ContextDigest(o.__hash__, canonical_hash(_address_key(uncovered)))
end

# Whether `T` declares its identity (`__hash_fields__` or `__hash__`), which may leave out
# fixed fields.
_declares_identity(T::Type) = any(p -> first(p) === :__hash_fields__ || first(p) === :__hash__, meta(T))

# Whether the worker keeps the object an address names apart from its disk identity.
_contextual(a::_RootAddress) = a.digest isa _ContextDigest
_contextual(a::_ChildAddress) = _contextual(a.parent) || !isempty(_contextual_keys!(Any[], (a.args, a.kwargs)))
_contextual(::_ViewAddress) = true

# The keys of the context-bearing addresses inside a wired value.
_contextual_keys!(out, x) = out
_contextual_keys!(out, a::_Address) = (_contextual(a) && push!(out, _address_key(a)); out)
_contextual_keys!(out, t::Union{Tuple,NamedTuple}) = (foreach(x -> _contextual_keys!(out, x), t); out)

# The `(name, indexed, args, kwargs)` step under which `parent` holds `o`, or `nothing`.
# A child its parent's indexed property published is found by the key it recorded,
# so addressing every child of a property is linear, not quadratic, in their number.
function _child_step(parent, o)
    step = _recorded_step(parent, o)
    step === nothing || return step
    for (name, value) in _held_values(getfield(parent, :cache).cache)
        # Only a declared child is a construction path. An ordinary property can
        # return that same child: addressing it through that alias can make the
        # requester wait on the very computation whose result it is resolving.
        _nested_struct_type(typeof(parent), Val(name)) === nothing && continue
        value === o && return (name, false, (), (;))
        value isa IndexableProperty || continue
        key = _held_entry_key(value, o)
        key === nothing || return (name, true, _wire(key[1]), _wire(key[2]))
    end
    nothing
end

# Record on a published child where its parent holds it: the parent's indexed
# property `f.name` under memo key `key`. Called under that property's cache lock.
_record_publication_site!(f, key, v) = nothing
function _record_publication_site!(f::_Settling, key::_MemoKey, v)
    _is_dynamic_object(v) || return nothing
    pc = getfield(v, :cache)
    store = pc.cache
    store isa ThreadsafeDict && get(pc.seed, :__parent__, nothing) === f.o || return nothing
    @atomic store.cache.published_as = (f.name, key)
    nothing
end

# The step `o` recorded at publication, if `parent` still holds that very object
# there: one keyed lookup under the property's lock. Otherwise `nothing`, and the
# caller scans (no record, a specialized cache, or a key that now holds another value).
function _recorded_step(parent, o)
    store = getfield(o, :cache).cache
    store isa ThreadsafeDict || return nothing
    site = @atomic store.cache.published_as
    site === nothing && return nothing
    name, key = site
    _nested_struct_type(typeof(parent), Val(name)) === nothing && return nothing
    ip = _held_value(getfield(parent, :cache).cache, name)
    ip isa IndexableProperty{<:Any,<:Any,<:ThreadsafeDict} || return nothing
    held = lock(() -> get(ip.cache.cache.raw, key, nothing), ip.cache.lock)
    _unwrap_memo(held) === o || return nothing
    args, kwargs = _plain_key(key)
    (name, true, _wire(args), _wire(kwargs))
end

# Match under the cache lock, retaining only the matching key. Wiring happens
# after release: it can recurse into other objects' addresses and locks.
function _held_entry_key(ip::IndexableProperty{<:Any,<:Any,<:ThreadsafeDict}, value)
    lock(ip.cache.lock) do
        for (key, held) in ip.cache.cache
            held === value && return _plain_key(key)
        end
        nothing
    end
end
function _held_entry_key(ip::IndexableProperty, value)
    # Specialized caches (notably opaque remount namespaces) own their view
    # of visible entries; preserve that contract through their public reader.
    for (key, held) in cached_entries(ip)
        held === value && return key
    end
    nothing
end

_held_values(c::AbstractThreadsafeDict) =
    [(name, value) for (cache, _, _) in _clear_parts(c) for (name, value) in lock(() -> collect(pairs(cache)), c.lock)]
_held_values(c::AbstractDict) = collect(pairs(c))

# A value as it travels: DO objects by address, tuples and named tuples walked.
_wire(x) = _is_dynamic_object(x) ? _address(x) : x
_wire(t::Tuple) = map(_wire, t)
_wire(nt::NamedTuple) = map(_wire, nt)

_unwire(x, objects) = x
_unwire(a::_Address, objects) = _resolve(a, objects)
_unwire(t::Tuple, objects) = map(x -> _unwire(x, objects), t)
_unwire(nt::NamedTuple, objects) = map(x -> _unwire(x, objects), nt)

# The object an address names. `objects` (the worker's) keeps roots and views, so every
# computation of one root shares its memo; `nothing` builds them anew.
function _resolve(a::_RootAddress, objects)
    _kept!(objects, (a.type, a.digest)) do
        a.type(_unwire(a.fixed, objects)...; _unwire(a.seed, objects)...)
    end
end
function _resolve(a::_ChildAddress, objects)
    v = getproperty(_resolve(a.parent, objects), a.name)
    a.indexed ? v(_unwire(a.args, objects)...; _unwire(a.kwargs, objects)...) : v
end
function _resolve(a::_ViewAddress, objects)
    base = _resolve(a.base, objects)
    _kept!(objects, (_address_key(a.base), _address_key(a.context))) do
        remount(base; _unwire(a.context, objects)...)
    end
end

# `build()`, kept in `objects` under `key` (the first one built wins a race).
_kept!(build, ::Nothing, key) = build()
function _kept!(build, objects, key)
    o = lock(objects.lock) do
        v = get(objects.dict, key, nothing)
        v === nothing || _touch!(objects, key)
        v
    end
    o === nothing || return o
    o = build()
    lock(objects.lock) do
        v = get!(objects.dict, key, o)
        _touch!(objects, key)
        _evict!(objects)
        v
    end
end

# The worker keeps an object built from its identity alone (a root whose digest is its
# `__hash__`) for good, so its memo stays warm across computations. An object that carries
# request context — a root whose digest is a `_ContextDigest`, a `remount` view — is as many
# objects as there are distinct contexts, so the worker keeps only the `_WORKER_KEEP` used
# most recently, plus every one a computation in flight resolves through. An evicted object
# takes the views built on it along; the next computation that names it builds it again.
const _WORKER_KEEP = 64

mutable struct _Recency
    tick::UInt
    used::Dict{Any,UInt}    # context-bearing key => its last use
    pins::Dict{Any,Int}     # key => the computations in flight that resolve through it
end
_Recency() = _Recency(0, Dict{Any,UInt}(), Dict{Any,Int}())

# Keys of `objects.dict`: a root's `(type, digest)`, or a view's `(base key, context key)`.
_evictable(key::Tuple) = key[1] isa Type ? key[2] isa _ContextDigest : true
# Whether the object kept under `key` is built on the one kept under `base`.
_rests_on(key, base) = isequal(key, base) ||
    (key isa Tuple && !isempty(key) && !(key[1] isa Type) && _rests_on(key[1], base))

# Under `objects.lock`. The requester's `objects` (`_requester_objects`) evicts nothing.
_touch!(objects, key) = hasproperty(objects, :recent) && _evictable(key) &&
    (r = objects.recent; r.used[key] = (r.tick += 1))
function _evict!(objects)
    hasproperty(objects, :recent) || return
    r = objects.recent
    while length(r.used) > _WORKER_KEEP
        victim, oldest = nothing, typemax(UInt)
        for (key, tick) in r.used
            get(r.pins, key, 0) == 0 && tick < oldest && ((victim, oldest) = (key, tick))
        end
        victim === nothing && return
        for key in collect(keys(objects.dict))
            _rests_on(key, victim) || continue
            delete!(objects.dict, key)
            delete!(r.used, key)
        end
    end
end

# The keys of `objects.dict` that resolving address `a` goes through.
_kept_keys(a::_RootAddress) = Any[(a.type, a.digest)]
_kept_keys(a::_ChildAddress) = _kept_keys(a.parent)
_kept_keys(a::_ViewAddress) = push!(_kept_keys(a.base), (_address_key(a.base), _address_key(a.context)))

# Keep `keys` from eviction while a computation resolves through them (`delta = 1`), and
# release them when it ends (`delta = -1`).
function _pin!(objects, keys, delta::Int)
    lock(objects.lock) do
        r = objects.recent
        for key in keys
            n = get(r.pins, key, 0) + delta
            n > 0 ? (r.pins[key] = n) : delete!(r.pins, key)
        end
        delta < 0 && _evict!(objects)
    end
    nothing
end

# What the worker keeps, for tests and diagnosis: objects kept for good, and the
# context-bearing ones it keeps at most `_WORKER_KEEP` of beyond those in flight.
function _worker_kept_objects()
    lock(_W_OBJECTS.lock) do
        context = length(_W_OBJECTS.recent.used)
        (; identity=length(_W_OBJECTS.dict) - context, context, pinned=length(_W_OBJECTS.recent.pins))
    end
end

# The object an address names if the worker already holds it, else `nothing`: an
# invalidation never builds what it would clear.
function _resolve_existing(a::_RootAddress, objects)
    lock(() -> get(objects.dict, (a.type, a.digest), nothing), objects.lock)
end
function _resolve_existing(a::_ChildAddress, objects)
    parent = _resolve_existing(a.parent, objects)
    parent === nothing && return nothing
    value = _held_value(getfield(parent, :cache).cache, a.name)
    a.indexed || return value
    value isa IndexableProperty || return nothing
    key = (_unwire(a.args, objects), _unwire(a.kwargs, objects))
    _held_entry(value, key)
end

function _held_value(c::AbstractThreadsafeDict, name)
    lock(c.lock) do
        for (cache, _, _) in _clear_parts(c)
            value = get(cache, name, _missing_sentinel)
            value === _missing_sentinel || return value
        end
        nothing
    end
end
_held_value(c::AbstractDict, name) = get(c, name, nothing)

_held_entry(ip::IndexableProperty{<:Any,<:Any,<:ThreadsafeDict}, key) =
    get(ip.cache, _memo_key(key[1], key[2]), nothing)
function _held_entry(value::IndexableProperty, key)
    for (k, w) in cached_entries(value)
        _key_isequal(k[1], key[1]) && _key_isequal(k[2], key[2]) && return w
    end
    nothing
end
function _resolve_existing(a::_ViewAddress, objects)
    _resolve_existing(a.base, objects) === nothing && return nothing
    key = (_address_key(a.base), _address_key(a.context))
    lock(() -> get(objects.dict, key, nothing), objects.lock)
end

# A hashable stand-in for an address: deserialized fixed fields are new objects, so an
# address itself never hashes alike twice.
_address_key(a::_RootAddress) = (a.type, a.digest)
_address_key(a::_ChildAddress) = (_address_key(a.parent), a.name, _address_key(a.args), _address_key(a.kwargs))
_address_key(a::_ViewAddress) = (_address_key(a.base), _address_key(a.context))
_address_key(t::Tuple) = map(_address_key, t)
_address_key(nt::NamedTuple) = map(_address_key, nt)
_address_key(x) = x

# The packages a worker must load before it can read `x`.
function _packages!(set::Set{Base.PkgId}, x)
    _type_packages!(set, typeof(x))
    set
end
function _packages!(set::Set{Base.PkgId}, a::_RootAddress)
    _type_packages!(set, a.type)
    _packages!(set, a.fixed); _packages!(set, a.seed)
end
_packages!(set::Set{Base.PkgId}, a::_ChildAddress) =
    (_packages!(set, a.parent); _packages!(set, a.args); _packages!(set, a.kwargs))
_packages!(set::Set{Base.PkgId}, a::_ViewAddress) = (_packages!(set, a.base); _packages!(set, a.context))
_packages!(set::Set{Base.PkgId}, t::Union{Tuple,NamedTuple}) = (foreach(x -> _packages!(set, x), t); set)

function _type_packages!(set::Set{Base.PkgId}, T, seen=Base.IdSet{Any}())
    T in seen && return set
    push!(seen, T)
    if T isa UnionAll
        _type_packages!(set, Base.unwrap_unionall(T), seen)
    elseif T isa Union
        _type_packages!(set, T.a, seen); _type_packages!(set, T.b, seen)
    elseif T isa DataType
        root = Base.moduleroot(parentmodule(T))
        if root !== Core && root !== Base && root !== Main
            id = Base.PkgId(root)
            id.uuid === nothing || push!(set, id)
        end
        foreach(p -> p isa Type && _type_packages!(set, p, seen), T.parameters)
    end
    set
end

# --- Requester scoped values ----------------------------------------------------------------

# ScopedValue identity is process-local. Send a package/module/binding address, not a copy
# of the variable; the package's __init__ registers the worker's own variable and converter.
const _WorkerScopeKey = Tuple{Base.PkgId,Tuple{Vararg{Symbol}},Symbol}
struct _WorkerScopeBinding
    variable::ScopedValues.ScopedValue
    wire::Any
    unwire::Any
end
const _WORKER_SCOPES = Dict{_WorkerScopeKey,_WorkerScopeBinding}()
const _WORKER_SCOPES_LOCK = ReentrantLock()

function _worker_scope_key(owner::Module, name::Symbol)
    root = Base.moduleroot(owner)
    id = Base.PkgId(root)
    (root === Main || id.uuid === nothing) && throw(ArgumentError(
        "carry_to_worker!: $(owner).$(name) must belong to a loadable package"))
    path = Symbol[]
    while owner !== root
        pushfirst!(path, nameof(owner))
        owner = parentmodule(owner)
    end
    (id, Tuple(path), name)
end

_worker_scope_name(key) = join((Symbol(key[1].name), key[2]..., key[3]), ".")

"""
    DynamicObjects.carry_to_worker!(owner::Module, name::Symbol; wire=identity, unwire=identity)

Carry the `ScopedValue` bound to `owner.name` into worker computations. Register it in the
owning package's `__init__`, so both processes register their own variable and conversion
functions. `owner` may be a nested module of that package. Returns the scoped variable;
registering the same binding again replaces its converters for subsequent computations.

Before submitting a computation, `wire(variable[])` runs in the initiating requester's
scope. The result must be serializable data. The worker loads the owning package and binds
its registered variable to `unwire(value)` while reconstructing the addressed object and
running its computation. Default values travel too. Each computation has its own scope;
bindings do not persist into later requests, including after an error or worker restart.
Conversions must not mutate their inputs. Register before starting computations.

This applies to memoized and fresh `@queued` property computations with a positive worker count.
In-process computations already inherit every requester scoped value and do not call these
converters. A shared memoized computation still uses the scope of its first caller; this
does not add context to cache keys. Unregistered scoped values are not transported.
Missing worker registrations and conversion failures fail the computation instead of
silently running it with a default value.
"""
function carry_to_worker!(owner::Module, name::Symbol; wire=identity, unwire=identity)
    key = _worker_scope_key(owner, name)
    isdefined(owner, name) || throw(ArgumentError("carry_to_worker!: $(owner).$(name) is not defined"))
    variable = getfield(owner, name)
    variable isa ScopedValues.ScopedValue || throw(ArgumentError(
        "carry_to_worker!: $(owner).$(name) is not a ScopedValue"))
    binding = _WorkerScopeBinding(variable, wire, unwire)
    lock(() -> _WORKER_SCOPES[key] = binding, _WORKER_SCOPES_LOCK)
    variable
end

function _capture_worker_scopes!(packages)
    bindings = lock(() -> collect(_WORKER_SCOPES), _WORKER_SCOPES_LOCK)
    map(bindings) do (key, binding)
        push!(packages, key[1])
        value = binding.wire(binding.variable[])
        _packages!(packages, value)
        (key, value)
    end
end

# The `variable => value` pairs that bind the carried `values` in this process.
function _worker_scope_pairs(values)
    bindings = lock(_WORKER_SCOPES_LOCK) do
        map(values) do (key, _)
            get(_WORKER_SCOPES, key, nothing)
        end
    end
    map(zip(values, bindings)) do ((key, value), binding)
        binding === nothing && throw(ArgumentError(
            "DynamicObjects worker: $(_worker_scope_name(key)) is not registered; " *
            "call carry_to_worker! in the owning package's __init__"))
        binding.variable => binding.unwire(value)
    end
end

# A remote scope belongs to a particular worker process. Its token is allocated by
# that worker; a replacement starts with an empty registry and gets a fresh scope.
const _WORKER_COMPUTE_SCOPES = Dict{UInt,_ComputeScope}()
const _NEXT_WORKER_SCOPE = Threads.Atomic{UInt}(0)
const _WORKER_RESULT_PINS = Dict{Int,_ComputeScope}()

# Hold only the worker slot whose result the caller is about to cache.
# Other intermediates keep the deadlines of the report(s) that used them.
function _pin_worker_result!(id, scope, o, name, args, kwargs, result)
    cache = getproperty(o, name).cache
    key = _memo_key(args, kwargs)
    if cache isa _OpaqueSubcache && _ns_tainted(cache.ns, _taint_key(cache, key))
        cache = cache.local_dict
    end
    lock(cache.lock) do
        get(cache.cache, key, _missing_sentinel) === result || return false
        lock(_SCOPE_LOCK) do
            entry = _scope_entry(cache, key)
            (entry === nothing || !haskey(entry.owners, scope)) && return false
            pin = _new_compute_scope()
            _claim_scope_entry!(entry, pin)
            _WORKER_RESULT_PINS[id] = pin
            true
        end
    end
end

function _release_worker_results!(requests)
    for (id, adopt) in requests
        pin = lock(_SCOPE_LOCK) do
            scope = pop!(_WORKER_RESULT_PINS, id, nothing)
            if adopt && scope !== nothing
                # A replacement may already have retired this generation.
                for entry in collect(values(get(scope.entries, 0, (;))))
                    _claim_scope_entry!(entry, nothing)
                end
            end
            scope
        end
        pin === nothing || _close_compute_scope!(pin)
    end
    nothing
end

# On result delivery, bind the worker pin to the very latch which requested
# it. A caller that already adopted the latch also adopts the worker slot.
# A retracted latch cannot acquire a claim on the replacement.
function _attach_worker_result!(pin, guard)
    disposition = lock(guard.cache.lock) do
        get(guard.cache.computing, guard.key, nothing) === guard.latch || return :discard
        lock(_SCOPE_LOCK) do
            entry = _scope_entry(guard.cache, guard.key)
            entry === nothing && return :adopt
            entry.worker_result = pin
            :attached
        end
    end
    if disposition !== :attached
        _on_live_worker!(pin.conn, pin.worker, _release_worker_results!, [(pin.request, disposition === :adopt)])
    end
    nothing
end

function _on_live_worker!(conn, w, operation, args...)
    _worker_alive(w) || return nothing
    try
        _remote_fetch(conn, w, operation, args...)
    catch err
        # A restart, resize or idle timer can retire this connection during the call.
        if err isa Malt.TerminatedWorkerException || (err isa InvalidStateException && !isopen(conn.ops))
            return nothing
        end
        rethrow()
    end
end

# A hit adds no transport round trip. At each boundary send one acknowledged
# release per worker, including workers a caller-only reader never submitted to.
function _flush_worker_results!(scope)
    groups = lock(_SCOPE_LOCK) do
        isempty(scope.releases) && return nothing
        batches = IdDict{Any,Tuple{_WorkerConn,Vector{Tuple{Int,Bool}}}}()
        for (pin, adopt) in scope.releases
            _, batch = get!(() -> (pin.conn, Tuple{Int,Bool}[]), batches, pin.worker)
            push!(batch, (pin.request, adopt))
        end
        empty!(scope.releases)
        batches
    end
    groups === nothing && return
    @sync for (w, (conn, batch)) in groups
        @async _on_live_worker!(conn, w, _release_worker_results!, batch)
    end
    nothing
end

function _open_worker_scope!(lifetimes, target)
    token = Threads.atomic_add!(_NEXT_WORKER_SCOPE, UInt(1)) + UInt(1)
    scope = _new_compute_scope(lifetimes, target)
    lock(() -> _WORKER_COMPUTE_SCOPES[token] = scope, _SCOPE_LOCK)
    token
end

function _close_worker_scope!(token)
    scope = lock(() -> pop!(_WORKER_COMPUTE_SCOPES, token), _SCOPE_LOCK)
    _close_compute_scope!(scope)
end

function _worker_scope_token(q, conn, w)
    scope = _COMPUTE_SCOPE[]
    scope === nothing && return nothing
    # The outermost live report owns the remote lifetime. A queued job that
    # starts after its report closed owns a fresh, job-local remote lifetime.
    scope = lock(_SCOPE_LOCK) do
        owner = scope
        while owner.parent !== nothing && !owner.parent.closed
            owner = owner.parent
        end
        owner
    end
    lock(scope.remote_lock) do
        lock(() -> scope.closed, _SCOPE_LOCK) && return UInt(0)
        _, _, token = get!(scope.workers, w) do
            token = _remote_fetch(conn, w, _open_worker_scope!, scope.lifetimes, scope.target)
            _hold_worker!(q, conn)
            (q, conn, token)
        end
        token
    end
end

function _worker_target_delivered!(token)
    scope = lock(() -> _WORKER_COMPUTE_SCOPES[token], _SCOPE_LOCK)
    _target_delivered!(scope)
end

function _release_scope_workers!(scope)
    try
        _flush_worker_results!(scope)
    finally
        _on_scope_workers!(scope, _close_worker_scope!)
    end
end
function _on_scope_workers!(scope, operation)
    lock(scope.remote_lock) do
        isempty(scope.workers) && return
        try
            @sync for (w, (_, conn, token)) in scope.workers
                @async _on_live_worker!(conn, w, operation, token)
            end
        finally
            if operation === _close_worker_scope!
                for (q, conn, _) in values(scope.workers)
                    _release_worker!(q, conn)
                end
                empty!(scope.workers)
            end
        end
    end
    nothing
end

# --- Requester messages ----------------------------------------------------------------------

const _WORKER_REQUEST = ScopedValues.ScopedValue{Union{Nothing,Int}}(nothing)
const _REQUESTER_HANDLERS = Dict{Symbol,Any}()
const _REQUESTER_HANDLERS_LOCK = ReentrantLock()

"""
    DynamicObjects.on_requester_message!(f, tag::Symbol) -> f

Handle the messages a computation sends with
[`send_to_requester(tag, payload)`](@ref DynamicObjects.send_to_requester): `f(payload)` runs
in this process, as whoever requested the computation — under its logger and with its
`ScopedValue`s — on the task waiting for the computation's result, before that result is
published and in order with its other messages and log records. One handler per tag;
registering again replaces it. A throwing handler is logged and the computation continues.
"""
function on_requester_message!(f, tag::Symbol)
    lock(() -> _REQUESTER_HANDLERS[tag] = f, _REQUESTER_HANDLERS_LOCK)
    f
end

"""
    DynamicObjects.send_to_requester(tag::Symbol, payload)

Send `payload` from a running computation to whoever requested it, where the handler
registered with [`on_requester_message!`](@ref DynamicObjects.on_requester_message!) for `tag`
receives it. In a worker process the payload is serialized to the process that sent the
computation and handled there; anywhere else the handler is called at once, in the current
scope. A computation that several callers share sends to the one that started it. Without a
handler for `tag`, the message is dropped.
"""
function send_to_requester(tag::Symbol, payload)
    id = _WORKER_REQUEST[]
    id === nothing && return (_deliver_requester_message(tag, payload); nothing)
    _push_event!(id, :message, (tag, payload))
    nothing
end

function _deliver_requester_message(tag::Symbol, payload)
    f = lock(() -> get(_REQUESTER_HANDLERS, tag, nothing), _REQUESTER_HANDLERS_LOCK)
    f === nothing && return nothing
    try
        f(payload)
    catch err
        @error "DynamicObjects: the requester message handler for $(repr(tag)) threw" exception = (err, catch_backtrace())
    end
    nothing
end

# --- Worker side -------------------------------------------------------------------------------

const _IS_WORKER = Threads.Atomic{Bool}(false)
const _W_CONTROL = Channel{Any}(Inf)
const _W_EVENTS = Channel{Tuple{Int,Symbol,IOBuffer}}(Inf)
const _W_OBJECTS = (; lock=ReentrantLock(), dict=Dict{Any,Any}(), recent=_Recency())
const _W_NODES = Dict{Int,Any}()          # request id => (progress node, mirror or nothing)
const _W_NODES_LOCK = ReentrantLock()

# Set up this process as a worker: called once by the process that spawned it.
function _worker_init!()
    _IS_WORKER[] = true
    configure_queue!(; max_running=0)
    # Pinned to the thread Malt's handlers run on, so control messages run in arrival order.
    errormonitor(@async _worker_control_loop())
    (; pid=getpid(), threads=Threads.nthreads(), loaded=_loaded_packages())
end

# Every package this process has loaded, dependencies included: the requester need not ask
# for any of them again.
_loaded_packages() = Base.PkgId[Base.PkgId(m) for m in Base.loaded_modules_array()]

struct _WorkerBoot
    info::@NamedTuple{pid::Int32, threads::Int, loaded::Vector{Base.PkgId}}
    loading::Task
end
const _WORKER_BOOT = Ref{Union{Nothing,_WorkerBoot}}(nothing)

function _init_preloaded_worker!(packages)
    info = _worker_init!()  # install control and prohibit nested workers before app __init__
    loading = Threads.@spawn begin
        for id in packages
            try
                Base.require(id)
            catch err
                return (id, err)
            end
        end
        nothing
    end
    _WORKER_BOOT[] = _WorkerBoot(info, loading)
    nothing
end

# A worker launched by `_open_queue_worker` with explicit preloads: `worker_startup.jl` has
# announced the port of `server` and loaded DynamicObjects; `packages` holds a `uuid, name`
# pair per package.
function _serve_preloaded_worker(server, packages::Vector{String})
    ids = Base.PkgId[Base.PkgId(Base.UUID(packages[i]), packages[i+1])
                     for i in 1:2:length(packages)-1]
    _init_preloaded_worker!(ids)
    _malt_serve(server)
end

function _worker_boot_info()
    boot = _WORKER_BOOT[]::_WorkerBoot
    # A module can already be registered while its initializer is still running.
    if istaskdone(boot.loading) && fetch(boot.loading) === nothing
        _WORKER_BOOT[] = nothing
        return merge(boot.info, (; loaded=_loaded_packages()))
    end
    boot.info
end

function _worker_require(ids::Vector{Base.PkgId})
    boot = _WORKER_BOOT[]
    if boot !== nothing
        failure = fetch(boot.loading)
        _WORKER_BOOT[] = nothing
        failure !== nothing && first(failure) in ids && throw(last(failure))
    end
    foreach(Base.require, ids)
    _loaded_packages()
end

_worker_submit(msg...) = (put!(_W_CONTROL, (:submit, msg...)); nothing)
_worker_invalidate(msg...) = (put!(_W_CONTROL, (:invalidate, msg...)); nothing)
function _worker_invalidate_wait(msg...)
    reply = Channel{Any}(1)
    put!(_W_CONTROL, (:invalidate, reply, msg...))
    err = take!(reply)
    isnothing(err) || throw(err)
    nothing
end
_worker_interrupt(id::Int, node_id::Int=1) = (put!(_W_CONTROL, (:interrupt, id, node_id)); nothing)

# Julia's native socket read on macOS can reject lengths above typemax(Cint).
# Bound both byte vectors and the number of fixed-shape headers in a Malt reply.
const _WORKER_REPLY_BYTES = 8 * 1024^2
const _WORKER_REPLY_PARTS = 256

function _worker_take_events(events=_W_EVENTS, budget=_WORKER_REPLY_BYTES)
    batch = Tuple{Int,Symbol,Int,Int,Vector{UInt8}}[]
    while isempty(batch) || (budget > 0 && length(batch) < _WORKER_REPLY_PARTS && isready(events))
        # This pump is the channel's only reader. Leave a partly sent event at
        # its head so subsequent polls finish it before any later event.
        id, kind, io = fetch(events)
        offset, available = position(io), bytesavailable(io)
        total = offset + available
        bytes = offset == 0 && available <= budget ? take!(io) : read(io, min(available, budget))
        length(bytes) == available && take!(events)
        push!(batch, (id, kind, offset, total, bytes))
        budget -= length(bytes)
    end
    batch
end

# Events are serialized where they are queued, one by one: one that cannot be serialized
# fails its own request instead of the whole batch.
function _push_event!(id::Int, kind::Symbol, @nospecialize(payload), call=nothing, warn_bytes=typemax(Int))
    io = try
        _serialized_buffer(payload)
    catch err
        kind === :log && return nothing
        kind === :pinned_result && _release_worker_results!(((id, false),))
        kind = :failed
        _serialized_buffer("the worker could not send the result back: " * sprint(showerror, err))
    end
    n = bytesavailable(io)
    if kind in (:done, :pinned_result) && n > warn_bytes
        # The worker's stderr has a separate pipe to the parent. This line travels
        # even if the result socket fails before the requester reads its first header.
        Base.CoreLogging.with_logger(Base.CoreLogging.SimpleLogger(stderr)) do
            @warn "DynamicObjects: large worker result" worker=getpid() request=id computation=call serialized_bytes=n
        end
    end
    put!(_W_EVENTS, (id, kind, io))
    nothing
end
function _serialized_buffer(x)
    io = IOBuffer()
    Serialization.serialize(io, x)
    seekstart(io)
end

_deserialized(bytes::Vector{UInt8}) = Serialization.deserialize(IOBuffer(bytes))

function _worker_control_loop()
    for msg in _W_CONTROL
        try
            # The application package is loaded after this loop started: its methods are newer.
            Base.invokelatest(_worker_control, Val(first(msg)), Base.tail(msg)...)
        catch err
            @error "DynamicObjects worker: a control message failed" kind = first(msg) exception = (err, catch_backtrace())
        end
    end
end

function _worker_control(::Val{:submit}, id::Int, address, name::Symbol, args, kwargs, is_fresh::Bool,
                         min_level::Int32, mirrored::Bool, scopes, call, warn_bytes, scope_token=nothing)
    # Keep this request's values until its result is ready even if its report
    # closed while the control message was waiting in the worker mailbox.
    scope = if scope_token !== nothing
        parent = lock(() -> get(_WORKER_COMPUTE_SCOPES, scope_token, nothing), _SCOPE_LOCK)
        _new_compute_scope(; parent)
    end
    logger = _ForwardLogger(id, Base.CoreLogging.LogLevel(min_level))
    pinned = _kept_keys(address)
    _pin!(_W_OBJECTS, pinned, 1)
    received = _wait_clock()
    carried = ()
    started = try
        carried = _worker_scope_pairs(scopes)
        ScopedValues.with(carried...) do
            ScopedValues.with_logger(logger) do
                ScopedValues.with(_WORKER_REQUEST => id, _COMPUTE_SCOPE => scope) do
                    o = _resolve(address, _W_OBJECTS)
                    sync!(_retained_object(_root_of(o)))
                    args = _unwire(args, _W_OBJECTS)
                    kwargs = _unwire(kwargs, _W_OBJECTS)
                    received == 0 || _observe_wait!(:worker_send, received)
                    ip = getproperty(o, name)
                    if is_fresh
                        # A fresh call has no cache cell to hold its node: it gets one here, as a
                        # progress-threaded fresh call does, so its tree can be mirrored.
                        node = _default_substatus(o.__status__, o, name, args...; __pending__=true, kwargs...)
                        mirror = mirrored ? _mirror(id, node) : nothing
                        (o, Threads.@spawn(_fresh_in_worker(o, name, args, kwargs, node)), node, mirror)
                    else
                        rv = memoize!(ip, args...; fetch=identity, kwargs...)
                        node = rv isa Pending ? getstatus(ip, args...; kwargs...) : nothing
                        (o, rv, node, mirrored ? _mirror(id, node) : nothing)
                    end
                end
            end
        end
    catch err
        _pin!(_W_OBJECTS, pinned, -1)
        scope === nothing || _close_compute_scope!(scope)
        _push_event!(id, :failed, _remote_failure(err, catch_backtrace()))
        return
    end
    o, handle, node, mirror = started
    node === nothing || lock(() -> _W_NODES[id] = (node, mirror), _W_NODES_LOCK)
    # The carried values stay bound while the result is awaited and sent back, so wait
    # observers record that time in the request's scope.
    ScopedValues.with(carried..., _COMPUTE_SCOPE => scope) do
        errormonitor(Threads.@spawn Base.invokelatest(_worker_finish, id, o, name, args, kwargs,
                                                      is_fresh, handle, mirror, pinned, call, warn_bytes))
    end
    nothing
end

_root_of(o) = (p = get(getfield(o, :cache).seed, :__parent__, nothing); _is_dynamic_object(p) ? _root_of(p) : o)

function _fresh_in_worker(o, name::Symbol, args, kwargs, node)
    try
        v = _fresh_through(property_executor(o, Val(name)), _FreshCompute(o, name, args, kwargs, node), node)
        _finalize_substatus!(node)
        v
    catch err
        _fail_substatus!(node, err)
        rethrow()
    end
end

# Treebars' cross-process mirror: the computation's progress
# tree is followed here and rebuilt under the requester's node.
_mirror(id::Int, node) = nothing
function _mirror(id::Int, node::Treebars.ProgressNode)
    try
        Treebars.mirror_progress(frame -> _push_event!(id, :progress, frame), node)
    catch err
        @error "DynamicObjects worker: the progress tree of a computation cannot be mirrored" exception = (err, catch_backtrace())
        nothing
    end
end

function _worker_finish(id, o, name, args, kwargs, is_fresh, handle, mirror, pinned, call, warn_bytes)
    result_pinned = false
    replying = 0.0
    try
        succeeded = false
        scope = _COMPUTE_SCOPE[]
        payload = try
            result = handle isa Union{Pending,Task} ? fetch(handle) : handle
            replying = _wait_clock()
            value = is_fresh ? _wire_result(result) : _result_payload(o, name, args, kwargs, result)
            result_pinned = scope !== nothing && !is_fresh &&
                _pin_worker_result!(id, scope, o, name, args, kwargs, result)
            succeeded = true
            value
        finally
            # The closing frame (the whole final tree) goes out before the outcome.
            if mirror !== nothing
                close(mirror)
                _push_event!(id, :progress_closed, succeeded ? :done : :failed)
            end
            scope === nothing || _close_compute_scope!(scope)
        end
        _push_event!(id, result_pinned ? :pinned_result : :done, payload, call, warn_bytes)
        replying == 0 || _observe_wait!(:worker_reply, replying)
    catch err
        result_pinned && _release_worker_results!(((id, false),))
        _push_event!(id, :failed, _remote_failure(err, catch_backtrace()))
    finally
        lock(() -> delete!(_W_NODES, id), _W_NODES_LOCK)
        _pin!(_W_OBJECTS, pinned, -1)
    end
end

# A disk-tier value the worker published travels as the path the requester loads; a value
# whose entry is missing (its computation was invalidated mid-flight) travels itself.
struct _OnDisk
    path::String
end
function _result_payload(o, name::Symbol, args, kwargs, value)
    if iscached(o, Val(name), args...; kwargs...) && !_remount_invalidated(o, name)
        path = get_cache_path(o, name, args...; kwargs...)
        get_cache_status(path) === :ready && return _OnDisk(path)
    end
    _wire_result(value)
end
_wire_result(value) = _is_dynamic_object(value) ? _address(value) : value

# A failed computation sends its printout, which the requester's error log shows, and the
# exception itself where it can cross, which the requester's `unwrap_error` returns. So a layer
# above tells its exception types apart the same way with and without a worker.
struct _RemoteFailure
    text::String
    exception::Union{Nothing,Vector{UInt8}}
end

function _remote_failure(err, bt)
    text = _failure_text(err, bt)
    bytes = try
        io = _CappedIO(IOBuffer())
        Serialization.serialize(io, unwrap_error(err))
        take!(io.buffer)
    catch reason
        return _RemoteFailure(_not_carried(text, reason), nothing)
    end
    _RemoteFailure(text, bytes)
end
_not_carried(text, reason) =
    text * "\n\nThe exception itself did not reach the requesting process: " * sprint(showerror, reason)

# Printed with `:limit`, so a large array an exception holds prints its ends and not every
# element: the requester keeps this text with the failure.
_failure_text(err::Base.TaskFailedException, bt) = _failure_text(err.task.exception, err.task.backtrace)
_failure_text(err, bt) = sprint(showerror, err, bt; context=:limit => true)
_failure_text(err::PropertyComputationError, bt) = sprint(showerror, err; context=:limit => true)

# An exception can hold anything: a `BoundsError` its whole array, a `MethodError` its arguments.
# The requester keeps a failure per key until it is retried, so what it is sent has a bound, and
# serializing stops there instead of walking the rest.
const _MAX_CARRIED_BYTES = 2^20

struct _NotCarried <: Exception
    why::String
end
Base.showerror(io::IO, e::_NotCarried) = print(io, e.why)

struct _CappedIO <: IO
    buffer::IOBuffer
end
_room!(io::_CappedIO, n) = position(io.buffer) + n > _MAX_CARRIED_BYTES &&
    throw(_NotCarried("it serializes to more than 1 MiB"))
Base.write(io::_CappedIO, b::UInt8) = (_room!(io, 1); write(io.buffer, b))
Base.unsafe_write(io::_CappedIO, p::Ptr{UInt8}, n::UInt) = (_room!(io, n); unsafe_write(io.buffer, p, n))

# What travels is an address, never an object. A copy of a DO object would be useless to the
# requester, and walking its caches here races this worker's other computations.
Serialization.serialize(::Serialization.Serializer{_CappedIO}, ::PropertyCache) =
    throw(_NotCarried("it holds a DynamicObjects object"))

function _worker_control(verb::Val{:invalidate}, reply::Channel, address, op::Symbol, args...)
    result = try
        _worker_control(verb, address, op, args...)
        nothing
    catch err
        err
    end
    put!(reply, result)
end
function _worker_control(::Val{:invalidate}, address, verb::Symbol, args...)
    o = _resolve_existing(address, _W_OBJECTS)
    o === nothing && return
    _apply_invalidation(Val(verb), o, args...)
end
_apply_invalidation(::Val{:clear_cache!}, o, name::Symbol) = (_invalidate_property!(o, name); nothing)
_apply_invalidation(::Val{:invalidate!}, o, name::Symbol, args, kwargs) =
    (_clear_cache_entry!(o, name, _unwire(args, _W_OBJECTS)...; _unwire(kwargs, _W_OBJECTS)...); nothing)
_apply_invalidation(::Val{:clear_mem_caches!}, o) = (clear_mem_caches!(o); nothing)
_apply_invalidation(::Val{:sync!}, o) = (sync!(o); nothing)

# An interrupt a viewer requested on the requester's node of a computation (`node_id` 1) or,
# through the mirror, on one of its nodes.
function _worker_control(::Val{:interrupt}, id::Int, node_id::Int)
    held = lock(() -> get(_W_NODES, id, nothing), _W_NODES_LOCK)
    held === nothing && return nothing
    node, mirror = held
    mirror === nothing ? Treebars.request_interrupt!(node) : Treebars.request_interrupt!(mirror, node_id)
    nothing
end

# Forwards a worker computation's log records to its requester, whose logger decides.
struct _ForwardLogger <: Base.CoreLogging.AbstractLogger
    id::Int
    min_level::Base.CoreLogging.LogLevel
end
Base.CoreLogging.min_enabled_level(l::_ForwardLogger) = l.min_level
Base.CoreLogging.shouldlog(::_ForwardLogger, level, _module, group, id) = true
Base.CoreLogging.catch_exceptions(::_ForwardLogger) = true
function Base.CoreLogging.handle_message(l::_ForwardLogger, level, message, _module, group, id,
                                         file, line; kwargs...)
    record = (Int32(Base.CoreLogging.LogLevel(level).level), string(message), string(nameof(_module)),
              group isa Symbol ? group : Symbol(string(group)), id isa Symbol ? id : Symbol(string(id)),
              file === nothing ? nothing : string(file), line === nothing ? nothing : Int(line),
              Pair{Symbol,Any}[k => _log_value(v) for (k, v) in kwargs])
    _push_event!(l.id, :log, record)
    nothing
end
_log_value(v::Union{Number,AbstractString,Symbol,Nothing,Missing}) = v
_log_value(v::Exception) = sprint(showerror, v)
_log_value(v::Tuple{Exception,Any}) = sprint(showerror, v...)
_log_value(v) = sprint(show, v; context=:limit => true)

# --- Requesting side ------------------------------------------------------------------------

# Whether any queue has a worker configured: one atomic load gates every forwarding hook.
const _WORKERS_ACTIVE = Threads.Atomic{Bool}(false)
const _WORKERS_EXITING = Threads.Atomic{Bool}(false)

const _WORKER_QUEUES = WeakKeyDict{JobQueue,Nothing}()
const _WORKER_QUEUES_LOCK = ReentrantLock()

function _register_worker_queue!(q)
    lock(_WORKER_QUEUES_LOCK) do
        if isempty(q.conns)
            delete!(_WORKER_QUEUES, q)
        else
            _WORKER_QUEUES[q] = nothing
        end
        _WORKERS_ACTIVE[] = !isempty(_WORKER_QUEUES)
    end
end

# Run `f()` on the actor task and return its value (rethrowing its failure).
function _on_actor(f, conn::_WorkerConn)
    _ensure_actor!(conn)
    reply = Channel{Any}(1)
    put!(conn.ops, (f, reply))
    ok, value = take!(reply)
    ok ? value : throw(value)
end

function _ensure_actor!(conn::_WorkerConn)
    lock(conn.lock) do
        conn.actor === nothing || return
        conn.actor = Threads.nthreads(:interactive) > 0 ?
            Threads.@spawn(:interactive, _actor_loop(conn)) : Threads.@spawn(_actor_loop(conn))
        errormonitor(conn.actor)
    end
    nothing
end

function _actor_loop(conn::_WorkerConn)
    for (f, reply) in conn.ops
        outcome = try
            (true, f())
        catch err
            (false, err)
        end
        put!(reply, outcome)
    end
end

# Keep one wire type for boot, submit, event and control calls. Otherwise
# Malt and the socket serializer specialize on every operation and on the
# application's argument tuple before they can send the first request.
struct _WorkerCall
    operation::Any
    args::Tuple
end
(call::_WorkerCall)() = call.operation(call.args...)

# A Malt call made on the actor (so sends keep their order), waited for here. Malt's worker
# calls `f` from a task that runs in the world it started in, before DynamicObjects and the
# application were loaded there: every call goes through `invokelatest`.
function _remote_fetch(conn::_WorkerConn, w, f, args...)
    call = _WorkerCall(f, args)
    task = _on_actor(() -> Malt.remote_call(Base.invokelatest, w.handle, call), conn)
    try
        fetch(task)
    catch err
        throw(err isa TaskFailedException ? err.task.exception : err)
    end
end
function _remote_do(conn::_WorkerConn, w, f, args...)
    call = _WorkerCall(f, args)
    _on_actor(() -> Malt.remote_do(Base.invokelatest, w.handle, call), conn)
end

_worker_alive(w) = w !== nothing && Malt.isrunning(w.handle)

# The running worker of `q`, spawned first if there is none. A computation's progress node
# `status` shows the wait for the worker to start as a phase, also when another computation or
# `worker_start=:now` started it.
function _ensure_worker!(q, conn::_WorkerConn, status=nothing; eager=nothing)
    while true
        spawning = lock(conn.lock) do
            conn.retired && throw(ComputeAbandoned("the worker was stopped", true))
            eager !== nothing && conn.eager !== eager && return nothing
            _WORKERS_EXITING[] && throw(ComputeAbandoned("worker startup was cancelled", true))
            _worker_alive(conn.worker) && return conn.worker
            if conn.spawning === nothing
                receipt = conn.launch
                conn.spawning = Threads.@spawn _spawn_worker!(q, conn, receipt)
            end
            conn.spawning
        end
        spawning isa Task || return spawning
        try
            w = _waiting_phase(() -> fetch(spawning), status, :starting_worker)
            # Recheck retirement and shutdown after a pending launch was cancelled.
            w === nothing || return w
        catch err
            lock(conn.lock) do
                conn.spawning === spawning && (conn.spawning = nothing)
            end
            throw(err isa TaskFailedException ? err.task.exception : err)
        end
    end
end

const _DYNAMICOBJECTS_PKGID = Base.PkgId(@__MODULE__)

_preload_pkgid(m::Module) = _preload_pkgid(Base.PkgId(Base.moduleroot(m)))
function _preload_pkgid(id::Base.PkgId)
    id.uuid === nothing && throw(ArgumentError("worker_preload needs a loadable package, got $(repr(id))"))
    id
end
_preload_pkgid(x) = throw(ArgumentError("worker_preload entries must be package modules or Base.PkgIds, got $(repr(x))"))
_worker_preload(q) = lock(() -> q.worker_preload, q.lock)

function _worker_exeflags(q, index)
    count, custom = lock(() -> (max(q.workers, 1), q.worker_exeflags), q.lock)
    threads, extra = divrem(Threads.nthreads(:default), count)
    flags = String[c for c in Base.julia_cmd().exec[2:end]]
    project = Base.active_project()
    project === nothing || push!(flags, "--project=" * project)
    # Some Julia versions include the parent hint in julia_cmd(). Normalize it before
    # appending explicit child flags so exactly one effective hint reaches the child.
    if count > 1
        i = findfirst(==("--heap-size-hint"), flags)
        isnothing(i) || deleteat!(flags, i:i+1)
        filter!(f -> !startswith(f, "--heap-size-hint="), flags)
    end
    if custom === nothing || (count > 1 && !any(f -> f == "--threads" ||
            startswith(f, "--threads=") || startswith(f, "-t"), custom))
        push!(flags, "--threads=$(max(1, threads + (index <= extra))),1")
    end
    custom === nothing || append!(flags, custom)
    # julia_cmd() does not carry the heap hint on every supported Julia version.
    # A flag already supplied by Julia or the caller takes precedence.
    hint = Base.JLOptions().heap_size_hint
    if hint != 0 && !any(f -> f == "--heap-size-hint" || startswith(f, "--heap-size-hint="), flags)
        push!(flags, "--heap-size-hint=$(max(1, hint ÷ count))")
    end
    flags
end

function _worker_env()
    sep = Sys.iswindows() ? ";" : ":"
    env = ["JULIA_LOAD_PATH=" * join(LOAD_PATH, sep), "JULIA_DEPOT_PATH=" * join(DEPOT_PATH, sep)]
    haskey(ENV, "OPENBLAS_NUM_THREADS") && push!(env, "OPENBLAS_NUM_THREADS=" * ENV["OPENBLAS_NUM_THREADS"])
    env
end

# Malt registers `atexit(() -> stop(w))` for each worker it starts. That hook waits for the
# worker to exit (asked to, then `SIGTERM`, then `SIGKILL`: up to 50 s), so this process's exit
# waits on the worker, 30 s and more for a stuck one. On Julia 1.10 a `SIGTERM` can also hang
# the exit for good: the signal runs the exit hooks on thread 1's interrupted task, which may
# hold libuv's lock, and a hook that waits then spins on that lock forever (snag
# `worker-executor-6b472ad3`). So the worker's Malt hook is replaced by one that kills the
# worker and returns at once. It kills rather than asks: a stuck worker would never act on a
# request, and once this process is gone nothing is left to follow one up. A worker whose host
# ends without exit hooks (a crash, `SIGKILL`) still exits by itself when the connection closes.
function _exit_without_waiting!(w::Malt.Worker, exiting=_WORKERS_EXITING; protected=false)
    Base.@lock Base._atexit_hooks_lock filter!(f -> !_stops_worker(f, w), Base.atexit_hooks)
    protected || _kill_at_exit!(w.proc, w.proc_pid, exiting)
    w
end

# The exit hook and the task that removes it are named callables rather than closures, so the
# precompile workload can compile them by signature for both process handles: neither can run
# in a workload, which starts no process.
struct _KillAtExit{P} <: Function
    proc::P
    pid::Cint
    exiting::Threads.Atomic{Bool}
end
function (hook::_KillAtExit)()
    # `uv_kill` is a plain `kill` (`TerminateProcess` on Windows) and takes no lock. A child
    # libuv has not reaped keeps its pid, so `process_running` guards against a reused one.
    hook.exiting[] = true
    Base.process_running(hook.proc) && ccall(:uv_kill, Cint, (Cint, Cint), hook.pid, Base.SIGKILL)
    nothing
end

struct _ForgetKillAtExit{P} <: Function
    hook::_KillAtExit{P}
end
function (forget::_ForgetKillAtExit)()
    hook = forget.hook
    wait(hook.proc)
    Base.@lock Base._atexit_hooks_lock filter!(f -> f !== hook, Base.atexit_hooks)
    nothing
end

function _kill_at_exit!(proc, pid, exiting)
    hook = _KillAtExit(proc, Cint(pid), exiting)
    atexit(hook)
    # An eager queue may replace processes throughout the lifetime of the application.
    # `Task` is what `@async` builds, without wrapping the callable in a closure.
    errormonitor(schedule(Task(_ForgetKillAtExit(hook))))
    nothing
end

# Whether the exit hook `f` is Malt's for `w`: a closure of Malt's that holds `w`.
_stops_worker(f, w) = parentmodule(typeof(f)) === Malt && any(i -> getfield(f, i) === w, 1:nfields(f))

const _STDERR_MAX_LINES = 100
const _STDERR_MAX_BYTES = 64 * 1024
const _STDERR_OMITTED = "[earlier worker stderr omitted]\n"

mutable struct _WorkerStderr
    const lock::ReentrantLock
    const lines::Vector{String}
    nbytes::Int             # includes a newline for each line
    omitted::Bool
end
_WorkerStderr() = _WorkerStderr(ReentrantLock(), String[], 0, false)

function _record_stderr!(tail::_WorkerStderr, line::String)
    lock(tail.lock) do
        push!(tail.lines, line)
        tail.nbytes += sizeof(line) + 1
        tail.omitted |= length(tail.lines) > _STDERR_MAX_LINES || tail.nbytes > _STDERR_MAX_BYTES
        budget = _STDERR_MAX_BYTES - (tail.omitted ? sizeof(_STDERR_OMITTED) : 0)
        while length(tail.lines) > _STDERR_MAX_LINES || tail.nbytes - sizeof(first(tail.lines)) - 1 >= budget
            tail.nbytes -= sizeof(popfirst!(tail.lines)) + 1
        end
        # The byte boundary can fall inside the oldest line, even inside a UTF-8 character.
        # Copy its suffix so a single huge line cannot keep its original allocation alive.
        excess = tail.nbytes - budget
        if excess > 0
            oldest = first(tail.lines)
            suffix = String(SubString(oldest, nextind(oldest, excess)))
            tail.lines[1] = suffix
            tail.nbytes -= sizeof(oldest) - sizeof(suffix)
        end
    end
    nothing
end

_stderr_excerpt(tail::_WorkerStderr) = lock(tail.lock) do
    (tail.omitted ? _STDERR_OMITTED : "") * join(tail.lines, '\n')
end

mutable struct _QueueWorker
    const handle::Malt.Worker
    const stderr::_WorkerStderr
    const stderr_task::Task
    const stop_lock::ReentrantLock
    stopped::Bool   # Malt.stop asked this live process to exit; guarded by stop_lock
end

# Print the worker's stdout and stderr on this process's, each line prefixed with
# `[Worker <pid>]: ` as Malt prints it. Malt's own forwarding reads only while the process
# runs, so it drops what a dying worker wrote last: of 200 stderr lines written right before
# a `SIGKILL`, 2 arrived (snag `computeabandoned-90a7dcd7`). These tasks read to the pipe's
# end, so what a worker wrote before it died, a crash report included, is all printed.
function _forward_output!(w::Malt.Worker)
    # The child has its own write handles. Keeping the parent's copies open prevents EOF,
    # leaving eachline waiting forever on a final line without a newline.
    w.stdout isa Pipe && close(w.stdout.in)
    w.stderr isa Pipe && close(w.stderr.in)
    tail = _WorkerStderr()
    w.stdout === nothing || errormonitor(@async _forward_lines(w.stdout, :stdout, w.proc_pid))
    reader = w.stderr === nothing ? (@async nothing) :
        errormonitor(@async _forward_lines(w.stderr, :stderr, w.proc_pid, tail))
    _QueueWorker(w, tail, reader, ReentrantLock(), false)
end
function _forward_lines(pipe, which::Symbol, pid, tail=nothing)
    try
        for line in eachline(pipe)
            tail === nothing || _record_stderr!(tail, line)
            io = which === :stdout ? stdout : stderr   # looked up per line: a redirect applies
            prefix = "[Worker $pid]: "
            get(io, :color, false) === true &&
                (prefix = (which === :stdout ? "\e[34m" : "\e[33m") * "[Worker $pid]:\e[39m ")
            write(io, prefix, line, '\n')
            flush(io)
        end
    finally
        try; close(pipe); catch; end
    end
end

# A process can exit before its stderr task has read the final crash report. A descendant
# holding the pipe open or a blocked console must not keep requests waiting indefinitely.
function _worker_death(w::_QueueWorker, reason)
    summary = reason * ", " * _exit_status(w.handle.proc)
    istaskdone(w.stderr_task) || timedwait(() -> istaskdone(w.stderr_task), 2.0; pollint=0.01)
    ComputeAbandoned(summary, true, _stderr_excerpt(w.stderr))
end

function _inflight_worker_death(w)
    stopped = lock(() -> w.stopped, w.stop_lock)
    cause = stopped ? "was stopped" : "exited while computing it"
    _worker_death(w, "the worker process (pid $(w.handle.proc_pid)) $cause")
end

# Malt 1.5 starts its port wait after run(wait=false). At that point the
# process exists and owns the preload arguments, even on a single Julia thread.
# A port already advertised by the child can be waiting in the pipe when a
# busy parent finally services its timers. Give the reader a turn in that case.
struct _WorkerPortTimeout <: Real
    seconds::Float64
    advertised::String
    conn::_WorkerConn
    submitted::Union{Nothing,Base.Event}
end
function Base.timedwait(connected, timeout::_WorkerPortTimeout; pollint=0.1)
    # Malt registers the new process before it waits for the port. Match the
    # unique launch argument, including when several queues start at once.
    proc = lock(Malt.procs_lock) do
        for process in Malt.__iNtErNaL_running_procs
            process isa Base.Process && timeout.advertised in process.cmd.exec && return process
        end
        nothing  # another concurrent launch can prune an already-exited process
    end
    proc === nothing && return :timed_out
    lock(timeout.conn.lock) do
        if process_running(proc)
            _kill_at_exit!(proc, getpid(proc), _WORKERS_EXITING)
            timeout.conn.connecting = proc
            timeout.conn.retired && kill(proc, Base.SIGKILL)
        end
    end
    timeout.submitted === nothing || notify(timeout.submitted)
    done() = connected() || process_exited(proc)
    result = timedwait(done, timeout.seconds; pollint)
    if result === :timed_out && isfile(timeout.advertised)
        timedwait(done, max(timeout.seconds, pollint); pollint)
    end
    connected() ? :ok : :timed_out
end

# Resolve the source while the package is loaded. Looking up pkgdir from the
# launch task would wait on a caller that already holds Julia's loader lock.
const _WORKER_STARTUP_SOURCE = let path = joinpath(@__DIR__, "worker_startup.jl")
    include_dependency(path)
    read(path, String)
end

function _open_queue_worker(conn, exeflags, preload, submitted)
    env = _worker_env()
    options = (; env, monitor_stdout=false, monitor_stderr=false)
    isempty(preload) && return Malt.Worker(; exeflags, options...)
    mktempdir() do dir
        advertised = joinpath(dir, "listening")
        program = joinpath(dir, "worker_startup.jl")
        write(program, _WORKER_STARTUP_SOURCE)
        push!(exeflags, program, advertised)
        for id in (_DYNAMICOBJECTS_PKGID, preload...)
            push!(exeflags, string(id.uuid), id.name)
        end
        timeout = _WorkerPortTimeout(Malt._default_connect_timeout(), advertised, conn, submitted)
        Malt.Worker(; exeflags, connect_timeout=timeout, options...)
    end
end

function _finish_launch!(conn, receipt=conn.launch)
    receipt === nothing || notify(receipt)
    conn.launch === receipt && (conn.launch = nothing)
end

function _spawn_worker!(q, conn, receipt)
    try
        _start_queue_process!(q, conn, receipt)
    finally
        lock(() -> _finish_launch!(conn, receipt), conn.lock)
    end
end

function _start_queue_process!(q, conn, receipt)
    exeflags = _worker_exeflags(q, conn.index)
    preload = lock(() -> q.worker_start === :now ? q.worker_preload : Base.PkgId[], q.lock)
    spawning = current_task()
    current() = conn.spawning === spawning && !conn.retired && !_WORKERS_EXITING[]
    started = _on_actor(conn) do
        lock(current, conn.lock) || return nothing
        try
            adopted = _adopt_early_worker(q, conn, receipt)
            if adopted !== nothing
                return (_forward_output!(_exit_without_waiting!(adopted; protected=true)), true)
            end
            lock(current, conn.lock) || return nothing
            worker = _open_queue_worker(conn, exeflags, preload, receipt)
            (_forward_output!(_exit_without_waiting!(worker; protected=!isempty(preload))), !isempty(preload))
        catch
            lock(conn.lock) do
                conn.connecting === nothing || kill(conn.connecting, Base.SIGKILL)
            end
            rethrow()
        finally
            lock(() -> conn.connecting = nothing, conn.lock)
        end
    end
    started === nothing && return nothing
    w, boot_initialized = started
    try
        initializing = lock(conn.lock) do
            current() || return false
            conn.starting_worker = w
            true
        end
        if !initializing
            _stop_process(conn, w)
            return nothing
        end
        info = if !boot_initialized
            id = _DYNAMICOBJECTS_PKGID
            load = :(Base.require(Base.PkgId(Base.UUID($(string(id.uuid))), $(id.name))); nothing)
            fetch(_on_actor(() -> Malt.remote_eval(w.handle, load), conn))
            _remote_fetch(conn, w, _worker_init!)
        else
            _remote_fetch(conn, w, _worker_boot_info)
        end
        published = lock(conn.lock) do
            current() || return false
            empty!(conn.recent_roots)
            conn.worker = w
            conn.starting_worker = nothing
            conn.spawning = nothing
            conn.pid = info.pid
            conn.started_at = time()
            conn.last_message_at = NaN
            union!(empty!(conn.loaded), info.loaded)
            notify(conn.changed)
            true
        end
        if !published
            _stop_process(conn, w)
            return nothing
        end
        _on_actor(() -> errormonitor(@async _event_pump(conn, w)), conn)
    catch err
        _stop_process(conn, w)
        cancelled = lock(conn.lock) do
            conn.starting_worker === w && (conn.starting_worker = nothing)
            !current() && conn.worker !== w
        end
        cancelled && return nothing
        (err isa TaskFailedException ? err.task.exception : err) isa Malt.TerminatedWorkerException ||
            rethrow()
        throw(_worker_death(w, "the worker process could not be started: the worker process (pid $(w.handle.proc_pid)) exited during its start-up"))
    end
    w
end

# A late exit from an old process must only abandon its own requests.
function _detach_worker!(conn, w)
    if conn.worker === w
        conn.worker = nothing
        notify(conn.changed)
    end
end

# Only the last piece delivers an event (and transfers ownership of a result pin).
function _deliver_worker_events!(conn, w, batch)
    orphaned = nothing
    conn.last_message_at = time()
    for (id, kind, offset, total, bytes) in batch
        req = get(conn.inflight, id, nothing)
        complete = offset + length(bytes) == total
        if req !== nothing && req.worker === w && !req.settled
            req.receiving = complete ? nothing : (kind, total)
            req.settled = complete && kind in (:done, :pinned_result, :failed)
            put!(req.events, (complete ? kind : :fragment, (offset, total, bytes)))
        elseif complete && kind === :pinned_result
            orphaned === nothing && (orphaned = Tuple{Int,Bool}[])
            push!(orphaned, (id, false))
        end
    end
    orphaned
end

# Assemble on the requesting task. Allocating a large value can fail there
# without stopping the shared pump or disturbing another request. `arrived`, when given,
# is set to the `time()` the returned event's first piece was taken.
function _take_worker_event(events, arrived::Union{Nothing,Base.RefValue{Float64}}=nothing)
    partial = nothing
    while true
        kind, payload = take!(events)
        kind === :abandoned && return kind, payload
        offset, total, bytes = payload
        offset == 0 && arrived !== nothing && (arrived[] = time())
        length(bytes) == total && return kind, bytes
        offset == 0 && (partial = Vector{UInt8}(undef, total))
        copyto!(partial, offset + 1, bytes, 1, length(bytes))
        kind === :fragment || return kind, partial
    end
end

# Deliver the worker's events to their requests until the worker exits; then fail every
# request still in flight with `ComputeAbandoned`.
function _event_pump(conn::_WorkerConn, w)
    failure = nothing
    while true
        batch = try
            fetch(Malt.remote_call(Base.invokelatest, w.handle, _WorkerCall(_worker_take_events, ())))
        catch err
            err = err isa TaskFailedException ? err.task.exception : err
            failure = err isa Malt.TerminatedWorkerException ?
                _inflight_worker_death(w) :
                ComputeAbandoned("the connection to the worker process failed: " * sprint(showerror, err), true)
            break
        end
        orphaned = lock(conn.lock) do
            _deliver_worker_events!(conn, w, batch)
        end
        orphaned === nothing || _on_live_worker!(conn, w, _release_worker_results!, orphaned)
    end
    _abandon_inflight!(conn, w, failure)
end

function _abandon_inflight!(conn::_WorkerConn, w, failure::ComputeAbandoned)
    lost = lock(conn.lock) do
        _detach_worker!(conn, w)
        calls = Tuple{Int,String,Union{Nothing,Tuple{Symbol,Int}}}[]
        for req in values(conn.inflight)
            # Names the worker: `_submit!` may send `req` on to a fresh one before it is read.
            req.worker === w && !req.settled || continue
            push!(calls, (req.id, req.call, req.receiving))
            req.settled = true
            put!(req.events, (:abandoned, (w, failure)))
        end
        calls
    end
    for (id, call, receiving) in lost
        event, bytes = something(receiving, (:unknown, :unknown))
        @warn "DynamicObjects: worker disconnected with a request in flight" worker=w.handle.proc_pid request=id computation=call event serialized_bytes=bytes reason=failure.reason
    end
    _malt_stop_quietly(conn, w)
    nothing
end

# Stop `w` through its own process handle: asked to exit, then `SIGTERM`, then `SIGKILL`. A
# stuck worker never runs the exit it is asked for, so the signals follow within seconds.
function _stop_process(conn, w)
    _on_actor(conn) do
        # The event pump can observe death before Malt.stop returns. Let it see the
        # outcome of this stop, including false if the process had already exited.
        lock(w.stop_lock) do
            stopped = Malt.stop(w.handle; exit_timeout=3.0, term_timeout=3.0)
            w.stopped |= stopped
            stopped
        end
    end
end

# How a worker process ended, for the reasons its computations fail with: the signal that
# killed it, or its exit code. A memory killer's or `kill -9`'s `SIGKILL`, a crash's `SIGSEGV`
# and an orderly exit all reach this process as the same `Malt.TerminatedWorkerException`;
# only the process handle tells them apart (snag `computeabandoned-90a7dcd7`). A killed
# process has exit code 0, so the signal is read first. Malt reports a worker dead once
# `process_running(proc)` is false, so the wait returns at once there. libuv's exit callback
# sets `exitcode` before `termsignal`, under the I/O lock, so taking that lock makes both
# visible on this thread.
function _exit_status(proc; timeout::Real=5.0)
    timedwait(() -> process_exited(proc), timeout; pollint=0.01) === :ok ||
        return "with an unknown exit status"
    if proc isa Base.Process
        Base.iolock_begin(); Base.iolock_end()
    elseif hasproperty(proc, :status_known) && !proc.status_known
        return "with an unknown exit status"
    end
    signal = proc.termsignal
    signal == 0 && return "with exit code $(proc.exitcode)"
    name = get(_SIGNAL_NAMES, signal, nothing)
    "killed by signal $signal" * (name === nothing ? "" : " ($name)")
end

# The signals whose numbers Linux and macOS share, and `SIGBUS`, whose number they do not.
const _SIGNAL_NAMES = let names = Dict(1 => "SIGHUP", 2 => "SIGINT", 3 => "SIGQUIT",
        4 => "SIGILL", 5 => "SIGTRAP", 6 => "SIGABRT", 8 => "SIGFPE", 9 => "SIGKILL",
        11 => "SIGSEGV", 13 => "SIGPIPE", 14 => "SIGALRM", 15 => "SIGTERM")
    Sys.islinux() && (names[7] = "SIGBUS")
    Sys.isbsd() && (names[10] = "SIGBUS")
    names
end

_malt_stop_quietly(conn, w) = try
    _worker_alive(w) && _stop_process(conn, w)
catch
end

# Load the packages `ids` in worker `w`, those it has not loaded yet, shown on the
# computation's progress node `status` as a phase naming them. `conn.loaded` then records
# everything `w` has loaded, dependencies included, so a later computation naming one of them
# neither asks again nor shows a phase.
function _ensure_packages!(conn::_WorkerConn, w, ids, status=nothing)
    missing = lock(() -> setdiff(ids, conn.loaded), conn.lock)
    isempty(missing) && return
    names = join(sort!([id.name for id in missing]), ", ")
    loaded = _waiting_phase(status, :loading_packages; packages=names) do
        _remote_fetch(conn, w, _worker_require, collect(missing))
    end
    lock(conn.lock) do
        conn.worker === w && union!(conn.loaded, missing, loaded)
    end
    nothing
end

# A step a computation sent to the worker waits on before the worker runs it (the worker
# process starting, packages loading), shown on the computation's progress node `status` as a
# phase of its own and kept there once done, as the computation's own `@progress "…"` phases
# are. The replica of the worker's tree leaves it in place (it rebuilds only the children that
# come from the worker). Its words are a note from `progress_notes`, so each page writes them
# in its own language; a page renders a leaf node's note exactly as it renders a label.
#
# While a computation's send is observed (`_WORKER_SEND`), the wait is reported as
# `:worker_start` and kept out of the send's own stretches (`_SendClock`).
function _waiting_phase(f, status, note::Symbol; values...)
    clock = _WAITS_OBSERVED[] ? _WORKER_SEND[] : nothing
    clock === nothing && return _show_waiting_phase(f, status, note; values...)
    started = time()
    clock.waited == 0 && (clock.waited = started)
    try
        _show_waiting_phase(f, status, note; values...)
    finally
        ended = time()
        _observe_wait!(:worker_start, started, ended)
        clock.resumed = ended
    end
end
function _show_waiting_phase(f, status, note::Symbol; values...)
    status isa Treebars.ProgressNode || return f()
    Treebars.with_progress(status; description="") do phase
        Treebars.update_progress!(phase, progress_notes(note; values...))
        f()
    end
end

# The observed send of a computation to a worker that the current task is making (`nothing`
# when its send is not observed): it began at `started`; a wait for the worker to start or
# load packages (`_waiting_phase`) first began at `waited` (0.0 for none), and the last one
# ended at `resumed`. Its `:worker_send` stretches are the time before and after those waits.
mutable struct _SendClock
    const started::Float64
    waited::Float64
    resumed::Float64
end
_SendClock(started::Float64) = _SendClock(started, 0.0, started)
const _WORKER_SEND = ScopedValues.ScopedValue{Union{Nothing,_SendClock}}(nothing)

function _report_send!(clock::_SendClock)
    clock.waited == 0 || _observe_wait!(:worker_send, clock.started, clock.waited)
    _observe_wait!(:worker_send, clock.resumed)
end

# Whether this process sends `item`'s work to the worker of `q`.
_worker_bound(q, item) = q.workers > 0 && _worker_compute(item.work) !== nothing

# The `(o, name, args, kwargs)` a queued work item computes, or `nothing` when it is not a
# property computation the worker can run.
_worker_compute(work) = nothing
function _worker_compute(d::DeferredCompute)
    f = d.f
    f isa _Settling && f.local_value === nothing || return nothing
    _is_dynamic_object(f.o) || return nothing
    (f.o, f.name, f.args, f.kwargs)
end
function _worker_compute(c::QueuedCall)
    f = c.f
    f isa _FreshCompute || return nothing
    (f.o, f.name, f.args, f.kwargs)
end

# Properties kept in this process because their body reads the request: one warning each.
const _KEPT_LOCAL = Set{Tuple{Type,Symbol}}()
const _KEPT_LOCAL_LOCK = ReentrantLock()

function _reads_request(o, name::Symbol)
    T = typeof(o)
    name in dependents(T, :__req__) || return false
    first_time = lock(_KEPT_LOCAL_LOCK) do
        (T, name) in _KEPT_LOCAL ? false : (push!(_KEPT_LOCAL, (T, name)); true)
    end
    first_time && @warn("DynamicObjects: `$(name)` of `$(nameof(T))` reads the request " *
        "(`__req__`), so its computations stay in this process instead of the worker. Pass what " *
        "it needs from the request as arguments to move it to the worker.")
    true
end

# Run an admitted item: in the worker when it is bound there, else here.
function _run_item(q, item)
    if ccall(:jl_generating_output, Cint, ()) != 0 && q.workers == 0
        local_call = _worker_compute(item.work)
        if local_call !== nothing
            remote = _WorkerCompute(q, local_call, item.work isa QueuedCall, :pending)
            status_type = typeof(_queued_status(item.work))
            precompile(run!, (typeof(remote), typeof(item.work)))
            precompile(remote, (status_type,))
            if remote.is_fresh
                precompile(_fresh_in_worker, (map(typeof, local_call)..., status_type))
            end
        end
    end
    compute = q.workers > 0 ? _worker_compute(item.work) : nothing
    (compute === nothing || _reads_request(compute[1], compute[2])) && return run!(item.work)
    run!(_WorkerCompute(q, compute, item.work isa QueuedCall, :pending), item.work)
end

mutable struct _WorkerCompute{Q,C}
    queue::Q
    compute::C
    is_fresh::Bool
    progress_outcome::Symbol
end
(f::_WorkerCompute)(status) = _compute_in_worker(f, f.compute..., status)

# Serialize selection and reservation so two simultaneous cold calls see each other's
# assignments before either has a PID. Transport and package loading stay off q.lock.
function _reserve_worker!(q, root, call)
    lock(q.lock) do
        isempty(q.conns) && throw(ComputeAbandoned("queue workers were disabled", true))
        conn = argmin(q.conns) do c
            lock(c.lock) do
                live = _worker_alive(c.worker)
                (length(c.inflight), !(live && root in c.recent_roots), !live)
            end
        end
        _cancel_idle!(conn)
        req = lock(conn.lock) do
            conn.next_id += 1
            r = _RemoteRequest(conn.next_id, call)
            conn.inflight[r.id] = r
            r
        end
        conn, req, q.worker_reply_warn_bytes
    end
end

# Keep the same small call label on both sides. Avoid walking a collection or
# invoking application-defined show methods just to submit a computation.
function _worker_arg(v)
    if v isa Union{String,Symbol}
        s = String(v)
        short = ncodeunits(s) > 48 ? _truncate_codeunits(s, 48) * "…" : s
        return v isa Symbol && short === s ? repr(v) : repr(short)
    elseif v isa Array
        return string(nameof(typeof(v)), size(v))
    elseif v isa Union{Nothing,Missing,Char,Bool,Base.BitInteger,Float16,Float32,Float64}
        return repr(v)
    end
    string(nameof(typeof(v)))
end

function _worker_call(o, name, args, kwargs)
    pos = [_worker_arg(v) for v in Iterators.take(args, 4)]
    kw = [string(k, "=", _worker_arg(v)) for (k, v) in Iterators.take(pairs(kwargs), 4)]
    length(args) > 4 && push!(pos, "…")
    length(kwargs) > 4 && push!(kw, "…")
    string(nameof(typeof(o)), ".", name, "(", join(pos, ", "),
           isempty(kw) ? "" : "; " * join(kw, ", "), ")")
end

function _compute_in_worker(f::_WorkerCompute, o, name::Symbol, args::Tuple, kwargs::NamedTuple, status)
    sending = _wait_clock()
    q, is_fresh = f.queue, f.is_fresh
    guard = _COMPUTE_SCOPE[] === nothing || is_fresh ? nothing : _publish_guard()
    address, wired_args, wired_kwargs = try
        _address(o), _wire(args), _wire(kwargs)
    catch err
        err isa _NotAddressable || rethrow()
        throw(PropertyComputationError(string(nameof(typeof(o))), name, args, Tuple(pairs(kwargs)),
            (ArgumentError("DynamicObjects cannot send `$(name)` to the worker process: " * err.msg), nothing)))
    end
    packages = _packages!(_packages!(_packages!(Set{Base.PkgId}(), address), wired_args), wired_kwargs)
    scopes = try
        _capture_worker_scopes!(packages)
    catch err
        throw(PropertyComputationError(string(nameof(typeof(o))), name, args, Tuple(pairs(kwargs)),
            (err, catch_backtrace())))
    end
    min_level = Int32(Base.CoreLogging.min_enabled_level(ScopedValues.current_logger()).level)
    root = first(_kept_keys(address))
    call = _worker_call(o, name, args, kwargs)
    conn, req, warn_bytes = _reserve_worker!(q, root, call)
    interrupter = nothing
    # Observed (`observe_waits!`): the send's clock, and when the reply's first piece arrived.
    send = sending == 0 ? nothing : _SendClock(sending)
    reply = sending == 0 ? nothing : Ref(0.0)
    try
        submit() = _submit!(q, conn, req, root, o, name, args, kwargs, packages,
                            (req.id, address, name, wired_args, wired_kwargs, is_fresh, min_level,
                             _mirrorable(status), scopes, call, warn_bytes), status)
        w, pid = send === nothing ? submit() : ScopedValues.with(submit, _WORKER_SEND => send)
        send === nothing || _report_send!(send)
        lock(conn.lock) do
            if conn.worker === w
                filter!(!isequal(root), conn.recent_roots)
                push!(conn.recent_roots, root)
                length(conn.recent_roots) > _WORKER_KEEP && popfirst!(conn.recent_roots)
            end
        end
        replica = _replica(status, conn, w, req.id)
        interrupter = replica === nothing ? _forward_interrupts(conn, w, req.id, status) : replica
        while true
            kind, payload = _take_worker_event(req.events, reply)
            if kind === :progress
                replica === nothing || Treebars.apply_frame!(replica, _deserialized(payload))
            elseif kind === :progress_closed
                # Keep the worker's final timestamps. A subsequent local failure
                # (for example, loading its disk result) still fails this node.
                replica === nothing || (f.progress_outcome = _deserialized(payload))
            elseif kind === :log
                _emit_log(_deserialized(payload), pid)
            elseif kind === :message
                _deliver_requester_message(_deserialized(payload)...)
            elseif kind === :done || kind === :pinned_result
                value = try
                    wire = _deserialized(payload)
                    wire isa _Address && (wire = _resolve(wire, _requester_objects(o)))
                    # A published entry is loaded next, reported as a disk load of its own.
                    reply === nothing || _observe_wait!(:worker_reply, reply[])
                    if wire isa _OnDisk
                        result = _load_published(o, name, args, kwargs, status, wire.path)
                        _memo_retention_enabled() && _record_memo_disk!(_publish_guard(), o, name, args, kwargs, wire.path)
                        result
                    else
                        wire
                    end
                catch
                    kind === :pinned_result && _on_live_worker!(conn, w, _release_worker_results!, [(req.id, false)])
                    rethrow()
                end
                if kind === :pinned_result
                    _attach_worker_result!(_WorkerResultPin(conn, w, req.id), guard)
                end
                return value
            elseif kind === :failed
                _throw_remote(o, name, args, kwargs, pid, _deserialized(payload))
            elseif kind === :abandoned
                gone, failure = payload
                # The worker died while `req` was being sent to it, and `_submit!` sent it on
                # to a fresh one: that one computes it, so keep receiving its events. Failing
                # here left it computing for nobody, its log records, messages and value
                # dropped, and a retry joined it there (snag `worker-log-recor-d660d227`).
                lock(() -> req.worker !== gone, conn.lock) && continue
                throw(failure)
            end
        end
    finally
        try
            interrupter === nothing || close(interrupter)
        finally
            # A renderer or message handler can fail before it reads the final
            # event. Dispose of a pin already delivered to its request here.
            # A later event finds no request and is handled by the event pump.
            unread_pin = lock(conn.lock) do
                delete!(conn.inflight, req.id)
                while isready(req.events)
                    first(take!(req.events)) === :pinned_result && return true
                end
                false
            end
            unread_pin && _on_live_worker!(conn, req.worker, _release_worker_results!, [(req.id, false)])
            lock(() -> _schedule_idle!(q, conn), q.lock)
        end
    end
end

# Send `req` to the worker, starting one first if none runs. A worker found dead at the send
# (it exited before this process noticed, or while the send waited on it) is replaced once:
# nothing it ran survives it. Its exit still reaches `req` from the event pump as
# `:abandoned`, naming it, which `_compute_in_worker` then ignores. Starting a worker and
# loading packages show as phases on the computation's progress node `status`.
function _submit!(q, conn, req::_RemoteRequest, root, o, name, args, kwargs, packages, message, status=nothing)
    for attempt in 1:2
        w = try
            _ensure_worker!(q, conn, status)
        catch err
            err isa ComputeAbandoned && rethrow()
            throw(ComputeAbandoned("the worker process could not be started: " * sprint(showerror, err), true))
        end
        lock(conn.lock) do
            req.worker = w
            req.receiving = nothing
            req.settled = false
        end
        try
            _ensure_packages!(conn, w, union(_worker_preload(q), packages), status)
            _wait_for_invalidation(root)
            _remote_fetch(conn, w, _worker_submit, message..., _worker_scope_token(q, conn, w))
            _start_worker_soon!(q, conn)
            return w, w.handle.proc_pid
        catch err
            if err isa Malt.TerminatedWorkerException
                lock(() -> _detach_worker!(conn, w), conn.lock)
                attempt == 1 && continue
                throw(_worker_death(w, "the worker process (pid $(w.handle.proc_pid)) exited before it started"))
            end
            _throw_remote(o, name, args, kwargs, w.handle.proc_pid,
                          err isa Malt.RemoteException ? err.message : sprint(showerror, err))
        end
    end
end

# A DO object a worker computation returned is rebuilt here from its address, starting at the
# requesting object's own root when the address starts there, so it is the object this
# process already holds (`root.child(k)` is the memoized child of this root).
function _requester_objects(o)
    root = _retained_object(_root_of(o))
    (; lock=ReentrantLock(), dict=Dict{Any,Any}((typeof(root), _root_address(root).digest) => root))
end

_throw_remote(o, name, args, kwargs, pid, failure) =
    throw(PropertyComputationError(string(nameof(typeof(o))), name, args, Tuple(pairs(kwargs)),
        (_remote_error(pid, failure), nothing)))

_remote_error(pid, text::AbstractString) = RemoteComputationError(pid, text)
function _remote_error(pid, failure::_RemoteFailure)
    failure.exception === nothing && return RemoteComputationError(pid, failure.text)
    exception = try
        _deserialized(failure.exception)
    catch reason    # for one, its type comes from a package this process has not loaded
        return RemoteComputationError(pid, _not_carried(failure.text, reason))
    end
    RemoteComputationError(pid, failure.text, _in_this_process(exception))
end

# A `MethodError` records the world it happened in. That is another process's count here, and
# would make it print a matching method as too new.
_in_this_process(exception) = exception
_in_this_process(e::MethodError) = MethodError(e.f, e.args)

# Whether the worker's progress tree can be rebuilt under the requester's node `status`.
_mirrorable(status) = status isa Treebars.ProgressNode{<:Treebars.StateProgress}

# The replica of the worker's progress tree under the requester's node `status`; a viewer's
# Stop on it reaches the worker's node.
function _replica(status, conn, w, id)
    _mirrorable(status) || return nothing
    Treebars.progress_replica(status; on_interrupt = node_id -> try
        _remote_do(conn, w, _worker_interrupt, id, Int(node_id))
    catch
    end)
end

# Without a mirror: forward an interrupt requested on the requester's node of the computation
# to the worker's node, once.
function _forward_interrupts(conn, w, id, status)
    status isa Treebars.ProgressNode || return nothing
    Timer(0.1; interval=0.1) do t
        Treebars.interrupt_requested(status) || return
        close(t)
        try
            _remote_do(conn, w, _worker_interrupt, id)
        catch
        end
    end
end

# The worker published `name`'s disk entry: load it here, as the disk branch of
# `_computeproperty` would.
function _load_published(o, name::Symbol, args, kwargs, status, worker_path::String)
    loading = _wait_clock()
    vname = Val(name)
    value = try
        path = get_cache_path(o, name, args...; kwargs...)
        path == worker_path || error("the worker published `$(name)` at $(worker_path), but this " *
            "process reads it at $(path): the two processes do not agree on the cache location")
        get_cache_status(path) === :ready || error("the worker published `$(name)` at $(path), " *
            "but the entry is gone (invalidated meanwhile?)")
        _report_disk_load!(status, path, filesize(path))
        load(_disk_format(o, vname), path, _disk_eltype(o, vname))
    finally
        loading == 0 || _observe_wait!(:disk_load, loading)
    end
    isempty(args) || _record_accessed_key(o, name, args, kwargs)
    value
end

# Re-emit a forwarded log record through the requester's logger.
function _emit_log(record, pid)
    level, message, modname, group, id, file, line, kwargs = record
    logger = ScopedValues.current_logger()
    lvl = Base.CoreLogging.LogLevel(level)
    lvl < Base.CoreLogging.min_enabled_level(logger) && return
    mod = something(_loaded_module(modname), @__MODULE__)
    Base.CoreLogging.shouldlog(logger, lvl, mod, group, id) || return
    Base.CoreLogging.handle_message(logger, lvl, message, mod, group, id, file, line;
                                    kwargs..., worker=pid)
    nothing
end
function _loaded_module(name::AbstractString)
    for m in Base.loaded_modules_array()
        string(nameof(m)) == name && return m
    end
    nothing
end

# --- Invalidation forwarding ------------------------------------------------------------------

# An invalidation retracts requester latches before it reaches the workers. A waiter
# can immediately acquire a replacement latch. Hold its submission until all copies
# of that root have seen the invalidation, without holding a queue or cache lock.
const _INVALIDATIONS = Dict{Any,Int}()
const _INVALIDATION_CHANGED = Threads.Condition()
const _INSIDE_INVALIDATION = ScopedValues.ScopedValue(false)

function _with_worker_invalidation(f, o)
    address = _invalidation_address(o)
    isnothing(address) && return f(nothing)
    root = first(_kept_keys(address))
    lock(_INVALIDATION_CHANGED) do
        _INVALIDATIONS[root] = get(_INVALIDATIONS, root, 0) + 1
    end
    try
        ScopedValues.with(() -> f(address), _INSIDE_INVALIDATION => true)
    finally
        lock(_INVALIDATION_CHANGED) do
            if (_INVALIDATIONS[root] -= 1) == 0
                delete!(_INVALIDATIONS, root)
                notify(_INVALIDATION_CHANGED; all=true)
            end
        end
    end
end

function _wait_for_invalidation(root)
    # Resolving a cache path inside an invalidation may itself request a property.
    _INSIDE_INVALIDATION[] && return
    lock(_INVALIDATION_CHANGED) do
        while haskey(_INVALIDATIONS, root)
            wait(_INVALIDATION_CHANGED)
        end
    end
end

# Forward an invalidation of `o` to the worker, which applies it to the object it holds at the
# same address (and ignores it when it holds none). `address` is computed by the caller
# before it invalidates, while `o` is still held by its parent.
function _forward_invalidation(address, verb::Symbol, args...)
    address === nothing && return nothing
    conns = _live_connections()
    for (conn, w) in conns
        try
            if length(conns) == 1
                _remote_do(conn, w, _worker_invalidate, address, verb, args...)
            else
                _remote_fetch(conn, w, _worker_invalidate_wait, address, verb, args...)
            end
        catch err
            _worker_alive(w) && rethrow()
        end
    end
    nothing
end

# Forward the invalidation of one indexed entry.
function _forward_entry_invalidation(address, name::Symbol, indices::Tuple, kwargs::NamedTuple)
    address === nothing && return nothing
    wired = try
        (_wire(indices), _wire(kwargs))
    catch
        return nothing
    end
    _forward_invalidation(address, :invalidate!, name, wired...)
end

function _live_connections()
    queues = lock(_WORKER_QUEUES_LOCK) do
        # Iterate the WeakKeyDict directly. Its keys view can count a queue
        # that GC has cleared, leaving an unassigned slot in the snapshot.
        JobQueue[q for (q, _) in _WORKER_QUEUES]
    end
    # Configuration takes the queue lock before the registry lock.
    _live_connections(queues)
end

function _live_connections(queues)
    live = Tuple{_WorkerConn,_QueueWorker}[]
    for q in queues
        lock(q.lock) do
            for conn in q.conns
                w = lock(() -> conn.worker, conn.lock)
                _worker_alive(w) && push!(live, (conn, w))
            end
        end
    end
    live
end

# The address an invalidation of `o` forwards to, or `nothing` (no worker, or the worker
# cannot hold `o`).
function _invalidation_address(o)
    _WORKERS_ACTIVE[] || return nothing
    _is_dynamic_object(o) || return nothing
    isempty(_live_connections()) && return nothing
    try
        _address(o; strict=true)
    catch err
        err isa _NotAddressable || @debug "DynamicObjects: no worker address for an invalidation" exception = err
        nothing
    end
end

"""
    prune_worker_mem_caches!(keep, root; queue=DynamicObjects.job_queue())

Prune each live worker's copy of `root` and return the summed counts `(; objects, kept, evicted)`. A stopped worker
or absent root returns zero counts. This never starts a worker or builds the
object. The predicate travels to the worker and executes there; use a callable
available in its environment, such as `Returns(false)` or an application
package function. Predicate and transport failures are reported to the caller.
To prune the calling process as well, call [`prune_mem_caches!`](@ref) there.
"""
function prune_worker_mem_caches!(keep, root; queue=job_queue())
    _is_dynamic_object(root) || throw(ArgumentError("expected a @dynamicstruct root"))
    live = lock(queue.lock) do
        pairs = _live_connections((queue,))
        foreach(pair -> _hold_worker!(queue, first(pair)), pairs)
        pairs
    end
    counts = (objects=0, kept=0, evicted=0)
    isempty(live) && return counts
    try
        address = _address(root; strict=true)
        packages = _packages!(_packages!(Set{Base.PkgId}(), address), keep)
        for (conn, w) in live
            _ensure_packages!(conn, w, packages)
            part = _remote_fetch(conn, w, _prune_worker_root!, keep, address)
            counts = map(+, counts, part)
        end
        counts
    finally
        foreach(pair -> _release_worker!(queue, first(pair)), live)
    end
end

function _prune_worker_root!(keep, address)
    root = _resolve_existing(address, _W_OBJECTS)
    root === nothing && return (objects=0, kept=0, evicted=0)
    prune_mem_caches!(keep, root)
end

# --- Status and control -------------------------------------------------------------------------

function memo_retention_stats(q::JobQueue)
    conns = lock(() -> copy(q.conns), q.lock)
    workers = map(conns) do conn
        w = lock(() -> conn.worker, conn.lock)
        _on_live_worker!(conn, w, memo_retention_stats)
    end
    requester = memo_retention_stats()
    length(workers) > 1 && return (; requester, workers)
    (; requester, worker=isempty(workers) ? nothing : only(workers))
end

"""
    DynamicObjects.worker_status(q=job_queue()) -> NamedTuple

For zero or one worker, returns `(; workers, running, pid, started_at, in_flight,
last_message_at)`. For a pool, `running` reports whether any process is up and `in_flight`
counts all assigned requests, including startup. The process-specific fields are `nothing`.
The additional `processes` vector gives each slot's `pid`, `running`, `started_at`,
`last_message_at` and `in_flight`, in slot order. Timestamps are seconds since the epoch.
"""
function worker_status(q=job_queue())
    lock(q.lock) do
        processes = map(q.conns) do conn
            lock(conn.lock) do
                running = _worker_alive(conn.worker)
                (; running, pid=running ? conn.pid : nothing, started_at=running ? conn.started_at : nothing,
                   in_flight=length(conn.inflight), last_message_at=running && !isnan(conn.last_message_at) ?
                       conn.last_message_at : nothing)
            end
        end
        n = length(processes)
        n == 1 && return (; workers=n, only(processes)...)
        summary = (; workers=n, running=any(p -> p.running, processes), pid=nothing, started_at=nothing,
                   in_flight=sum(p -> p.in_flight, processes; init=0), last_message_at=nothing)
        n == 0 ? summary : (; summary..., processes)
    end
end

"""
    DynamicObjects.restart_worker!(q=job_queue(); pid=nothing) -> NamedTuple

Stop the process with the observed `pid`, failing its requests with [`ComputeAbandoned`](@ref).
For work running on that process, the reason says `was stopped` followed by its exit code or signal.
A replacement starts on demand, or immediately under `worker_start=:now`. A pool requires
an explicit PID from `worker_status().processes`. A PID that has already exited leaves its
replacement alone. With zero or one worker the argument can be omitted. Returns
[`worker_status`](@ref DynamicObjects.worker_status).
"""
function restart_worker!(q=job_queue(); pid=nothing)
    old, eager = lock(q.lock) do
        if isnothing(pid)
            isempty(q.conns) && return (nothing, nothing)
            length(q.conns) == 1 || throw(ArgumentError("select a worker by pid"))
        elseif !(pid isa Integer && pid > 0)
            throw(ArgumentError("pid must be a positive process ID"))
        end
        for conn in q.conns
            matched = lock(conn.lock) do
                if pid === nothing || (_worker_alive(conn.worker) && conn.pid == pid)
                    _retire_connection!(conn)
                    true
                else
                    false
                end
            end
            if matched
                replacement = _WorkerConn(conn.index)
                q.conns[conn.index] = replacement
                return conn, q.worker_start === :now ? replacement : nothing
            end
        end
        nothing, nothing
    end
    old === nothing || _stop_worker!(old)
    eager === nothing || _start_worker_soon!(q, eager)
    worker_status(q)
end

# Timer identity and slot membership are protected by the queue lock. Swap out an idle
# connection before stopping it, so a new request can never be sent to the retiring one.
function _cancel_idle!(conn)
    conn.idle_timer === nothing || close(conn.idle_timer)
    conn.idle_timer = nothing
end

function _retire_connection!(conn)
    _cancel_idle!(conn)
    lock(conn.lock) do
        conn.retired = true
        conn.eager = nothing
        _finish_launch!(conn)
        notify(conn.changed)
    end
end

function _schedule_idle!(q, conn)
    _cancel_idle!(conn)
    (conn.index == 1 || conn.holds > 0) && return
    worker = lock(() -> !conn.retired && isempty(conn.inflight) ? conn.worker : nothing, conn.lock)
    _worker_alive(worker) && isfinite(q.worker_idle_timeout) || return
    conn.idle_timer = Timer(q.worker_idle_timeout) do timer
        retired = lock(q.lock) do
            conn.idle_timer === timer || return false
            lock(() -> conn.worker === worker && _worker_alive(worker), conn.lock) || return false
            _retire_connection!(conn)
            q.conns[conn.index] = _WorkerConn(conn.index)
            true
        end
        retired && _stop_worker!(conn)
    end
end

function _stop_worker!(conn)
    w, starting, spawning = lock(conn.lock) do
        conn.connecting === nothing || kill(conn.connecting, Base.SIGKILL)
        conn.worker, conn.starting_worker, conn.spawning
    end
    try
        starting === nothing || _stop_process(conn, starting)
        if w !== nothing
            _stop_process(conn, w)
            _abandon_inflight!(conn, w, _inflight_worker_death(w))
        end
    finally
        if spawning === nothing
            close(conn.ops)
        else
            # A launch queued on the actor or still constructing a Malt worker must
            # finish discarding its process before its actor channel closes.
            errormonitor(Threads.@spawn begin
                try
                    wait(spawning)
                catch err
                    err isa TaskFailedException || rethrow()
                finally
                    close(conn.ops)
                end
            end)
        end
    end
    nothing
end

function _hold_worker!(q, conn)
    lock(q.lock) do
        _cancel_idle!(conn)
        conn.holds += 1
    end
end

function _release_worker!(q, conn)
    lock(q.lock) do
        conn.holds -= 1
        _schedule_idle!(q, conn)
    end
end

const _WORKER_RETRY_DELAYS = (1, 2, 4)
const _WORKER_STABLE_NS = 30_000_000_000

function _start_worker_soon!(q, conn)
    lock(q.lock) do
        q.worker_start === :now || return
        lock(conn.lock) do
            if !conn.retired && conn.eager === nothing && !_WORKERS_EXITING[]
                conn.eager = errormonitor(Threads.@spawn _keep_worker_ready!(q, conn))
            end
        end
    end
end

function _keep_worker_ready!(q, conn)
    supervisor = current_task()
    current() = conn.eager === supervisor && !_WORKERS_EXITING[]
    failures = 0
    while true
        try
            # Keep a surplus slot through preload, then let its normal idle timer run.
            _hold_worker!(q, conn)
            w = try
                worker = _ensure_worker!(q, conn; eager=supervisor)
                worker === nothing && return
                _ensure_packages!(conn, worker, _worker_preload(q))
                worker
            finally
                _release_worker!(q, conn)
            end
            ready = time_ns()
            lock(conn.lock) do
                while current() && conn.worker === w
                    wait(conn.changed)
                end
            end
            time_ns() - ready >= _WORKER_STABLE_NS && (failures = 0)
        catch err
            lock(current, conn.lock) || return
            @error "DynamicObjects: starting or preloading the worker process failed" exception = (err, catch_backtrace())
        end
        failures += 1
        again = lock(conn.lock) do
            current() || return false
            if failures > length(_WORKER_RETRY_DELAYS)
                conn.eager = nothing
                @warn "DynamicObjects: background worker retries exhausted; reapply worker settings or call restart_worker! to retry"
                return false
            end
            true
        end
        again || return
        sleep(_WORKER_RETRY_DELAYS[failures])
    end
end

"""
    DynamicObjects.run!(produce, d::DeferredCompute) -> Bool

Run `d` with `produce(status)` in place of its own computation: whatever `produce` returns is
published for `d`'s key, and whatever it throws is recorded as the key's failure, exactly as
[`run!(d)`](@ref run!) publishes or records its own computation's outcome. So the in-flight
fence (a computation invalidated meanwhile publishes nothing), `property_settled`, the waiters
and [`Pending`](@ref) handles behave as for a local computation. `produce` runs on the calling
task, under the requester's logger and `ScopedValue`s; `status` is `d`'s progress node, started
before `produce` is called. Returns `false` without calling `produce` if `d` was already run or
abandoned. An executor that computes elsewhere — DynamicObjects' worker process — publishes
through it.
"""
function run!(produce, d::DeferredCompute)
    _claim!(d) || return false
    f = d.f
    producer = f isa _Settling ? _Settling(produce, f.o, f.name, f.args, f.kwargs, f.local_value) : produce
    try
        _as_requested(d.requester) do
            _run_cache_compute!(d.cache, d.key, d.latch, producer, d.status)
        end
    catch
        # recorded in `d.cache.errors` and the substatus by `_run_cache_compute!`
    end
    true
end

# `run!(produce, c)` for a queued fresh call: its caller receives `produce(status)`.
function run!(produce, c::QueuedCall)
    _claim!(c) || return false
    _start_substatus!(c.status)
    outcome = try
        (true, _as_requested(() -> produce(c.status), c.requester))
    catch err
        (false, err)
    end
    _copy_compute_status!(c.f, produce)
    put!(c.outcome, outcome)
    true
end

# A fresh computation of property `name`, as `fresh` and a progress-threaded call queue it.
mutable struct _FreshCompute{O,A<:Tuple,K<:NamedTuple}
    o::O
    name::Symbol
    args::A
    kwargs::K
    status::Any
    progress_outcome::Symbol
end
_FreshCompute(o, name, args, kwargs, status) = _FreshCompute(o, name, args, kwargs, status, :pending)
(c::_FreshCompute)() = _computeproperty(c.o, c.name, c.args...; __status__=c.status, c.kwargs...)

# A fresh caller finalizes its own node after the queued call returns. Carry the
# worker's ownership of the terminal state back to that caller before waking it.
_copy_compute_status!(compute, produce) = nothing
_copy_compute_status!(compute::_FreshCompute, produce::_WorkerCompute) =
    (compute.progress_outcome = produce.progress_outcome; nothing)
_finish_compute_status!(f::Union{_WorkerCompute,_FreshCompute}, status) =
    f.progress_outcome === :done ? nothing : _finalize_substatus!(status)
_fail_compute_status!(f::Union{_WorkerCompute,_FreshCompute}, status, err) =
    f.progress_outcome === :failed ? nothing : _fail_substatus!(status, err)
