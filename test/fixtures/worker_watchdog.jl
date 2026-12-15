function with_watchdog(f, name; capture="", seconds=240)
    Sys.iswindows() && return f(identity)
    julia = first(Base.julia_cmd().exec)
    cmd = `$julia --startup-file=no --threads=1 --compile=min -O0 $(@__FILE__) $(getpid()) $seconds $capture`
    observer = open(cmd, "w", stdout)
    function checkpoint(stage)
        println(observer, name, " / ", stage)
        flush(observer)
    end
    try
        checkpoint("start")
        result = f(checkpoint)
        checkpoint("done")
        result
    finally
        # open(f, cmd, ...) sends SIGTERM on an exception, possibly even
        # while the observer is loading Julia. Let it drain the pipe instead.
        close(observer.in)
        success(observer) || error("worker watchdog failed: $observer")
    end
end

# macOS can take much longer to turn addresses into names than to gather
# them. We keep the parent alive while sampling, then ask Julia for a dump
# even if sample timed out or could not inspect the process.
function sample_stacks(parent; timeout=30.0)
    report = tempname()
    try
        cmd = `sample $parent 1 10 -file $report`
        sampler = run(pipeline(cmd; stdout, stderr); wait=false)
        if timedwait(() -> process_exited(sampler), timeout) === :timed_out
            println("sample timed out after $timeout s")
            kill(sampler, Base.SIGKILL)
        elseif !success(sampler)
            println("sample failed: ", sampler)
        end
        if isfile(report) && filesize(report) > 0
            # The call graph precedes the list of binary images.
            open(report) do io
                limit = 256 * 1024
                write(stdout, read(io, limit))
                filesize(io) > limit && println("\n[sample truncated at 256 KiB]")
            end
        else
            println("sample produced no report")
        end
    catch err
        println("sample unavailable: ", sprint(showerror, err))
    end
    flush(stdout)
end

# A separate process: neither the test scheduler nor its libuv lock has to
# make progress for the deadline, diagnostics or final SIGKILL to work.
function watch(parent, seconds, capture)
    still_parent() = ccall(:getppid, Cint, ()) == parent
    stage = "starting"
    reader = @async for line in eachline(stdin)
        stage = line
        println("worker check [$parent] ", stage)
        flush(stdout)
    end
    # EOF disarms us. Checkpoints never extend the absolute time limit.
    timedwait(() -> istaskdone(reader), seconds) === :ok && return fetch(reader)
    still_parent() || return
    try
        println("STALL: test process $parent after $seconds s, last stage: ", stage)
        flush(stdout)
        Sys.isapple() && sample_stacks(parent)
        still_parent() || return
        signal = Sys.isbsd() ? "-INFO" : "-USR1"
        run(ignorestatus(`kill $signal $parent`))
        sleep(5)
        # The signal dump goes to fd 2, which can still be the toy's file.
        if isfile(capture)
            println("Captured stderr (last 128 KiB):")
            open(capture) do io
                limit = 128 * 1024
                seek(io, max(0, filesize(io) - limit))
                write(stdout, read(io, limit))
            end
        end
    finally
        println("STALL: ending test process $parent")
        flush(stdout)
        still_parent() && ccall(:kill, Cint, (Cint, Cint), parent, Base.SIGKILL)
    end
    exit(1)
end

if abspath(PROGRAM_FILE) == @__FILE__
    watch(parse(Int, ARGS[1]), parse(Int, ARGS[2]), ARGS[3])
end
