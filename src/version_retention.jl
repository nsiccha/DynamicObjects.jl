# The memoized __cache_path__ identifies a logical version. A failed rename
# can change its physical directory in another process. Resolve that choice
# on each disk access, including probes, clears and nested inline children.
compute_property(o, ::Val{:__hold_recent_version__}) = has_versioned_fields(typeof(o))
_cache_parent(o) = nothing

function _logical_directory(o)
    dir = o.__cache_path__
    parent = _cache_parent(o)
    parent === nothing && return dir
    haskey(_identity_seed(getfield(o, :cache)), :__cache_path__) && return dir
    root = _disk_directory(parent)
    root == parent.__cache_path__ && return dir
    has_versioned_fields(typeof(o)) ?
        joinpath(root, basename(dirname(dir)), basename(dir)) : joinpath(root, basename(dir))
end

_version_layout(o, dir) = has_versioned_fields(typeof(o)) &&
    basename(dir) == o.__version_tag__ && occursin(r"^[0-9a-f]{40}\z", basename(dir))

function _disk_directory(o)
    dir = _logical_directory(o)
    _version_layout(o, dir) ? _selected_version(dir) : dir
end

# No selector in the usual layout. Only a blocked move needs one.
# Fail closed on unreadable or malformed state.
function _generation(dir)
    marker = dir * ".next"
    state = lstat(marker)
    ispath(state) || return 0
    isfile(state) || error("Expected a regular file at version selector $marker")
    value = try
        read(marker, String)
    catch e
        # A concurrent retirement can remove a redundant selector.
        e isa SystemError && e.errnum == Base.Libc.ENOENT && return 0
        rethrow()
    end
    occursin(r"^[1-9][0-9]*\z", value) || error("Invalid version selector $marker")
    parse(Int, value)
end
_selected_version(dir, generation=_generation(dir)) =
    generation == 0 ? dir : string(dir, '.', generation)

_with_version_lock(f, identity) = mkpidlock(f, joinpath(identity, ".versions.pid");
    stale_age=60, poll_interval=0.1)

function _delete_retired!(path)
    try
        rm(path; recursive=true, force=true)
    catch e
        e isa Base.IOError || e isa SystemError || rethrow()
        @warn "Could not delete retired cache files. A later disk access will retry." path exception=e
    end
end

# Called under the identity lock. A detached tree may be partly deleted.
# Never delete even one file in a directory that a fresh reader can select.
function _retire_versions!(keep; move=_rename_cache_path, remove=_delete_retired!)
    identity = dirname(keep)
    entries = readdir(identity; sort=false)
    blocked = Set{String}()
    for entry in entries
        path = joinpath(identity, entry)
        path == keep && continue
        if occursin(r"^\.retired-jl_[A-Za-z0-9]+\z", entry)
            remove(path)
            continue
        end
        # Only DO version directories. In particular, skip unrelated files,
        # links, the lock, and any in-flight selector writes.
        m = match(r"^([0-9a-f]{40})(?:\.[1-9][0-9]*)?\z", entry)
        m === nothing && continue
        (islink(path) || !isdir(path)) && continue
        trash = joinpath(identity, ".retired-" * basename(tempname(identity; cleanup=false)))
        err = move(path, trash)
        if err == 0
            remove(trash)
            continue
        end
        isdir(path) || continue
        tag = m[1]
        push!(blocked, tag)
        logical = joinpath(identity, tag)
        generation = _generation(logical)
        if path == _selected_version(logical, generation)
            # Move the lookup instead. Failure to publish this change must
            # abort the switch. A later read must never guess that it worked.
            next = Base.checked_add(generation, 1)
            _atomic_write(tmp -> write(tmp, string(next)), logical * ".next")
        end
        @warn "Could not move retired cache directory. Fresh reads skip it and cleanup will retry." path exception=Base._UVError("rename", err)
    end
    # Forget a selector only once its whole key has left the namespace.
    for entry in entries
        m = match(r"^([0-9a-f]{40})\.next\z", entry)
        m === nothing && continue
        tag = m[1]
        (tag in blocked || startswith(basename(keep), tag)) && continue
        marker = joinpath(identity, entry)
        isfile(marker) && !islink(marker) && _delete_retired!(marker)
    end
    nothing
end

_validated_entry(path, dir) = dirname(path) == dir && !islink(dir) &&
    !islink(path) && get_cache_status(path) === :ready

function _prune_stale_versions!(o; validated_path=nothing, prepare=false)
    dir = _logical_directory(o)
    _version_layout(o, dir) || return dir
    identity = dirname(dir)
    if !getorcomputeproperty(o, :__hold_recent_version__)
        keep = _selected_version(dir)
        prepare && mkpath(keep)
        return keep
    end
    validated_path === nothing || _validated_entry(validated_path, _selected_version(dir)) || return dir
    prepare && mkpath(identity)
    isdir(identity) || return dir
    # A single version can be read even from a read-only cache.
    readdir(identity; sort=false) == [basename(dir)] && isdir(dir) && return dir
    _with_version_lock(identity) do
        keep = _selected_version(dir)
        islink(keep) && return keep
        # Recheck after waiting for a concurrent retirement.
        validated_path === nothing || _validated_entry(validated_path, keep) || return keep
        prepare && mkpath(keep)
        _retire_versions!(keep)
        keep
    end
end

function _prepare_cache_path(o, path)
    if !_version_layout(o, o.__cache_path__)
        mkpath(dirname(path))
        return path
    end
    dir = _prune_stale_versions!(o; prepare=true)
    joinpath(dir, basename(path))
end

# Reserve a unique name in this particular directory before running user
# code. After A → B → A even the same path can mean a different directory.
# A rename takes the ticket with it. A blocked rename changes the selector.
function _version_ticket(o, path)
    has_versioned_fields(typeof(o)) || return nothing
    _version_layout(o, _logical_directory(o)) || return nothing
    ticket, io = mktemp(dirname(path); cleanup=false)
    close(io)
    ticket
end

function _save_versioned_entry(ticket, guard, o, vname, fmt, path, rv)
    dir = dirname(path)
    identity = dirname(dir)
    _publishable(guard) && isfile(ticket) || return (false, rv)
    # Stage outside the movable tree. Neither user computation nor
    # serialization holds the lock that a nested property may itself need.
    # As in _atomic_write, let the format create the file with its ordinary
    # permissions. A pre-created mktemp file would be owner-only on Unix.
    tmp = tempname(identity; cleanup=false)
    try
        save(fmt, tmp, rv)
        _with_version_lock(identity) do
            isfile(ticket) && dir == _disk_directory(o) || return (false, rv)
            _publish_cache_file(tmp, path, guard) || return (false, rv)
            (true, fmt == Val(:mmap) ? load(fmt, path, _disk_eltype(o, vname)) : rv)
        end
    finally
        ispath(tmp) && rm(tmp; force=true)
    end
end
