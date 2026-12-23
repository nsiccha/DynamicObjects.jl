# Warm shared implementation paths with synthetic values. This module is private;
# the workload runs only while precompiling and launches no worker processes.
module _PrecompileWorkload
using ..DynamicObjects
using PrecompileTools: @compile_workload
const DO = DynamicObjects

@dynamicstruct struct Workload
    input::Int
    value = input + 1
    indexed(i::Int) = input + i
    @options(input) = 1:3
end

# The `with-queue-worker` handoff, both sides in this process over a loopback socket: the early
# worker's inputs, ready file, watchdog and token check, and the application's offer, ready
# file, settings comparison and handshake. The early worker and the application then run this
# code from the package image instead of compiling it at startup. The attach through Malt, the
# exit hooks and output forwarding need a running worker process, so they are compiled by
# signature.
function early_worker_handoff()
    id = DO._DYNAMICOBJECTS_PKGID
    dir = mktempdir()
    try
        write(joinpath(dir, "token"), repeat("0f", 32), '\n')
        write(joinpath(dir, "worker_flags"), "--threads=1,1\0")
        write(joinpath(dir, "preload"), string(id.uuid, ':', id.name), '\0', id.name, '\0')
        inputs = withenv(DO._early_worker_inputs, "DO_EARLY_WORKER_MODE" => "worker",
            "DO_EARLY_WORKER_DIR" => dir, "DO_EARLY_WORKER_PROTOCOL" => string(DO._EARLY_WORKER_PROTOCOL),
            "DO_EARLY_WORKER_TIMEOUT" => "60", "DO_EARLY_WORKER_DO_UUID" => string(id.uuid),
            "DO_EARLY_WORKER_DO_NAME" => id.name)
        port, server = DO._early_worker_listen()
        auth_ch = Channel{Any}(1)
        active = Threads.Atomic{Int}(0)
        # A connected watchdog closes itself on its first tick and never exits the process.
        watchdog = DO._early_worker_watchdog(Threads.Atomic{Bool}(true), time() + 60, Cint(0),
                                             server, auth_ch)
        sock = nothing
        io = nothing
        try
            ids, unresolved = DO._resolve_preload_specs(inputs.preload_specs)
            DO._parent_exited(inputs.parent_pid)
            ready = DO._early_ready_data(inputs, port, ids, unresolved)
            DO._publish_early_ready(dir, DO._write_early_ready(dir, ready))
            accepting = DO._accept_early_client(server, inputs.token, Threads.Atomic{Bool}(false),
                                                time() + 60, auth_ch, active)

            # The application: the offer `__init__` reads, then what the first worker start reads.
            withenv(DO._parse_env_offer!, "DO_EARLY_WORKER_MODE" => nothing,
                "DO_EARLY_WORKER_DIR" => dir, "DO_EARLY_WORKER_PID" => string(getpid()),
                "DO_EARLY_WORKER_PROTOCOL" => string(DO._EARLY_WORKER_PROTOCOL),
                "DO_EARLY_WORKER_STDOUT_FD" => "-1", "DO_EARLY_WORKER_STDERR_FD" => "-1")
            offered = DO._read_early_ready(joinpath(dir, "ready"))
            queue = DO.JobQueue()
            DO.configure_queue!(queue; workers=0, worker_exeflags=["--threads=1,1"])
            DO._early_worker_mismatches(queue, DO._WorkerConn(1), [id], offered)
            sock = DO._early_worker_handshake(offered.port, DO._read_early_token(dir))
            io = take!(auth_ch)
            timedwait(() -> istaskdone(accepting) && active[] == 0 && !isopen(watchdog), 10.0;
                      pollint=0.01)
        finally
            close(watchdog)
            sock === nothing || close(sock)
            io === nothing || close(io)
            try; close(server); catch; end
        end
    finally
        rm(dir; recursive=true, force=true)
    end

    # The attach and its process handles, when Malt can connect to a running worker.
    if isdefined(DO.Malt, :ExternalProcess) && hasmethod(DO.Malt.Worker, Tuple{Integer,Any})
        P = DO.Malt.ExternalProcess
        precompile(Base.process_running, (P,))
        precompile(Base.process_exited, (P,))
        precompile(DO._kill_at_exit!, (P, Int32, Threads.Atomic{Bool}))
        precompile(Tuple{DO._KillAtExit{P}})
        precompile(Tuple{DO._ForgetKillAtExit{P}})
        if isdefined(DO.Malt, :_PollExternalExit)
            precompile(Base.wait, (P,))
            precompile(Tuple{Type{DO.Malt._PollExternalExit}, P, Timer})
            precompile(Tuple{DO.Malt._PollExternalExit})
        end
        precompile(DO._exit_status, (P,))  # when the adopted worker dies
        attach = NamedTuple{(:socket, :pid, :stdout, :stderr, :monitor_stdout, :monitor_stderr),
            Tuple{DO.Malt.Sockets.TCPSocket, Int32, Base.PipeEndpoint, Base.PipeEndpoint, Bool, Bool}}
        precompile(Core.kwcall, (attach, Type{DO.Malt.Worker}, UInt16, P))
    end
    precompile(DO._adopt_early_worker, (DO.JobQueue, DO._WorkerConn, Base.Event))
    precompile(DO._adopt_early_worker, (DO.JobQueue, DO._WorkerConn, Nothing))
    precompile(DO._open_inherited_pipe, (Cint,))
    precompile(DO._forward_lines, (Base.PipeEndpoint, Symbol, Int32))
    precompile(DO._forward_lines, (Base.PipeEndpoint, Symbol, Int32, DO._WorkerStderr))
    # __init__ constructs the hook, possibly by dynamic dispatch in a system image.
    # Calling it at exit is a separate specialization.
    precompile(Tuple{Type{DO._CleanupOfferAtExit}, DO._EarlyWorkerOffer})
    precompile(Tuple{DO._CleanupOfferAtExit})
    precompile(DO._run_early_worker, ())
    precompile(DO._malt_serve, (DO.Malt.Sockets.TCPSocket,))
    nothing
end

@compile_workload begin
    let object = Workload(1000; __status__=nothing)
        object.value
        object.indexed(3)
        object.indexed(3)
        DO.property_settled(object, Val(:indexed), 1003, 3; option=true)
        property_options(object, :input)
        property_descriptors(Workload)
        property_descriptor(Workload, :value, DO.metafirst(Workload, :value))
        base = declaration_graph(Workload)
        value = declaration_node_id(base, Workload, :value)
        fragment = (;namespace="example",
            nodes=NamedTuple[(;id="request", kind=:operation, label="Request", metadata=(;))],
            edges=NamedTuple[(;id="read", kind=:depends_on, from="request", to=value, metadata=(;))])
        # A caller can supply a fragment directly or combine several of them.
        links = (;namespace="links", nodes=NamedTuple[], edges=fragment.edges)
        requests = (;namespace="requests", nodes=fragment.nodes, edges=NamedTuple[])
        declaration_graph(Workload; contributions=fragment)
        declaration_graph(Workload; contributions=(links, requests))
        declaration_graph(base, (links, requests))
        graph = declaration_graph(base, fragment)
        declaration_selection(graph, ["request"])
        declaration_selection(graph, "request"; boundaries=[value])
        # Types without option declarations use a different analysis constructor.
        DO._DeclarationAnalysis(Nothing)
        # Reflection and route builders can read declaration pairs through an
        # abstract container, even when the workload inlines these small calls.
        entry = Pair{Symbol,DO._DeclarationInfo}
        precompile(Base.indexed_iterate, (entry, Int))
        precompile(Base.indexed_iterate, (entry, Int, Int))
        precompile(DO.isfixed, (DO._DeclarationInfo,))
        precompile(get, (DO._DeclarationInfo, Symbol, Tuple{}))
        precompile(get, (DO._DeclarationInfo, Symbol, Nothing))
        remake(object)
        remake(object; input=2000)

        # Exercise the request address and reply framing in memory. The
        # blocking launch, worker initialization and pump entry points are
        # compiled by signature so no process or background task survives.
        address = DO._address(object)
        DO._packages!(Set{Base.PkgId}(), address)
        call = DO._WorkerCall(DO._worker_require, (Base.PkgId[],))
        DO._deserialized(take!(DO._serialized_buffer(call)))
        precompile(call, ())
        DO._push_event!(1, :done, address, "indexed(3)", typemax(Int))
        batch = DO._worker_take_events()
        DO._deserialized(only(batch)[5])
        DO.configure_queue!(DO.JobQueue(); workers=0, worker_start=:lazy, worker_preload=[DO])
        precompile(DO._spawn_worker!, (DO.JobQueue, DO._WorkerConn, Base.Event))
        precompile(DO._open_queue_worker, (DO._WorkerConn, Vector{String}, Vector{Base.PkgId}, Base.Event))
        precompile(DO._ensure_packages!, (DO._WorkerConn, DO._QueueWorker, Vector{Base.PkgId}))
        precompile(DO._actor_loop, (DO._WorkerConn,))
        precompile(DO._event_pump, (DO._WorkerConn, DO._QueueWorker))
        precompile(DO._init_preloaded_worker!, (Vector{Base.PkgId},))
        precompile(DO._worker_boot_info, ())
        precompile(DO._worker_take_events, ())
        precompile(DO.Malt.remote_call, (typeof(Base.invokelatest), DO.Malt.Worker, DO._WorkerCall))
        precompile(DO._worker_require, (Vector{Base.PkgId},))
        precompile(DO._worker_control_loop, ())
        # The worker side of `worker_startup.jl` and both process handles' exit hooks.
        precompile(DO._serve_preloaded_worker, (DO.Malt.Sockets.TCPServer, Vector{String}))
        precompile(DO._malt_serve, (DO.Malt.Sockets.TCPServer,))
        precompile(DO._kill_at_exit!, (Base.Process, Int32, Threads.Atomic{Bool}))
        precompile(Tuple{DO._KillAtExit{Base.Process}})
        precompile(Tuple{DO._ForgetKillAtExit{Base.Process}})
        # The early worker launcher exists on Unix only.
        Sys.isunix() && early_worker_handoff()
    end
end
end
