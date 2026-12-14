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

function _capture_early_worker_offer!()
    offer = lock(_EARLY_WORKER_LOCK) do
        parsed = _parse_env_offer!()
        _EARLY_WORKER_OFFER[] = parsed
        parsed
    end
    offer === nothing || atexit(() -> _cleanup_unclaimed_offer!(offer))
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

function _early_worker_mismatches(q, conn, expected_preload::Vector{Base.PkgId}, ready::Dict{String,Any})
    diffs = String[]

    # 1. Protocol version
    proto = get(ready, "protocol", 0)
    proto == _EARLY_WORKER_PROTOCOL ||
        push!(diffs, "protocol version (early worker has $(proto); expected $(_EARLY_WORKER_PROTOCOL))")

    # 2. Julia executable
    w_exe = String(get(ready, "julia_exe", ""))
    a_exe = Base.julia_cmd().exec[1]
    _norm_existing_path(w_exe) == _norm_existing_path(a_exe) ||
        push!(diffs, "Julia executable (early worker runs $(w_exe); app runs $(a_exe))")

    count, custom = lock(() -> (max(q.workers, 1), q.worker_exeflags), q.lock)
    custom_flags = custom === nothing ? String[] : custom
    parsed_custom = _parse_worker_flags(custom_flags)
    parsed_app = _parse_worker_flags(Base.julia_cmd().exec[2:end])
    parsed_w_cmd = _parse_worker_flags(String[String(x) for x in get(ready, "julia_flags", String[])])
    parsed_w_custom = _parse_worker_flags(String[String(x) for x in get(ready, "worker_flags", String[])])

    # 3. Sysimage
    expected_sys = parsed_custom.sysimage === nothing ?
        unsafe_string(Base.JLOptions().image_file) : parsed_custom.sysimage
    w_sys = String(get(ready, "sysimage", ""))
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
    w_proj = get(ready, "project", nothing)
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
    w_threads = (Int(get(ready, "threads_default", 0)), Int(get(ready, "threads_interactive", 0)))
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
    w_hint = Int(get(ready, "heap_size_hint", 0))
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
    w_load = String[String(x) for x in get(ready, "load_path", String[])]
    w_load == LOAD_PATH ||
        push!(diffs, "LOAD_PATH (early worker has $(repr(w_load)); app has $(repr(LOAD_PATH)))")
    w_depot = String[String(x) for x in get(ready, "depot_path", String[])]
    w_depot == DEPOT_PATH ||
        push!(diffs, "DEPOT_PATH (early worker has $(repr(w_depot)); app has $(repr(DEPOT_PATH)))")

    # 10. Preloaded packages
    unresolved = String[String(x) for x in get(ready, "preload_unresolved", String[])]
    isempty(unresolved) ||
        push!(diffs, "unresolved preload packages ($(join(unresolved, ", ")))")
    w_preload = Set{Base.PkgId}(Base.PkgId(Base.UUID(u), name) for (u, name) in get(ready, "preload", Tuple{String,String}[]))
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
    w_env = get(ready, "env", Dict{String,String}())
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
        open(Serialization.deserialize, ready_path)::Dict{String,Any}
    catch err
        _reject_early_worker!(offer, conn, proc,
            ["unreadable early-worker handshake metadata ($(sprint(showerror, err)))"])
        return nothing
    end

    real_pid = Int32(get(ready, "pid", offer.pid))
    if real_pid != offer.pid
        proc = Malt.ExternalProcess(real_pid)
        lock(conn.lock) do
            Base.process_running(proc) && _kill_at_exit!(proc, real_pid, _WORKERS_EXITING)
            conn.connecting = proc
        end
    end

    expected_preload = lock(() -> copy(q.worker_preload), q.lock)
    mismatches = _early_worker_mismatches(q, conn, expected_preload, ready)
    if !isempty(mismatches)
        _reject_early_worker!(offer, conn, proc, mismatches)
        return nothing
    end

    port = UInt16(ready["port"])
    token = try
        strip(read(joinpath(offer.dir, "token"), String))
    catch err
        _reject_early_worker!(offer, conn, proc,
            ["missing early-worker handshake token ($(sprint(showerror, err)))"])
        return nothing
    end
    payload = string(token, '\n')
    sock = try
        s = Malt.Sockets.connect(Malt.Sockets.localhost, port)
        write(s, payload)
        flush(s)
        ack = readline(s)
        ack == "OK" || error("unexpected handshake response $(repr(ack))")
        Malt.Sockets.nagle(s, false)
        Malt.Sockets.quickack(s, true)
        s
    catch err
        err_text = _drain_raw_fd(offer.stderr_fd)
        offer.stderr_fd = Cint(-1)
        _discard_early_worker!(offer, conn, proc)
        @warn("DynamicObjects: ignoring early queue worker (pid $(real_pid)) and starting a new worker because connection handshake failed ($(sprint(showerror, err)))",
              stderr=err_text)
        return nothing
    end

    try; rm(offer.dir; recursive=true, force=true); catch; end
    out_io = _open_inherited_pipe(offer.stdout_fd); offer.stdout_fd = Cint(-1)
    err_io = _open_inherited_pipe(offer.stderr_fd); offer.stderr_fd = Cint(-1)

    try
        return Malt.Worker(port, proc; socket=sock, pid=real_pid,
                           stdout=out_io, stderr=err_io,
                           monitor_stdout=false, monitor_stderr=false)
    catch err
        try; close(sock); catch; end
        out_io === nothing || try; close(out_io); catch; end
        err_io === nothing || try; close(err_io); catch; end
        _discard_early_worker!(offer, conn, proc)
        @warn("DynamicObjects: could not attach to early queue worker (pid $(real_pid)); starting a new worker",
              exception=(err, catch_backtrace()))
        return nothing
    end
end
