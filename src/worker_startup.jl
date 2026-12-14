# Entry point for a cold queue worker with explicit preloads, and for an early
# worker launched beside the application process by `with-queue-worker`.
# In Malt-spawned mode, Malt appends its worker program as the last argument;
# use its normal message server and give it a listening socket before
# application initializers can write to stdout.
# In early-worker mode (`DO_EARLY_WORKER_MODE=worker`), bind loopback TCP,
# advertise readiness and actual runtime metadata into the private handoff
# directory, authenticate the launching application via its one-time token,
# preload the requested packages, and hand the authenticated socket to Malt's
# `serve(io)`.
module DynamicObjectsWorkerStartup

function run()
    if get(ENV, "DO_EARLY_WORKER_MODE", "") == "worker"
        run_early()
        return nothing
    end
    malt_program = pop!(ARGS)
    ready_file = popfirst!(ARGS)
    packages = Base.PkgId[]
    for (uuid, name) in Iterators.partition(ARGS, 2)
        push!(packages, Base.PkgId(Base.UUID(uuid), name))
    end
    empty!(ARGS)
    Base.include(Main, malt_program)
    Base.invokelatest(serve, ready_file, packages)
end

function serve(ready_file, packages)
    sockets = Main.Sockets
    port, server = sockets.listenany(0)
    try
        sockets.nagle(server, false)
        sockets.quickack(server, true)
        touch(ready_file)
        println(stdout, port)
        flush(stdout)

        do_id = popfirst!(packages)
        do_module = Base.require(do_id)
        Base.invokelatest(_init_preloaded, do_module, packages)
        Main.serve(server)
    finally
        close(server)
    end
end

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

function _spawn_early_task(f)
    if Threads.nthreads(:interactive) > 0
        Threads.@spawn :interactive f()
    else
        @async f()
    end
end

function run_early()
    dir = ENV["DO_EARLY_WORKER_DIR"]
    protocol = parse(Int, ENV["DO_EARLY_WORKER_PROTOCOL"])
    timeout_s = parse(Float64, get(ENV, "DO_EARLY_WORKER_TIMEOUT", "60"))
    do_id = Base.PkgId(Base.UUID(ENV["DO_EARLY_WORKER_DO_UUID"]), ENV["DO_EARLY_WORKER_DO_NAME"])
    parent_pid = Sys.isunix() ? ccall(:getppid, Cint, ()) : Cint(0)
    empty!(ARGS)

    token = strip(read(joinpath(dir, "token"), String))
    worker_flags = _read_nul_list(joinpath(dir, "worker_flags"))
    preload_specs = _read_nul_list(joinpath(dir, "preload"))

    for k in collect(keys(ENV))
        startswith(k, "DO_EARLY_WORKER_") && delete!(ENV, k)
    end
    env_snapshot = Dict{String,String}(String(k) => String(v) for (k, v) in ENV)
    load_path = String[String(x) for x in LOAD_PATH]
    depot_path = String[String(x) for x in DEPOT_PATH]

    pushfirst!(LOAD_PATH, "@stdlib")
    sockets = Base.require(Base.PkgId(Base.UUID("6462fe0b-24de-5631-8697-dd941f90decc"), "Sockets"))
    serialization = Base.require(Base.PkgId(Base.UUID("9e88b42a-f829-5b0c-bbe9-9e923198166b"), "Serialization"))
    popfirst!(LOAD_PATH)

    # Enter the post-stdlib world age so `Sockets` and `Serialization` methods (including
    # `isopen`, `close`, `accept`, `eof`, `read`, `write`) are visible here and inside
    # tasks spawned on the interactive thread or libuv timer loop.
    Base.invokelatest(_run_early_body, sockets, serialization, dir, protocol, timeout_s,
                      do_id, parent_pid, token, worker_flags, preload_specs,
                      env_snapshot, load_path, depot_path)
end

_malt_worker_path(do_module) = joinpath(String(do_module.Malt.src_path), "worker.jl")
_init_preloaded(do_module, preload_ids) = do_module._init_preloaded_worker!(preload_ids)
_serve_early(io) = Main.serve(io)

function _run_early_body(sockets, serialization, dir::String, protocol::Int,
                         timeout_s::Float64, do_id::Base.PkgId, parent_pid::Cint,
                         token::AbstractString, worker_flags::Vector{String},
                         preload_specs::Vector{String}, env_snapshot::Dict{String,String},
                         load_path::Vector{String}, depot_path::Vector{String})
    token_str = String(token)
    port, server = sockets.listenany(sockets.localhost, 0)
    connected = Threads.Atomic{Bool}(false)
    watchdog = nothing
    try
        sockets.nagle(server, false)
        sockets.quickack(server, true)

        preload_ids, preload_unresolved = _resolve_preload_specs(preload_specs)

        ready_data = Dict{String,Any}(
            "protocol" => protocol,
            "pid" => Int32(getpid()),
            "port" => UInt16(port),
            "julia_exe" => Base.julia_cmd().exec[1],
            "sysimage" => unsafe_string(Base.JLOptions().image_file),
            "project" => Base.active_project(),
            "load_path" => load_path,
            "depot_path" => depot_path,
            "threads_default" => Threads.nthreads(:default),
            "threads_interactive" => Threads.nthreads(:interactive),
            "heap_size_hint" => Int(Base.JLOptions().heap_size_hint),
            "julia_flags" => String[c for c in Base.julia_cmd().exec[2:end]],
            "worker_flags" => worker_flags,
            "preload" => Tuple{String,String}[(string(id.uuid), id.name) for id in preload_ids],
            "preload_unresolved" => preload_unresolved,
            "env" => env_snapshot,
        )

        _parent_exited(parent_pid) && exit(0)

        tmp = joinpath(dir, "ready.tmp")
        open(tmp, "w") do io
            serialization.serialize(io, ready_data)
        end

        # Start the connection deadline once the worker is ready to accept connections so
        # `--timeout` bounds waiting for the app rather than cold Julia/stdlib startup.
        deadline = time() + timeout_s
        auth_ch = Channel{Any}(1)
        active_auth = Threads.Atomic{Int}(0)

        # Exit promptly if the launching application dies or never connects.
        watchdog = Timer(0.25; interval=0.25) do t
            if connected[]
                close(t)
            elseif time() >= deadline || _parent_exited(parent_pid)
                close(t)
                try; close(server); catch; end
                try; close(auth_ch); catch; end
                exit(0)
            end
        end

        _spawn_early_task() do
            try
                while !connected[] && time() < deadline && isopen(server)
                    io = try
                        sockets.accept(server)
                    catch
                        break
                    end
                    if connected[] || active_auth[] >= 32
                        try; close(io); catch; end
                        continue
                    end
                    Threads.atomic_add!(active_auth, 1)
                    _spawn_early_task() do
                        adopted = false
                        try
                            rem = max(1.0, deadline - time())
                            if _authenticate_client(io, token_str, rem, connected)
                                adopted = true
                                try; close(server); catch; end
                                put!(auth_ch, io)
                            end
                        catch
                            # ignore rogue or disconnected clients
                        finally
                            Threads.atomic_sub!(active_auth, 1)
                            adopted || try; close(io); catch; end
                        end
                    end
                end
            finally
                connected[] || try; close(auth_ch); catch; end
            end
            nothing
        end

        mv(tmp, joinpath(dir, "ready"); force=true)

        do_module = Base.require(do_id)
        malt_worker = Base.invokelatest(_malt_worker_path, do_module)
        Base.include(Main, malt_worker)
        Base.invokelatest(_init_preloaded, do_module, preload_ids)

        io = try
            take!(auth_ch)
        catch
            nothing
        end
        watchdog === nothing || close(watchdog)
        io === nothing && exit(0)
        try
            Base.invokelatest(_serve_early, io)
        finally
            try; close(io); catch; end
        end
        exit(0)
    finally
        watchdog === nothing || try; close(watchdog); catch; end
        try; close(server); catch; end
    end
end

end

DynamicObjectsWorkerStartup.run()
