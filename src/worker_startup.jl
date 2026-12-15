# Entry point for a cold queue worker with explicit preloads, and for an early
# worker launched beside the application process by `with-queue-worker`.
#
# This program defines no functions. A method defined by a script is held by no
# package image or system image, so it would be compiled again in every worker.
# Everything that runs once DynamicObjects is loaded lives in DynamicObjects
# (`_serve_preloaded_worker`, `_run_early_worker`) and its precompile workload
# runs it. What remains here is top-level code, which Julia interprets. The
# whole `if` is one top-level statement with one world age, so what it loads
# (Malt's `Main.Sockets`, DynamicObjects' functions) is reached through
# `Core.eval`, which runs in the newest world.
#
# In early-worker mode (`DO_EARLY_WORKER_MODE=worker`), load DynamicObjects and
# hand over to `_run_early_worker`: it binds loopback TCP, advertises readiness
# and its runtime metadata in the private handoff directory, authenticates the
# launching application by its one-time token, preloads the requested packages
# and serves Malt's protocol on the authenticated socket. It does not return.
#
# In Malt-spawned mode, Malt appends its worker program as the last argument.
# Listen and announce the port before DynamicObjects loads, so the parent's
# connection deadline does not include that load and application initializers
# cannot write to stdout first; then serve from DynamicObjects.
if get(ENV, "DO_EARLY_WORKER_MODE", "") == "worker"
    Core.eval(Base.require(Base.PkgId(Base.UUID(get(ENV, "DO_EARLY_WORKER_DO_UUID", "")),
                                      get(ENV, "DO_EARLY_WORKER_DO_NAME", ""))),
              :(_run_early_worker()))
else
    let malt_program = pop!(ARGS), ready_file = popfirst!(ARGS),
        do_id = Base.PkgId(Base.UUID(popfirst!(ARGS)), popfirst!(ARGS)),
        packages = copy(ARGS)
        empty!(ARGS)
        Base.include(Main, malt_program)
        sockets = Core.eval(Main, :Sockets)
        port_server = sockets.listenany(0)
        server = port_server[2]
        try
            sockets.nagle(server, false)
            sockets.quickack(server, true)
            touch(ready_file)
            println(stdout, port_server[1])
            flush(stdout)
            Core.eval(Base.require(do_id), Expr(:call, :_serve_preloaded_worker, server, packages))
        finally
            close(server)
        end
    end
end
