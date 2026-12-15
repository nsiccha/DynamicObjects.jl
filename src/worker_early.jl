# --- Early worker takeover: start one queue worker beside the app process ---------------------
#
# When an application runs on a large Julia system image, the app cannot call `configure_queue!`
# until its own image start finishes, so a normal worker start runs sequentially after it.
# `DynamicObjects.install_worker_launcher(path)` installs the `with-queue-worker` script: it
# launches one early worker beside the app in a private (0700) handoff directory with a one-time
# token, wires its stdout/stderr to inherited anonymous pipes, and `exec`s the app so the worker
# remains the app's direct child. When the queue opens its first worker, `_adopt_early_worker`
# checks protocol, executable, sysimage, project, flags, load/depot paths, preloaded packages
# and environment; on an exact match it authenticates over loopback and attaches through
# `Malt.Worker(port, proc; socket, stdout, stderr)`, otherwise it stops the early worker, logs
# every difference and spawns a normal worker.
#
# Both sides of the handoff are package code: the early worker's `worker_startup.jl` loads
# DynamicObjects and calls `_run_early_worker`. The precompile workload runs both sides in one
# process over a loopback socket, so neither the application nor the early worker compiles
# them at startup.

const _EARLY_WORKER_PROTOCOL = 1

const _WORKER_LAUNCHER_SOURCE = let path = joinpath(@__DIR__, "with_queue_worker.sh")
    include_dependency(path)
    read(path, String)
end

mutable struct _EarlyWorkerOffer
    const protocol::Int
    const dir::String
    const pid::Int32
    stdout_fd::Cint
    stderr_fd::Cint
    claimed::Bool
end

const _EARLY_WORKER_LOCK = ReentrantLock()
const _EARLY_WORKER_OFFER = Ref{Union{Nothing,_EarlyWorkerOffer}}(nothing)

# POSIX F_GETFD / F_SETFD / FD_CLOEXEC have identical values (1, 2, 1) on Linux and Darwin.
function _set_cloexec!(fd::Cint)
    (Sys.isunix() && fd >= 0) || return nothing
    flags = ccall(:fcntl, Cint, (Cint, Cint), fd, Cint(1))
    flags >= 0 && ccall(:fcntl, Cint, (Cint, Cint, Cint), fd, Cint(2), flags | Cint(1))
    nothing
end

function _close_raw_fd!(fd::Cint)
    (Sys.isunix() && fd >= 0) || return nothing
    ccall(:close, Cint, (Cint,), fd)
    nothing
end

function _open_inherited_pipe(fd::Cint)
    (Sys.isunix() && fd >= 0) || return nothing
    pe = Base.PipeEndpoint()
    Base.iolock_begin()
    err = try
        r = ccall(:uv_pipe_open, Cint, (Ptr{Cvoid}, Cint), pe.handle, fd)
        r == 0 && (pe.status = Base.StatusOpen)
        r
    finally
        Base.iolock_end()
    end
    Base.uv_error("uv_pipe_open", err)
    pe
end

function _drain_raw_fd(fd::Cint)
    (Sys.isunix() && fd >= 0) || return ""
    pe = try
        _open_inherited_pipe(fd)
    catch
        _close_raw_fd!(fd)
        return ""
    end
    pe === nothing && return ""
    try
        bytes = UInt8[]
        reader = @async begin
            while isopen(pe) && !eof(pe)
                chunk = readavailable(pe)
                isempty(chunk) && break
                append!(bytes, chunk)
                length(bytes) >= _STDERR_MAX_BYTES && break
            end
        end
        timedwait(() -> istaskdone(reader), 1.0; pollint=0.01)
        String(bytes)
    catch
        ""
    finally
        try; close(pe); catch; end
    end
end

function _parse_env_offer!()
    # When DynamicObjects is baked into the worker's system image, __init__ runs
    # before worker_startup.jl; leave DO_EARLY_WORKER_* intact for run_early().
    get(ENV, "DO_EARLY_WORKER_MODE", "") == "worker" && return nothing
    haskey(ENV, "DO_EARLY_WORKER_DIR") || return nothing
    dir = get(ENV, "DO_EARLY_WORKER_DIR", "")
    pid = something(tryparse(Int32, get(ENV, "DO_EARLY_WORKER_PID", "")), Int32(0))
    out_fd = something(tryparse(Cint, get(ENV, "DO_EARLY_WORKER_STDOUT_FD", "")), Cint(-1))
    err_fd = something(tryparse(Cint, get(ENV, "DO_EARLY_WORKER_STDERR_FD", "")), Cint(-1))
    proto = something(tryparse(Int, get(ENV, "DO_EARLY_WORKER_PROTOCOL", "")), 0)
    for k in collect(keys(ENV))
        startswith(k, "DO_EARLY_WORKER_") && delete!(ENV, k)
    end
    _set_cloexec!(out_fd)
    _set_cloexec!(err_fd)
    if isempty(dir) || pid <= 0
        _close_raw_fd!(out_fd)
        _close_raw_fd!(err_fd)
        return nothing
    end
    _EarlyWorkerOffer(proto, dir, pid, out_fd, err_fd, false)
end

function _cleanup_unclaimed_offer!(offer::_EarlyWorkerOffer)
    unclaimed = lock(_EARLY_WORKER_LOCK) do
        offer.claimed && return false
        offer.claimed = true
        true
    end
    unclaimed || return nothing
    if offer.pid > 0
        try; ccall(:uv_kill, Cint, (Cint, Cint), offer.pid, Base.SIGKILL); catch; end
    end
    _close_raw_fd!(offer.stdout_fd); offer.stdout_fd = Cint(-1)
    _close_raw_fd!(offer.stderr_fd); offer.stderr_fd = Cint(-1)
    try; rm(offer.dir; recursive=true, force=true); catch; end
    nothing
end

# An exit hook is a named callable rather than a closure so the precompile workload can
# compile it by signature: it runs only at exit, which no workload can run.
struct _CleanupOfferAtExit <: Function
    offer::_EarlyWorkerOffer
end
(hook::_CleanupOfferAtExit)() = _cleanup_unclaimed_offer!(hook.offer)

function _capture_early_worker_offer!()
    offer = lock(_EARLY_WORKER_LOCK) do
        parsed = _parse_env_offer!()
        _EARLY_WORKER_OFFER[] = parsed
        parsed
    end
    offer === nothing || atexit(_CleanupOfferAtExit(offer))
    nothing
end

function _take_early_worker_offer!()
    lock(_EARLY_WORKER_LOCK) do
        offer = _EARLY_WORKER_OFFER[]
        if offer !== nothing
            offer.claimed && return nothing
            offer.claimed = true
            return offer
        end
        # Also allow tests that inject an offer after __init__ via withenv.
        injected = _parse_env_offer!()
        injected === nothing && return nothing
        injected.claimed = true
        injected
    end
end

"""
    DynamicObjects.install_worker_launcher(path::AbstractString; force::Bool=true) -> String

Write the `with-queue-worker` launcher script to `path` and mark it executable.
Running an application through the installed launcher starts one queue worker
alongside the application process so both Julia starts overlap:

```sh
exec app/with-queue-worker --preload=MyApp --worker --threads=4,1 --sysimage=app.so -- \\
     julia --sysimage=app.so --project=app main.jl
```

The application's [`configure_queue!`](@ref DynamicObjects.configure_queue!)
call stays unchanged: when its first worker starts, it takes over the early
worker if its flags, project, load path, depot path, preloaded packages and
environment match; otherwise it stops that worker, logs what differed and starts
its own worker as usual.

Only the application started by the same launcher invocation can connect, using
a one-time token in a private directory. If the application never connects, the
early worker exits after its timeout (`--timeout=SECS`, default 60 s) or when
its parent exits. Supported on Unix (Linux and macOS); on other platforms or
without the launcher, `configure_queue!` starts workers as usual. Returns the
absolute path written.
"""
function install_worker_launcher(path::AbstractString; force::Bool=true)
    dest = abspath(String(path))
    (!force && ispath(dest)) &&
        throw(ArgumentError("destination already exists: $(dest) (pass force=true to overwrite)"))
    mkpath(dirname(dest))
    delim = "DO_WORKER_STARTUP_EOF"
    suffix = 1
    while occursin(delim, _WORKER_STARTUP_SOURCE)
        delim = "DO_WORKER_STARTUP_EOF_$(suffix)"
        suffix += 1
    end
    script = replace(
        _WORKER_LAUNCHER_SOURCE,
        "@@PROTOCOL@@" => string(_EARLY_WORKER_PROTOCOL),
        "@@DO_UUID@@" => string(_DYNAMICOBJECTS_PKGID.uuid),
        "@@DO_NAME@@" => _DYNAMICOBJECTS_PKGID.name,
        "@@STARTUP_DELIM@@" => delim,
        "@@WORKER_STARTUP_SOURCE@@" => chomp(_WORKER_STARTUP_SOURCE),
    )
    _atomic_write(dest) do tmp
        write(tmp, script)
        Sys.isunix() && chmod(tmp, 0o755)
    end
    dest
end

# --- Flag, path and environment matching -----------------------------------------------------

function _norm_existing_path(p::AbstractString)
    isempty(p) && return ""
    ap = abspath(String(p))
    ispath(ap) ? realpath(ap) : normpath(ap)
end

function _norm_project_path(p)
    p === nothing && return nothing
    s = String(p)
    isempty(s) && return nothing
    if isdir(s)
        for name in ("JuliaProject.toml", "Project.toml")
            cand = joinpath(s, name)
            isfile(cand) && return _norm_existing_path(cand)
        end
    end
    _norm_existing_path(s)
end

function _parse_heap_size_hint(s::AbstractString)
    str = strip(String(s))
    m = match(r"^([0-9]+(?:\.[0-9]+)?)([A-Za-z]*)$", str)
    m === nothing && return nothing
    val = tryparse(Float64, m.captures[1])
    val === nothing && return nothing
    unit = m.captures[2]
    mult = if isempty(unit) || unit == "b" || unit == "B"
        1.0
    elseif unit == "k" || unit == "K"
        1024.0
    elseif unit == "m" || unit == "M"
        1024.0^2
    elseif unit == "g" || unit == "G"
        1024.0^3
    elseif unit == "t" || unit == "T"
        1024.0^4
    else
        # Matches Julia's jl_parse_opts: unknown multi-char suffixes leave multiplier 1.
        1.0
    end
    trunc(Int, val * mult)
end

function _parse_threads_spec(s::AbstractString)
    parts = split(strip(String(s)), ','; limit=2)
    def_str = parts[1]
    def = def_str == "auto" ? Sys.CPU_THREADS : tryparse(Int, def_str)
    def === nothing && return nothing
    inter = if length(parts) == 2
        inter_str = parts[2]
        inter_str == "auto" ? 1 : tryparse(Int, inter_str)
    else
        0
    end
    inter === nothing && return nothing
    (max(1, def), max(0, inter))
end

# Partition Julia CLI flags into:
# - semantic overrides checked directly against the running worker's JLOptions/runtime state
#   (sysimage, project, threads, heap_size_hint);
# - codegen/runtime options reflected in `Base.julia_cmd()` (`codegen::Dict{String,String}`);
# - any other explicit flags (`other::Vector{String}`, e.g. `-L`, `--trace-compile`, `--gcthreads`).
function _parse_worker_flags(flags::AbstractVector{<:AbstractString})
    sysimage = nothing
    project = nothing
    threads = nothing
    heap_hint = nothing
    codegen = Dict{String,String}()
    other = String[]

    # Separate-arg codegen options normalized to a canonical long key.
    codegen_two_arg = Dict(
        "-C" => "--cpu-target", "--cpu-target" => "--cpu-target",
        "-O" => "--optimize", "--optimize" => "--optimize",
        "--min-optlevel" => "--min-optlevel",
        "-g" => "-g",
        "--compile" => "--compile",
        "--depwarn" => "--depwarn",
        "--check-bounds" => "--check-bounds",
        "--inline" => "--inline",
        "--math-mode" => "--math-mode",
        "--compiled-modules" => "--compiled-modules",
        "--pkgimages" => "--pkgimages",
        "--warn-overwrite" => "--warn-overwrite",
        "--warn-scope" => "--warn-scope",
    )
    other_two_arg = Set(["-L", "--load", "--gcthreads", "--trace-compile", "--trace-compile-timing",
                         "--banner", "--color", "--handle-signals", "--history-file",
                         "-e", "--eval", "-E", "--print", "-p", "--procs", "--machine-file"])

    i = 1
    n = length(flags)
    while i <= n
        f = String(flags[i])
        if f == "-J" || f == "--sysimage"
            i < n && (sysimage = String(flags[i + 1]); i += 2) || (i += 1)
        elseif startswith(f, "-J")
            sysimage = f[3:end]; i += 1
        elseif startswith(f, "--sysimage=")
            sysimage = f[12:end]; i += 1
        elseif f == "--project"
            project = "@."; i += 1
        elseif startswith(f, "--project=")
            project = f[11:end]; i += 1
        elseif f == "-t" || f == "--threads"
            i < n && (threads = String(flags[i + 1]); i += 2) || (i += 1)
        elseif startswith(f, "-t")
            threads = f[3:end]; i += 1
        elseif startswith(f, "--threads=")
            threads = f[11:end]; i += 1
        elseif f == "--heap-size-hint"
            i < n && (heap_hint = String(flags[i + 1]); i += 2) || (i += 1)
        elseif startswith(f, "--heap-size-hint=")
            heap_hint = f[18:end]; i += 1
        elseif f == "--startup-file"
            i += (i < n ? 2 : 1)
        elseif startswith(f, "--startup-file=")
            i += 1
        elseif f == "--code-coverage"
            codegen["--code-coverage"] = "user"; i += 1
        elseif startswith(f, "--code-coverage=")
            codegen["--code-coverage"] = f[17:end]; i += 1
        elseif f == "--track-allocation"
            codegen["--track-allocation"] = "user"; i += 1
        elseif startswith(f, "--track-allocation=")
            codegen["--track-allocation"] = f[20:end]; i += 1
        elseif haskey(codegen_two_arg, f)
            key = codegen_two_arg[f]
            if i < n
                codegen[key] = String(flags[i + 1])
                i += 2
            else
                i += 1
            end
        elseif startswith(f, "-C")
            codegen["--cpu-target"] = f[3:end]; i += 1
        elseif startswith(f, "--cpu-target=")
            codegen["--cpu-target"] = f[14:end]; i += 1
        elseif startswith(f, "-O")
            codegen["--optimize"] = f[3:end]; i += 1
        elseif startswith(f, "--optimize=")
            codegen["--optimize"] = f[12:end]; i += 1
        elseif startswith(f, "--min-optlevel=")
            codegen["--min-optlevel"] = f[16:end]; i += 1
        elseif startswith(f, "-g")
            codegen["-g"] = f[3:end]; i += 1
        elseif startswith(f, "--compile=")
            codegen["--compile"] = f[11:end]; i += 1
        elseif startswith(f, "--depwarn=")
            codegen["--depwarn"] = f[11:end]; i += 1
        elseif startswith(f, "--check-bounds=")
            codegen["--check-bounds"] = f[16:end]; i += 1
        elseif startswith(f, "--inline=")
            codegen["--inline"] = f[10:end]; i += 1
        elseif startswith(f, "--math-mode=")
            codegen["--math-mode"] = f[13:end]; i += 1
        elseif startswith(f, "--compiled-modules=")
            codegen["--compiled-modules"] = f[20:end]; i += 1
        elseif startswith(f, "--pkgimages=")
            codegen["--pkgimages"] = f[13:end]; i += 1
        elseif startswith(f, "--warn-overwrite=")
            codegen["--warn-overwrite"] = f[18:end]; i += 1
        elseif startswith(f, "--warn-scope=")
            codegen["--warn-scope"] = f[14:end]; i += 1
        elseif f in other_two_arg && i < n
            push!(other, f, String(flags[i + 1]))
            i += 2
        else
            push!(other, f)
            i += 1
        end
    end
    (; sysimage, project, threads, heap_hint, codegen, other)
end

const _JULIA_CODEGEN_DEFAULTS = Dict(
    "--optimize" => "2",
    "--min-optlevel" => "0",
    "--compile" => "yes",
    "--check-bounds" => "auto",
    "--depwarn" => "no",
    "--inline" => "yes",
    "--math-mode" => "ieee",
    "--code-coverage" => "none",
    "--track-allocation" => "none",
    "--compiled-modules" => "yes",
    "--pkgimages" => "yes",
    "--warn-overwrite" => "no",
    "--warn-scope" => "yes",
)

function _normalize_codegen(d::Dict{String,String})
    out = Dict{String,String}()
    for (k, v) in d
        get(_JULIA_CODEGEN_DEFAULTS, k, nothing) == v && continue
        out[k] = v
    end
    out
end

const _EARLY_ENV_IGNORED = Set([
    "_", "SHLVL", "OLDPWD",
    "JULIA_LOAD_PATH", "JULIA_DEPOT_PATH", "JULIA_NUM_THREADS", "OPENBLAS_NUM_THREADS",
])

# What the early worker announced in its `ready` file, in concrete types, so the checks below
# compile with DynamicObjects instead of dispatching at run time on each value they read.
struct _EarlyReady
    protocol::Int
    pid::Int32  # 0 when the worker did not report one
    port::UInt16
    julia_exe::String
    sysimage::String
    project::Union{Nothing,String}
    load_path::Vector{String}
    depot_path::Vector{String}
    threads_default::Int
    threads_interactive::Int
    heap_size_hint::Int
    julia_flags::Vector{String}
    worker_flags::Vector{String}
    preload::Vector{Tuple{String,String}}
    preload_unresolved::Vector{String}
    env::Dict{String,String}
end

function _ready_value(ready::Dict{String,Any}, key::String, ::Type{T}, default) where {T}
    value = get(ready, key, default)
    value isa T ? value : convert(T, value)::T
end

# An early worker started by a launcher from before 0.5.68 announces a serialized `Dict{String,Any}`.
function _EarlyReady(ready::Dict{String,Any})
    haskey(ready, "port") || throw(ArgumentError("the early worker announced no port"))
    _EarlyReady(
        _ready_value(ready, "protocol", Int, 0),
        _ready_value(ready, "pid", Int32, 0),
        _ready_value(ready, "port", UInt16, 0),
        _ready_value(ready, "julia_exe", String, ""),
        _ready_value(ready, "sysimage", String, ""),
        _ready_value(ready, "project", Union{Nothing,String}, nothing),
        _ready_value(ready, "load_path", Vector{String}, String[]),
        _ready_value(ready, "depot_path", Vector{String}, String[]),
        _ready_value(ready, "threads_default", Int, 0),
        _ready_value(ready, "threads_interactive", Int, 0),
        _ready_value(ready, "heap_size_hint", Int, 0),
        _ready_value(ready, "julia_flags", Vector{String}, String[]),
        _ready_value(ready, "worker_flags", Vector{String}, String[]),
        _ready_value(ready, "preload", Vector{Tuple{String,String}}, Tuple{String,String}[]),
        _ready_value(ready, "preload_unresolved", Vector{String}, String[]),
        _ready_value(ready, "env", Dict{String,String}, Dict{String,String}()),
    )
end

_early_worker_mismatches(q, conn, expected_preload::Vector{Base.PkgId}, ready::Dict{String,Any}) =
    _early_worker_mismatches(q, conn, expected_preload, _EarlyReady(ready))

function _early_worker_mismatches(q, conn, expected_preload::Vector{Base.PkgId}, ready::_EarlyReady)
    diffs = String[]

    # 1. Protocol version
    proto = ready.protocol
    proto == _EARLY_WORKER_PROTOCOL ||
        push!(diffs, "protocol version (early worker has $(proto); expected $(_EARLY_WORKER_PROTOCOL))")

    # 2. Julia executable
    w_exe = ready.julia_exe
    a_exe = Base.julia_cmd().exec[1]
    _norm_existing_path(w_exe) == _norm_existing_path(a_exe) ||
        push!(diffs, "Julia executable (early worker runs $(w_exe); app runs $(a_exe))")

    count, custom = lock(() -> (max(q.workers, 1), q.worker_exeflags), q.lock)
    custom_flags = custom === nothing ? String[] : custom
    parsed_custom = _parse_worker_flags(custom_flags)
    parsed_app = _parse_worker_flags(Base.julia_cmd().exec[2:end])
    parsed_w_cmd = _parse_worker_flags(ready.julia_flags)
    parsed_w_custom = _parse_worker_flags(ready.worker_flags)

    # 3. Sysimage
    expected_sys = parsed_custom.sysimage === nothing ?
        unsafe_string(Base.JLOptions().image_file) : parsed_custom.sysimage
    w_sys = ready.sysimage
    _norm_existing_path(w_sys) == _norm_existing_path(expected_sys) ||
        push!(diffs, "sysimage (early worker uses $(w_sys); queue asked for $(expected_sys))")

    # 4. Active project
    expected_proj = if parsed_custom.project === nothing
        Base.active_project()
    elseif parsed_custom.project == "@."
        Base.current_project()
    else
        parsed_custom.project
    end
    w_proj = ready.project
    _norm_project_path(w_proj) == _norm_project_path(expected_proj) ||
        push!(diffs, "project (early worker uses $(repr(w_proj)); queue asked for $(repr(expected_proj)))")

    # 5. Threads
    expected_threads = if parsed_custom.threads !== nothing
        _parse_threads_spec(parsed_custom.threads)
    elseif custom === nothing || count > 1
        t, extra = divrem(Threads.nthreads(:default), count)
        (max(1, t + (conn.index <= extra)), 1)
    else
        # Single worker with explicit worker_exeflags omitting --threads inherits JULIA_NUM_THREADS or (1, 0).
        haskey(ENV, "JULIA_NUM_THREADS") ? _parse_threads_spec(ENV["JULIA_NUM_THREADS"]) : (1, 0)
    end
    w_threads = (ready.threads_default, ready.threads_interactive)
    if expected_threads === nothing || w_threads != expected_threads
        push!(diffs, "threads (early worker has $(w_threads[1]),$(w_threads[2]); queue asked for " *
            "$(expected_threads === nothing ? repr(parsed_custom.threads) : "$(expected_threads[1]),$(expected_threads[2])"))")
    end

    # 6. Heap size hint
    parent_hint = Int(Base.JLOptions().heap_size_hint)
    expected_hint = if parsed_custom.heap_hint !== nothing
        _parse_heap_size_hint(parsed_custom.heap_hint)
    elseif parent_hint != 0
        max(1, parent_hint ÷ count)
    else
        0
    end
    w_hint = ready.heap_size_hint
    if expected_hint === nothing || w_hint != expected_hint
        push!(diffs, "heap-size-hint (early worker has $(w_hint) bytes; queue asked for " *
            "$(expected_hint === nothing ? repr(parsed_custom.heap_hint) : "$(expected_hint) bytes"))")
    end

    # 7. Codegen/runtime flags from Base.julia_cmd() overlaid with custom worker_exeflags
    expected_codegen = _normalize_codegen(merge(parsed_app.codegen, parsed_custom.codegen))
    actual_codegen = _normalize_codegen(parsed_w_cmd.codegen)
    if actual_codegen != expected_codegen
        keys_diff = sort!(collect(k for k in union(keys(actual_codegen), keys(expected_codegen))
                                  if get(actual_codegen, k, nothing) != get(expected_codegen, k, nothing)))
        push!(diffs, "Julia flags ($(join(keys_diff, ", ")))")
    end

    # 8. Extra non-semantic custom worker flags (e.g. -L, --trace-compile, --gcthreads)
    if parsed_w_custom.other != parsed_custom.other
        push!(diffs, "worker flags (early worker got $(repr(parsed_w_custom.other)); queue asked for $(repr(parsed_custom.other)))")
    end

    # 9. LOAD_PATH and DEPOT_PATH
    w_load = ready.load_path
    w_load == LOAD_PATH ||
        push!(diffs, "LOAD_PATH (early worker has $(repr(w_load)); app has $(repr(LOAD_PATH)))")
    w_depot = ready.depot_path
    w_depot == DEPOT_PATH ||
        push!(diffs, "DEPOT_PATH (early worker has $(repr(w_depot)); app has $(repr(DEPOT_PATH)))")

    # 10. Preloaded packages
    unresolved = ready.preload_unresolved
    isempty(unresolved) ||
        push!(diffs, "unresolved preload packages ($(join(unresolved, ", ")))")
    w_preload = Set{Base.PkgId}(Base.PkgId(Base.UUID(u), name) for (u, name) in ready.preload)
    a_preload = Set{Base.PkgId}(expected_preload)
    if w_preload != a_preload
        missing_pkgs = sort!([id.name for id in setdiff(a_preload, w_preload)])
        extra_pkgs = sort!([id.name for id in setdiff(w_preload, a_preload)])
        parts = String[]
        isempty(missing_pkgs) || push!(parts, "missing: " * join(missing_pkgs, ", "))
        isempty(extra_pkgs) || push!(parts, "extra: " * join(extra_pkgs, ", "))
        push!(diffs, "preloaded packages ($(join(parts, "; ")))")
    end

    # 11. Environment (report variable names only, never values)
    w_env = ready.env
    expected_openblas = haskey(ENV, "OPENBLAS_NUM_THREADS") ? ENV["OPENBLAS_NUM_THREADS"] : "1"
    if get(w_env, "OPENBLAS_NUM_THREADS", nothing) != expected_openblas
        push!(diffs, "OPENBLAS_NUM_THREADS (early worker has $(repr(get(w_env, "OPENBLAS_NUM_THREADS", nothing))); expected $(repr(expected_openblas)))")
    end
    check_track_dir = Base.JLOptions().malloc_log != 0
    env_diffs = String[]
    for k in union(keys(w_env), keys(ENV))
        ks = String(k)
        (startswith(ks, "DO_EARLY_WORKER_") || ks in _EARLY_ENV_IGNORED) && continue
        (!check_track_dir && ks == "JULIA_TRACK_ALLOCATION_DIR") && continue
        get(w_env, ks, nothing) == get(ENV, ks, nothing) || push!(env_diffs, ks)
    end
    if !isempty(env_diffs)
        sort!(env_diffs)
        push!(diffs, "environment variables ($(join(env_diffs, ", ")))")
    end

    diffs
end

function _discard_early_worker!(offer::_EarlyWorkerOffer, conn, proc)
    if proc !== nothing
        try; kill(proc, Base.SIGKILL); catch; end
        lock(conn.lock) do
            conn.connecting === proc && (conn.connecting = nothing)
        end
    elseif offer.pid > 0
        try; ccall(:uv_kill, Cint, (Cint, Cint), offer.pid, Base.SIGKILL); catch; end
    end
    _close_raw_fd!(offer.stdout_fd); offer.stdout_fd = Cint(-1)
    _close_raw_fd!(offer.stderr_fd); offer.stderr_fd = Cint(-1)
    try; rm(offer.dir; recursive=true, force=true); catch; end
    nothing
end

function _reject_early_worker!(offer::_EarlyWorkerOffer, conn, proc, reasons::Vector{String})
    _discard_early_worker!(offer, conn, proc)
    @warn("DynamicObjects: ignoring early queue worker (pid $(offer.pid)) and starting a new worker because settings differed: " *
          join(reasons, "; "))
    nothing
end

# Attempt to adopt an early worker started by `with-queue-worker`. Returns a connected
# `Malt.Worker` (already protected by `_kill_at_exit!` and initialized through
# `worker_startup.jl`), or `nothing` when no early worker was offered or when it was rejected
# and discarded.
function _adopt_early_worker(q, conn, submitted)
    offer = _take_early_worker_offer!()
    offer === nothing && return nothing
    # The OS worker process is already running; let cold eager `configure_queue!` return.
    submitted === nothing || notify(submitted)

    if offer.protocol != _EARLY_WORKER_PROTOCOL
        _reject_early_worker!(offer, conn, nothing,
            ["protocol version (early worker uses $(offer.protocol); DynamicObjects expects $(_EARLY_WORKER_PROTOCOL))"])
        return nothing
    end

    if !isdefined(Malt, :ExternalProcess) || !hasmethod(Malt.Worker, Tuple{Integer,Any})
        _reject_early_worker!(offer, conn, nothing,
            ["Malt lacks running-process connect support (install the Malt fork carrying Malt.Worker(port, proc))"])
        return nothing
    end

    proc = Malt.ExternalProcess(offer.pid)
    retired = lock(conn.lock) do
        if Base.process_running(proc)
            _kill_at_exit!(proc, offer.pid, _WORKERS_EXITING)
            conn.connecting = proc
            conn.retired && kill(proc, Base.SIGKILL)
        end
        conn.retired || _WORKERS_EXITING[]
    end
    if retired
        _discard_early_worker!(offer, conn, proc)
        return nothing
    end

    ready_path = joinpath(offer.dir, "ready")
    timeout_s = Malt._default_connect_timeout()
    timedwait(timeout_s; pollint=0.01) do
        isfile(ready_path) || Base.process_exited(proc) || lock(() -> conn.retired, conn.lock) || _WORKERS_EXITING[]
    end
    if lock(() -> conn.retired, conn.lock) || _WORKERS_EXITING[]
        _discard_early_worker!(offer, conn, proc)
        return nothing
    end
    if !isfile(ready_path)
        if Base.process_exited(proc)
            err_text = _drain_raw_fd(offer.stderr_fd)
            offer.stderr_fd = Cint(-1)
            _discard_early_worker!(offer, conn, proc)
            @warn("DynamicObjects: early queue worker (pid $(offer.pid)) exited before announcing its port ($(_exit_status(proc))); starting a new worker",
                  stderr=err_text)
        else
            _reject_early_worker!(offer, conn, proc,
                ["startup timed out after $(timeout_s) s before the early worker announced its port"])
        end
        return nothing
    end

    ready = try
        _read_early_ready(ready_path)
    catch err
        _reject_early_worker!(offer, conn, proc,
            ["unreadable early-worker handshake metadata ($(sprint(showerror, err)))"])
        return nothing
    end

    # The launcher's pid can belong to a wrapper; the worker reports its own. A second name for
    # the process (not a reassignment of `proc`, which the closures above capture) keeps the
    # rest of this function free of a boxed, untyped variable.
    real_pid = ready.pid > 0 ? ready.pid : offer.pid
    worker_proc = real_pid == offer.pid ? proc : _track_reported_worker!(conn, real_pid)

    expected_preload = lock(() -> copy(q.worker_preload), q.lock)
    mismatches = _early_worker_mismatches(q, conn, expected_preload, ready)
    if !isempty(mismatches)
        _reject_early_worker!(offer, conn, worker_proc, mismatches)
        return nothing
    end

    port = ready.port
    token = try
        _read_early_token(offer.dir)
    catch err
        _reject_early_worker!(offer, conn, worker_proc,
            ["missing early-worker handshake token ($(sprint(showerror, err)))"])
        return nothing
    end
    sock = try
        _early_worker_handshake(port, token)
    catch err
        err_text = _drain_raw_fd(offer.stderr_fd)
        offer.stderr_fd = Cint(-1)
        _discard_early_worker!(offer, conn, worker_proc)
        @warn("DynamicObjects: ignoring early queue worker (pid $(real_pid)) and starting a new worker because connection handshake failed ($(sprint(showerror, err)))",
              stderr=err_text)
        return nothing
    end

    try; rm(offer.dir; recursive=true, force=true); catch; end
    out_io = _open_inherited_pipe(offer.stdout_fd); offer.stdout_fd = Cint(-1)
    err_io = _open_inherited_pipe(offer.stderr_fd); offer.stderr_fd = Cint(-1)

    try
        return Malt.Worker(port, worker_proc; socket=sock, pid=real_pid,
                           stdout=out_io, stderr=err_io,
                           monitor_stdout=false, monitor_stderr=false)
    catch err
        try; close(sock); catch; end
        out_io === nothing || try; close(out_io); catch; end
        err_io === nothing || try; close(err_io); catch; end
        _discard_early_worker!(offer, conn, worker_proc)
        @warn("DynamicObjects: could not attach to early queue worker (pid $(real_pid)); starting a new worker",
              exception=(err, catch_backtrace()))
        return nothing
    end
end

function _track_reported_worker!(conn, pid::Int32)
    proc = Malt.ExternalProcess(pid)
    lock(conn.lock) do
        Base.process_running(proc) && _kill_at_exit!(proc, pid, _WORKERS_EXITING)
        conn.connecting = proc
    end
    proc
end

# --- The handoff directory and the token handshake, as both sides use them --------------------

_read_early_token(dir::String) = String(strip(read(joinpath(dir, "token"), String)))

# The early worker writes its metadata to `ready.tmp`, then renames it to `ready` once it
# accepts connections, so the application never reads a partial file.
#
# The file is a header and NUL-separated key/value pairs: no path, flag or environment
# variable can contain NUL. A list repeats its key once per element, `preload:<uuid>` and
# `env:<name>` carry their name in the key, and a worker without an active project omits
# `project`. `Serialization` would rebuild the values by dispatching at run time on each one,
# through Base methods that Julia's own image holds uncompiled, so every application would
# compile them again; this format reads with code DynamicObjects compiles.
const _EARLY_READY_HEADER = "DynamicObjects early worker ready\0"

# Strings only: Julia's own image holds `print` compiled for them, not for `Char` or integers.
_ready_pair(io::IO, key::String, value::String) = print(io, key, "\0", value, "\0")
_ready_pair(io::IO, key::String, value::Integer) = _ready_pair(io, key, string(value))

function _write_early_ready(dir::String, ready::_EarlyReady)
    tmp = joinpath(dir, "ready.tmp")
    open(tmp, "w") do io
        print(io, _EARLY_READY_HEADER)
        _ready_pair(io, "protocol", ready.protocol)
        _ready_pair(io, "pid", ready.pid)
        _ready_pair(io, "port", ready.port)
        _ready_pair(io, "julia_exe", ready.julia_exe)
        _ready_pair(io, "sysimage", ready.sysimage)
        ready.project === nothing || _ready_pair(io, "project", ready.project)
        foreach(x -> _ready_pair(io, "load_path", x), ready.load_path)
        foreach(x -> _ready_pair(io, "depot_path", x), ready.depot_path)
        _ready_pair(io, "threads_default", ready.threads_default)
        _ready_pair(io, "threads_interactive", ready.threads_interactive)
        _ready_pair(io, "heap_size_hint", ready.heap_size_hint)
        foreach(x -> _ready_pair(io, "julia_flags", x), ready.julia_flags)
        foreach(x -> _ready_pair(io, "worker_flags", x), ready.worker_flags)
        foreach(((uuid, name),) -> _ready_pair(io, "preload:" * uuid, name), ready.preload)
        foreach(x -> _ready_pair(io, "preload_unresolved", x), ready.preload_unresolved)
        foreach(((name, value),) -> _ready_pair(io, "env:" * name, value), ready.env)
    end
    tmp
end
_publish_early_ready(dir::String, tmp::String) = mv(tmp, joinpath(dir, "ready"); force=true)

function _read_early_ready(path::String)
    text = read(path, String)
    startswith(text, _EARLY_READY_HEADER) ||
        return _EarlyReady(open(Serialization.deserialize, path)::Dict{String,Any})
    fields = split(SubString(text, ncodeunits(_EARLY_READY_HEADER) + 1), '\0')
    isodd(length(fields)) && isempty(last(fields)) ||
        throw(ArgumentError("the early worker's ready file ends inside a field"))
    protocol = 0
    pid = Int32(0)
    port::Union{Nothing,UInt16} = nothing
    julia_exe = ""
    sysimage = ""
    project::Union{Nothing,String} = nothing
    load_path = String[]
    depot_path = String[]
    threads_default = 0
    threads_interactive = 0
    heap_size_hint = 0
    julia_flags = String[]
    worker_flags = String[]
    preload = Tuple{String,String}[]
    preload_unresolved = String[]
    env = Dict{String,String}()
    for i in 1:2:length(fields)-1
        key, value = fields[i], fields[i+1]
        if key == "protocol"; protocol = parse(Int, value)
        elseif key == "pid"; pid = parse(Int32, value)
        elseif key == "port"; port = parse(UInt16, value)
        elseif key == "julia_exe"; julia_exe = String(value)
        elseif key == "sysimage"; sysimage = String(value)
        elseif key == "project"; project = String(value)
        elseif key == "load_path"; push!(load_path, value)
        elseif key == "depot_path"; push!(depot_path, value)
        elseif key == "threads_default"; threads_default = parse(Int, value)
        elseif key == "threads_interactive"; threads_interactive = parse(Int, value)
        elseif key == "heap_size_hint"; heap_size_hint = parse(Int, value)
        elseif key == "julia_flags"; push!(julia_flags, value)
        elseif key == "worker_flags"; push!(worker_flags, value)
        elseif startswith(key, "preload:"); push!(preload, (String(chopprefix(key, "preload:")), String(value)))
        elseif key == "preload_unresolved"; push!(preload_unresolved, value)
        elseif startswith(key, "env:"); env[String(chopprefix(key, "env:"))] = String(value)
        end
    end
    port === nothing && throw(ArgumentError("the early worker announced no port"))
    _EarlyReady(protocol, pid, port, julia_exe, sysimage, project, load_path, depot_path,
                threads_default, threads_interactive, heap_size_hint, julia_flags, worker_flags,
                preload, preload_unresolved, env)
end

# The application's side: send the token and wait for the early worker's `OK`.
function _early_worker_handshake(port::UInt16, token::String)
    sock = Malt.Sockets.connect(Malt.Sockets.localhost, port)
    try
        write(sock, string(token, '\n'))
        flush(sock)
        ack = readline(sock)
        ack == "OK" || error("unexpected handshake response $(repr(ack))")
        Malt.Sockets.nagle(sock, false)
        Malt.Sockets.quickack(sock, true)
        sock
    catch
        try; close(sock); catch; end
        rethrow()
    end
end

# --- The early worker's side ------------------------------------------------------------------
#
# `worker_startup.jl` loads DynamicObjects and calls `_run_early_worker`. It binds loopback
# TCP, advertises readiness and its actual runtime metadata in the private handoff directory,
# authenticates the launching application by its one-time token, preloads the requested
# packages and hands the authenticated socket to Malt's `serve(io)`.

# Malt's worker program, which `include` puts into `Main` at startup, defines `serve`. It is
# newer than the caller's world, so both the lookup and the call are made in the latest one.
_malt_serve(x) = Base.invokelatest(Base.invokelatest(getglobal, Main, :serve), x)

function _read_nul_list(path::String)
    isfile(path) || return String[]
    raw = read(path)
    isempty(raw) && return String[]
    out = String[]
    start = 1
    for i in eachindex(raw)
        if raw[i] == 0x00
            push!(out, String(raw[start:i-1]))
            start = i + 1
        end
    end
    start <= length(raw) && push!(out, String(raw[start:end]))
    out
end

function _consttime_equal(a::AbstractVector{UInt8}, b::AbstractVector{UInt8})
    length(a) == length(b) || return false
    diff = UInt8(0)
    @inbounds for i in eachindex(a, b)
        diff |= a[i] ⊻ b[i]
    end
    diff == 0x00
end

function _authenticate_client(io, token::String, read_timeout::Float64,
                              connected::Threads.Atomic{Bool})
    expected = codeunits(token)
    max_bytes = length(expected) + 2
    buf = UInt8[]
    sizehint!(buf, max_bytes)
    timer = Timer(read_timeout) do _
        try; close(io); catch; end
    end
    try
        while length(buf) < max_bytes
            eof(io) && return false
            b = read(io, UInt8)
            b == UInt8('\n') && break
            b == UInt8('\r') && continue
            push!(buf, b)
        end
        _consttime_equal(buf, expected) || return false
        Threads.atomic_cas!(connected, false, true) == false || return false
        write(io, "OK\n")
        flush(io)
        return true
    catch
        return false
    finally
        close(timer)
    end
end

function _parent_exited(parent_pid::Cint)
    Sys.isunix() || return false
    parent_pid > 1 || return false
    ccall(:getppid, Cint, ()) != parent_pid && return true
    ccall(:uv_kill, Cint, (Cint, Cint), parent_pid, Cint(0)) == Base.UV_ESRCH
end

function _resolve_preload_specs(specs::Vector{String})
    ids = Base.PkgId[]
    unresolved = String[]
    for spec in specs
        isempty(spec) && continue
        if occursin(':', spec)
            u, name = split(spec, ':'; limit=2)
            id = try
                Base.PkgId(Base.UUID(String(u)), String(name))
            catch
                nothing
            end
            if id === nothing
                push!(unresolved, spec)
            else
                id in ids || push!(ids, id)
            end
        else
            id = Base.identify_package(spec)
            if id === nothing || id.uuid === nothing
                push!(unresolved, spec)
            else
                id in ids || push!(ids, id)
            end
        end
    end
    ids, unresolved
end

# `Task(f)` runs `f` itself. `@async f()` and `Threads.@spawn :interactive f()` would each wrap
# it in a closure of their own, and the precompile workload, which runs without interactive
# threads, would compile only the first. This does what `Threads.@spawn :interactive` does.
function _spawn_early_task(f)
    task = Task(f)
    if Threads.nthreads(:interactive) > 0
        task.sticky = false
        Threads._spawn_set_thrpool(task, :interactive)
    end
    schedule(task)
end

# What the launcher handed the early worker, read once and removed from `ENV`.
struct _EarlyWorkerInputs
    dir::String
    protocol::Int
    timeout_s::Float64
    parent_pid::Cint
    token::String
    worker_flags::Vector{String}
    preload_specs::Vector{String}
    env::Dict{String,String}
    load_path::Vector{String}
    depot_path::Vector{String}
end

function _early_worker_inputs()
    dir = ENV["DO_EARLY_WORKER_DIR"]
    protocol = parse(Int, ENV["DO_EARLY_WORKER_PROTOCOL"])
    timeout_s = parse(Float64, get(ENV, "DO_EARLY_WORKER_TIMEOUT", "60"))
    parent_pid = Sys.isunix() ? ccall(:getppid, Cint, ()) : Cint(0)
    token = _read_early_token(dir)
    worker_flags = _read_nul_list(joinpath(dir, "worker_flags"))
    preload_specs = _read_nul_list(joinpath(dir, "preload"))
    for k in collect(keys(ENV))
        startswith(k, "DO_EARLY_WORKER_") && delete!(ENV, k)
    end
    env = Dict{String,String}(String(k) => String(v) for (k, v) in ENV)
    _EarlyWorkerInputs(dir, protocol, timeout_s, parent_pid, token, worker_flags, preload_specs,
                       env, String[String(x) for x in LOAD_PATH], String[String(x) for x in DEPOT_PATH])
end

function _early_worker_listen()
    port, server = Malt.Sockets.listenany(Malt.Sockets.localhost, 0)
    Malt.Sockets.nagle(server, false)
    Malt.Sockets.quickack(server, true)
    UInt16(port), server
end

function _early_ready_data(inputs::_EarlyWorkerInputs, port::UInt16,
                           preload_ids::Vector{Base.PkgId}, unresolved::Vector{String})
    _EarlyReady(inputs.protocol, Int32(getpid()), port, Base.julia_cmd().exec[1],
                unsafe_string(Base.JLOptions().image_file), Base.active_project(),
                inputs.load_path, inputs.depot_path,
                Threads.nthreads(:default), Threads.nthreads(:interactive),
                Int(Base.JLOptions().heap_size_hint),
                String[c for c in Base.julia_cmd().exec[2:end]], inputs.worker_flags,
                Tuple{String,String}[(string(id.uuid), id.name) for id in preload_ids],
                unresolved, inputs.env)
end

# Exit promptly if the launching application dies or never connects.
function _early_worker_watchdog(connected::Threads.Atomic{Bool}, deadline::Float64,
                                parent_pid::Cint, server, auth_ch::Channel{Any})
    Timer(0.25; interval=0.25) do t
        if connected[]
            close(t)
        elseif time() >= deadline || _parent_exited(parent_pid)
            close(t)
            try; close(server); catch; end
            try; close(auth_ch); catch; end
            exit(0)
        end
    end
end

# Accept connections until one client sends the token or the deadline passes, and put its
# socket into `auth_ch`; close `auth_ch` if none did. At most 32 checks run at once.
function _accept_early_client(server, token::String, connected::Threads.Atomic{Bool},
                              deadline::Float64, auth_ch::Channel{Any}, active::Threads.Atomic{Int})
    _spawn_early_task() do
        try
            while !connected[] && time() < deadline && isopen(server)
                io = try
                    Malt.Sockets.accept(server)
                catch
                    break
                end
                if connected[] || active[] >= 32
                    try; close(io); catch; end
                    continue
                end
                Threads.atomic_add!(active, 1)
                _spawn_early_task() do
                    adopted = false
                    try
                        rem = max(1.0, deadline - time())
                        if _authenticate_client(io, token, rem, connected)
                            adopted = true
                            try; close(server); catch; end
                            put!(auth_ch, io)
                        end
                    catch
                        # ignore rogue or disconnected clients
                    finally
                        Threads.atomic_sub!(active, 1)
                        adopted || try; close(io); catch; end
                    end
                end
            end
        finally
            connected[] || try; close(auth_ch); catch; end
        end
        nothing
    end
end

function _run_early_worker()
    empty!(ARGS)
    inputs = _early_worker_inputs()
    port, server = _early_worker_listen()
    connected = Threads.Atomic{Bool}(false)
    watchdog = nothing
    try
        preload_ids, preload_unresolved = _resolve_preload_specs(inputs.preload_specs)
        ready = _early_ready_data(inputs, port, preload_ids, preload_unresolved)
        _parent_exited(inputs.parent_pid) && exit(0)
        tmp = _write_early_ready(inputs.dir, ready)

        # Start the connection deadline once the worker is ready to accept connections so
        # `--timeout` bounds waiting for the app rather than cold Julia/stdlib startup.
        deadline = time() + inputs.timeout_s
        auth_ch = Channel{Any}(1)
        watchdog = _early_worker_watchdog(connected, deadline, inputs.parent_pid, server, auth_ch)
        _accept_early_client(server, inputs.token, connected, deadline, auth_ch, Threads.Atomic{Int}(0))
        _publish_early_ready(inputs.dir, tmp)

        Base.include(Main, joinpath(String(Malt.src_path), "worker.jl"))
        _init_preloaded_worker!(preload_ids)

        io = try
            take!(auth_ch)
        catch
            nothing
        end
        close(watchdog)
        io === nothing && exit(0)
        try
            _malt_serve(io)
        finally
            try; close(io); catch; end
        end
        exit(0)
    finally
        watchdog === nothing || try; close(watchdog); catch; end
        try; close(server); catch; end
    end
end
