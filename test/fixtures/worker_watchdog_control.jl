# Opt-in control: julia --startup-file=no test/fixtures/worker_watchdog_control.jl
# Only the disposable child below is expected to die.
include("worker_watchdog.jl")

function block_scheduler()
    Base.iolock_begin()
    while true
        ccall(:sleep, Cuint, (Cuint,), 60)
    end
end

if length(ARGS) == 2 && first(ARGS) == "--child"
    path = last(ARGS)
    with_watchdog("control"; seconds=2, capture=path) do checkpoint
        open(path, "w") do io
            redirect_stderr(io) do
                println(stderr, "redirected marker")
                flush(stderr)
                checkpoint("holding I/O lock")
                block_scheduler()
            end
        end
    end
elseif !Sys.iswindows()
    @assert with_watchdog(_ -> :ok, "normal"; seconds=2) == :ok
    mktempdir() do dir
        log = joinpath(dir, "control.log")
        capture = joinpath(dir, "stderr")
        cmd = `$(first(Base.julia_cmd().exec)) --startup-file=no --threads=1 $(@__FILE__) --child $capture`
        proc = open(log, "w") do io
            run(pipeline(cmd, stdout=io, stderr=io); wait=false)
        end
        # Leave room for the bounded macOS sampler and Julia's signal dump.
        ended = timedwait(() -> process_exited(proc), 60.0)
        ended === :ok || kill(proc, Base.SIGKILL)
        wait(proc)
        output = read(log, String)
        print(output)
        @assert ended === :ok && proc.termsignal == Base.SIGKILL
        @assert occursin("last stage: control / holding I/O lock", output)
        @assert occursin("redirected marker", output)
        @assert occursin("block_scheduler", output) || occursin("Call graph:", output)
        @assert occursin("STALL: ending test process", output)
    end
    println("Watchdog control passed")
end
