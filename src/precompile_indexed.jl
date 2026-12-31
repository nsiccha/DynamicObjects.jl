# `precompile_indexed_property!` requests, from types alone, the methods that one call of an
# indexed property dispatches to at run time. Those dispatches are made by the call form,
# `_memoize_linked!`, `_get_or_start!`, `_default_substatus`, `_run_cache_compute!`, `fresh`
# and `_computeproperty_body`: a change to one of them changes the requests here.
# `test/precompile_indexed.jl` compares the two with `--trace-compile`.
#
# An app requests hundreds of calls at start-up, each with its own argument and keyword types.
# Those types are only data here, so every function that takes one is `@nospecialize`d on it.
# Otherwise Julia compiles this file's functions again for each requested call.

"""
    DynamicObjects.precompile_indexed_property!(T, name, args; kwargs=@NamedTuple{}, fresh=false,
        options=nothing, owner_status=nothing, status=nothing, result_types=nothing)

Ask Julia to compile the call `object.name(args...; kwargs...)` of an indexed property of
`T`, using only types. No `T` is constructed, the property's body does not run, and nothing
is stored in memory or on disk. Call it while a package precompiles to keep the compiled
code in the package image.

```julia
DynamicObjects.precompile_indexed_property!(Catalog, :item, Tuple{Int};
    kwargs=@NamedTuple{lang::String})
```

- `args` and `kwargs` are the types of the call's positional and keyword arguments, as a
  `Tuple` type and a `NamedTuple` type. Leave out a keyword the call leaves out.
- `options` are the types of the read options `fetch` and `retry_failed`, as a `NamedTuple`
  type. It compiles [`memoize!`](@ref)`(object.name, `[`PropertyCall`](@ref)`(args...; kwargs...);
  options...)` instead: `options=@NamedTuple{fetch::typeof(identity)}` for a poll. A call that
  bypasses storage has no options.
- `fresh=true` compiles [`fresh`](@ref)`(object.name, args...; kwargs...)` instead, which
  bypasses storage. A property declared with `@fresh` always does.
- `owner_status` is the type of the object's `__status__` and `status` the type of the
  progress node the body receives. By default both are inferred: `owner_status` as for an
  object constructed without a `__status__` keyword. Pass `owner_status=Nothing` for objects
  constructed with `__status__=nothing`.
- `result_types` lists the concrete types the property can return. By default Julia infers them.

Returns a `NamedTuple` with the inferred `result_type` (`Any` when Julia cannot infer one,
`Union{}` when the call always throws) and three vectors of steps, `accepted`, `declined`
and `skipped`. Each step that applies to the call is in exactly one of them:

- `:call`: the call itself;
- `:lookup`: building the memory key and looking it up (memoized calls);
- `:progress`: creating the call's progress node, or reading the object's;
- `:body`: the property's body with its keyword defaults;
- `:store`: storing a result of each result type in memory (memoized calls). It does not
  apply to a call that always throws, which returns nothing to store.

A step is `declined` when Julia refused at least one of its requests. It is `skipped` when a
type it needs is not concrete, because Julia would compile code that no call uses: an abstract
type in `args` or `kwargs`, a result type (`:store`), a keyword default (`:body`) or a progress
node (`:progress`, `:body`) that Julia cannot infer. A keyword default or progress node that
always throws has no type either. To require full coverage, check that both vectors are empty:

```julia
report = DynamicObjects.precompile_indexed_property!(Catalog, :item, Tuple{Int})
isempty(report.declined) && isempty(report.skipped) || error("incomplete: \$report")
```

An accepted request does not promise that a later call compiles nothing. Functions the body
calls through dynamic dispatch, reading and writing `@cached` and `@mmap` files, recording
the failure of a call that throws, and calls on a [`remount`](@ref) view are not covered.
Throws an `ArgumentError` when `T` has no indexed property `name` that accepts `args`.
"""
function precompile_indexed_property!(@nospecialize(T::Type), name::Symbol, @nospecialize(args::Type{<:Tuple});
        kwargs::Type{<:NamedTuple}=@NamedTuple{}, fresh::Bool=false,
        options::Union{Nothing,Type{<:NamedTuple}}=nothing,
        owner_status::Union{Nothing,Type}=nothing, status::Union{Nothing,Type}=nothing,
        result_types=nothing)
    @nospecialize kwargs options owner_status status result_types
    info = _checked_indexed_property(T, name, args)
    memoized = !(fresh || info.fresh)
    _check_read_options(name, options, memoized)
    call = _IndexedCall(T, name, args, kwargs)
    owner_status = _or_any(something(owner_status, _owner_status_type(T)))
    status = _or_any(something(status, _body_status_type(call, owner_status, memoized)))
    steps = OrderedDict{Symbol,Symbol}()
    if memoized
        _request_memoized_call!(steps, call, options, owner_status, status)
    else
        _request_fresh_call!(steps, call, fresh)
    end
    _request_owner_status!(steps, call)
    _request_body!(steps, call, status)
    result_type = _result_type(call, status)
    memoized && _request_store!(steps, call, something(result_types, Base.uniontypes(result_type)))
    outcome(o) = Symbol[step for (step, v) in steps if v === o]
    (; result_type, accepted=outcome(:accepted), declined=outcome(:declined), skipped=outcome(:skipped))
end

# One call shape: the owner, the property's name, and the types of its arguments and of the
# keywords its body receives.
struct _IndexedCall
    owner::Type
    name::Symbol
    args::Type{<:Tuple}
    kwargs::Type{<:NamedTuple}
end
_property(c::_IndexedCall) = IndexableProperty{c.name,c.owner,ThreadsafeDict{Any,Any}}
_key_type(c::_IndexedCall) = _MemoKey{c.args,c.kwargs}

function _checked_indexed_property(@nospecialize(T), name, @nospecialize(args))
    isconcretetype(T) || throw(ArgumentError("$T is not a concrete type"))
    info = metafirst(T, name)
    flags = info === nothing ? nothing : _materialization_flags(info)
    (flags === nothing || flags.fixed || !flags.indexed) &&
        throw(ArgumentError("$T has no indexed property `$name`"))
    hasmethod(compute_property, Tuple{T,Val{name},fieldtypes(args)...}) ||
        throw(ArgumentError("no declaration of `$name` in $T accepts $args"))
    flags
end

function _check_read_options(name, @nospecialize(options), memoized)
    options === nothing && return nothing
    memoized || throw(ArgumentError("a call of `$name` that bypasses storage has no read options"))
    unknown = setdiff(fieldnames(options), (:fetch, :retry_failed))
    isempty(unknown) || throw(ArgumentError(
        "`memoize!` has no option $(join(unknown, ", ")): pass the types of the property's own keywords as `kwargs`"))
    nothing
end

# --- Requests ---------------------------------------------------------------------------

# A step with several requests is accepted when every one is; a declined request outranks a
# skipped one.
const _STEP_RANK = (; accepted=1, skipped=2, declined=3)
function _record!(steps, step::Symbol, outcome::Symbol)
    previous = get(steps, step, :accepted)
    steps[step] = _STEP_RANK[outcome] > _STEP_RANK[previous] ? outcome : previous
end
# Julia also accepts a signature with an abstract type, and compiles code no call uses.
_request!(steps, step::Symbol, signature::Type) =
    _record!(steps, step, !Base.isdispatchtuple(signature) ? :skipped :
                          Base.precompile(signature) ? :accepted : :declined)

# The signature of `f(args...; kwargs...)`, whose keywords reach `Core.kwcall` in order.
_signature(@nospecialize(K::Type{<:NamedTuple}), @nospecialize(f), @nospecialize(args...)) =
    fieldcount(K) == 0 ? Tuple{f,args...} : Tuple{typeof(Core.kwcall),K,f,args...}
_add_keywords(@nospecialize(added::NamedTuple), @nospecialize(K)) =
    NamedTuple{(keys(added)..., fieldnames(K)...),Tuple{values(added)...,fieldtypes(K)...}}
function _drop_keywords(@nospecialize(K), dropped::Vector{Symbol})
    kept = Int[i for i in 1:fieldcount(K) if !(fieldname(K, i) in dropped)]
    NamedTuple{Tuple(Symbol[fieldname(K, i) for i in kept]),Tuple{Any[fieldtype(K, i) for i in kept]...}}
end

function _request_memoized_call!(steps, c::_IndexedCall, @nospecialize(options), @nospecialize(owner_status),
                                 @nospecialize(status))
    args, K, key, cache = fieldtypes(c.args), c.kwargs, _key_type(c), ThreadsafeDict{Any,Any}
    fetch = options !== nothing && :fetch in fieldnames(options) ? fieldtype(options, :fetch) : typeof(Base.fetch)
    call = PropertyCall{c.args,K}
    if options === nothing
        # `_memoize_linked!` is inlined into this call, so it needs no request of its own.
        _request!(steps, :call, _signature(K, _property(c), args...))
    else
        # With options given, Julia compiles its keyword method for them on the first call.
        # Julia 1.14 no longer dispatches a type argument as `Type{...}`: `Core.Typeof` names its type.
        _request!(steps, :call, _signature(K, Core.Typeof(PropertyCall), args...))
        _request!(steps, :call, _signature(options, typeof(memoize!), _property(c), call))
        _request!(steps, :call, _signature(@NamedTuple{fetch::fetch, retry_failed::Bool},
            typeof(_memoize_linked!), Nothing, _property(c), call))
    end
    _request!(steps, :lookup, Tuple{typeof(_memo_key),call})
    _request!(steps, :lookup, Tuple{typeof(_peek_hit),cache,key})
    substatus = Base.promote_op(_indexed_substatus_f, c.owner, Val{c.name}, key)
    compute = Base.promote_op(_indexed_compute, c.owner, Val{c.name}, key)
    for E in _executor_types(c)
        selector = Base.promote_op(_declared_fetch, E, fetch)
        options = _add_keywords((; fetch=selector, substatus, retry_failed=Bool, trace_t0=UInt64,
                                   link=Nothing), @NamedTuple{})
        _request!(steps, :lookup, _signature(options, typeof(get!), compute, cache, key))
        # On Julia 1.14 the first call compiles `_get_or_start_once!` even with `_get_or_start!` requested.
        for f in (_get_or_start!, _get_or_start_once!)
            _request!(steps, :lookup, Tuple{typeof(f),compute,cache,key,fieldtypes(options)...})
        end
    end
    K_status = _add_keywords((; __status__=owner_status, __pending__=Bool), K)
    _request!(steps, :progress, _signature(K_status, typeof(compute_property), c.owner,
        Val{:__substatus__}, Symbol, args...))
    _request!(steps, :progress, _signature(K_status, typeof(_default_substatus), owner_status,
        c.owner, Symbol, args...))
    owner_status <: Treebars.ProgressNode && _request_label!(steps, c, owner_status)
    _request!(steps, :body, Tuple{typeof(_run_cache_compute!),cache,key,_MemoLatch,compute,status})
    _request!(steps, :body, Tuple{compute,status})   # which `_run_cache_compute!` calls untyped
    _request!(steps, :body, _signature(_add_keywords((; __status__=status), K),
        typeof(_computeproperty), c.owner, Symbol, args...))
end

# `_default_substatus` labels the node through `Val(name)`, which it knows only at run time.
function _request_label!(steps, c::_IndexedCall, @nospecialize(owner_status))
    # Whether the declaration has a docstring is a constant: its keyword body needs no code.
    _request!(steps, :progress, first(_call_signatures(c, _is_property_documented, owner_status)))
    # Only a documented declaration has a description method of its own.
    which(_property_description, Tuple{c.owner,Val{c.name},fieldtypes(c.args)...}) ===
        which(_property_description, Tuple{Any,Val,Vararg{Any}}) ||
        _request_with_defaults!(steps, :progress, c, _property_description, owner_status)
    _request!(steps, :progress, Tuple{typeof(_substatus_node),owner_status,String,Bool,Bool})
end

function _request_fresh_call!(steps, c::_IndexedCall, explicit)
    args = fieldtypes(c.args)
    _request!(steps, :call, explicit ? _signature(c.kwargs, typeof(fresh), _property(c), args...) :
                                       _signature(c.kwargs, _property(c), args...))
    # The call above compiles `_fresh_through` too, unless Julia cannot infer the executor.
    # A job queue then runs the computation through a value of unknown type.
    for E in _executor_types(c)
        isconcretetype(E) || _record!(steps, :call, :skipped)
        E <: QueueExecutor && _request!(steps, :call,
            Tuple{typeof(_in_compute_work),_FreshCompute{c.owner,c.args,c.kwargs}})
    end
    _request!(steps, :body, _signature(_add_keywords((; __status__=Nothing), c.kwargs),
        typeof(_computeproperty), c.owner, Symbol, args...))
end

function _request_owner_status!(steps, c::_IndexedCall)
    _request!(steps, :progress, Tuple{typeof(compute_property),c.owner,Val{:__status__}})
    _request!(steps, :progress, Tuple{typeof(getorcomputeproperty),c.owner,Symbol})
end

# The dispatches of `_computeproperty_body`, and the keyword body itself. Compiling
# `_computeproperty` compiles `_computeproperty_body` too, so that one needs no request.
function _request_body!(steps, c::_IndexedCall, @nospecialize(status))
    args = fieldtypes(c.args)
    _request!(steps, :body, _signature(c.kwargs, typeof(iscached), c.owner, Val{c.name}, args...))
    _request_with_defaults!(steps, :body, c, compute_property, status)
end
# `f(object, Val(name), args...; __status__, kwargs...)`, and the keyword body it reaches.
function _request_with_defaults!(steps, step, c::_IndexedCall, f, @nospecialize(status))
    call, body = _call_signatures(c, f, status)
    _request!(steps, step, call)
    body === nothing ? _record!(steps, step, :skipped) : _request!(steps, step, body)
end

# --- Types ------------------------------------------------------------------------------

# Julia infers `Union{}` for code that always throws, and no signature can hold that type.
# A step that needs the value is skipped, as for a value of unknown type.
_or_any(R) = R === Union{} ? Any : R

_owner_status_type(@nospecialize(T)) = Base.promote_op(compute_property, T, Val{:__status__})
_executor_types(c::_IndexedCall) =
    Base.uniontypes(_or_any(Base.promote_op(property_executor, c.owner, Val{c.name})))

# The type of the progress node the body receives: its own, created under the object's
# (`_indexed_substatus_f`), or the object's when the call creates none. The default
# `__substatus__` reads the object's node from its untyped cache, so infer what it calls.
function _body_status_type(c::_IndexedCall, @nospecialize(owner_status), memoized)
    memoized || return owner_status
    args = fieldtypes(c.args)
    K = _add_keywords((; __status__=owner_status, __pending__=Bool), c.kwargs)
    inherited = which(compute_property, Tuple{c.owner,Val{:__substatus__},Symbol,args...}) ===
                which(compute_property, Tuple{Any,Val{:__substatus__},Any,Vararg{Any}})
    S = !inherited ? _return_type(_signature(K, typeof(compute_property), c.owner,
                                             Val{:__substatus__}, Symbol, args...)) :
        owner_status <: Treebars.ProgressNode ?
            Base.promote_op(_substatus_node, owner_status, String, Bool, Bool) :
        _return_type(_signature(K, typeof(_default_substatus), owner_status, c.owner, Symbol, args...))
    S === Nothing ? owner_status : S
end

# `signature`'s function is a singleton, as every function requested above is.
_return_type(signature) =
    Base.promote_op(fieldtype(signature, 1).instance, Base.tail(fieldtypes(signature))...)

# A body that runs with progress reads its siblings through `_read_threaded`, whose result
# Julia does not infer. The value has the same type without progress, where the reads are
# inferred.
function _result_type(c::_IndexedCall, @nospecialize(status))
    local R
    for S in (status, Nothing)
        call, body = _call_signatures(c, compute_property, S)
        R = _return_type(something(body, call))
        all(isconcretetype, Base.uniontypes(R)) && break
    end
    R
end

# The call of `f`, which has one method per declaration, with the given keywords, and the
# keyword body that call reaches.
function _call_signatures(c::_IndexedCall, f, @nospecialize(status))
    K = _add_keywords((; __status__=status), c.kwargs)
    call = _signature(K, typeof(f), c.owner, Val{c.name}, fieldtypes(c.args)...)
    call, _keyword_body_signature(c, f, K, call)
end

# Keyword defaults are filled in by `Core.kwcall`, which then calls the function holding the
# body. A default that reads a sibling property comes out of the object's untyped cache, so
# Julia cannot infer that second call and compiles it only when it happens. Its signature
# needs the type of every keyword, given or default; `nothing` when one is unknown.
function _keyword_body_signature(c::_IndexedCall, f, @nospecialize(K), @nospecialize(call))
    m = which(f, Tuple{c.owner,Val{c.name},fieldtypes(c.args)...})
    body = Base.bodyfunction(m)
    body === nothing && return nothing
    bm = only(methods(body))
    names = Base.method_argnames(bm)[2:Int(bm.nargs)-Int(m.nargs)]
    slurp = any(k -> endswith(String(k), "..."), Base.kwarg_decl(m)) ? last(names) : nothing
    defaults = _inferred_arguments(call, body)
    types = Type[]
    for (i, k) in enumerate(names)
        S = k === slurp ? Base.promote_op(pairs, _drop_keywords(K, names)) :
            k in fieldnames(K) ? fieldtype(K, k) :
            _default_type(c, k, defaults === nothing ? Any : defaults[i])
        isconcretetype(S) || return nothing
        push!(types, S)
    end
    Tuple{typeof(body),types...,typeof(f),c.owner,Val{c.name},fieldtypes(c.args)...}
end

# The inferred argument types of the one call to `f` in `signature`'s method, or `nothing`.
# Read before optimization, which can inline `f`. A method with varargs splats them into the
# call: `Core._apply_iterate(iterate, f, tuples...)`.
function _inferred_arguments(@nospecialize(signature), @nospecialize(f))
    found = nothing
    for (src, _) in Base.code_typed_by_type(signature; optimize=false), statement in src.code
        call = Meta.isexpr(statement, :(=)) ? statement.args[2] : statement
        Meta.isexpr(call, :call) || continue
        types = Any[_argument_type(src, x) for x in call.args]
        splat = types[1] === typeof(Core._apply_iterate) && types[3] === typeof(f)
        splat || types[1] === typeof(f) || continue
        found === nothing && all(T -> T isa DataType && T <: Tuple, splat ? types[4:end] : ()) || return nothing
        found = splat ? Any[T for tuple in types[4:end] for T in fieldtypes(tuple)] : types[2:end]
    end
    found
end
_argument_type(src, x::Core.SSAValue) = Core.Compiler.widenconst(src.ssavaluetypes[x.id])
_argument_type(src, x::Core.SlotNumber) = Core.Compiler.widenconst(src.slottypes[x.id])
_argument_type(src, x::Core.Argument) = Core.Compiler.widenconst(src.slottypes[x.n])
_argument_type(src, x::QuoteNode) = typeof(x.value)
_argument_type(src, x::GlobalRef) = isconst(x.mod, x.name) ? typeof(getfield(x.mod, x.name)) : Any
_argument_type(src, x::Expr) = Any
_argument_type(src, x) = typeof(x)   # a literal
# Julia 1.10 narrows a slot's type where it is used.
@static if isdefined(Core.Compiler, :TypedSlot)
    _argument_type(src, x::Core.Compiler.TypedSlot) = Core.Compiler.widenconst(x.typ)
end

# A default Julia cannot infer is known when it reads a property: the one the declaration
# names, or the property's own wrapper in the keyword every indexed property carries.
function _default_type(c::_IndexedCall, k::Symbol, @nospecialize(inferred))
    isconcretetype(inferred) && return inferred
    written = unique(Any[a.default for info in metaall(c.owner, c.name)
        for a in map(_signature_argument, last(_split_signature(info.indices)))
        if a.name === k && !a.required && !a.vararg])
    read = isempty(written) && k === c.name ? k : length(written) == 1 ? only(written) : nothing
    read isa Symbol ? _property_type(c.owner, read) : Any
end
function _property_type(@nospecialize(T), name::Symbol)
    info = metafirst(T, name)
    info === nothing && return Any
    flags = _materialization_flags(info)
    flags.fixed ? fieldtype(T, name) :
    flags.indexed ? IndexableProperty{name,T,ThreadsafeDict{Any,Any}} :
                    Base.promote_op(compute_property, T, Val{name})
end

# The method that storing a computed value of type `R` dispatches to: the rest of the storage
# path takes any value and is compiled with this package.
function _request_store!(steps, c::_IndexedCall, @nospecialize(result_types))
    isempty(result_types) && return _record!(steps, :store, :skipped)
    # A call that always throws stores nothing, so it misses no request here.
    for R in result_types
        R === Union{} || _request!(steps, :store, Tuple{typeof(_plain_memo),R})
    end
end
