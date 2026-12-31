using TestItemRunner

@testitem "early worker: _parse_env_offer! leaves worker-mode handoff env intact" tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects

worker_env = (
    "DO_EARLY_WORKER_MODE" => "worker",
    "DO_EARLY_WORKER_DIR" => "/tmp/do-early-worker-test",
    "DO_EARLY_WORKER_PROTOCOL" => "1",
    "DO_EARLY_WORKER_TIMEOUT" => "60",
    "DO_EARLY_WORKER_DO_UUID" => string(DO._DYNAMICOBJECTS_PKGID.uuid),
    "DO_EARLY_WORKER_DO_NAME" => DO._DYNAMICOBJECTS_PKGID.name,
)
withenv(worker_env...) do
    @test DO._parse_env_offer!() === nothing
    for (k, v) in worker_env
        @test get(ENV, k, nothing) == v
    end
end

# Positive control: app-side handoff (without DO_EARLY_WORKER_MODE=worker) captures the
# offer and removes all DO_EARLY_WORKER_* variables from ENV.
app_env = (
    "DO_EARLY_WORKER_MODE" => nothing,
    "DO_EARLY_WORKER_DIR" => "/tmp/do-early-app-test",
    "DO_EARLY_WORKER_PID" => "424242",
    "DO_EARLY_WORKER_PROTOCOL" => "1",
    "DO_EARLY_WORKER_STDOUT_FD" => "-1",
    "DO_EARLY_WORKER_STDERR_FD" => "-1",
)
withenv(app_env...) do
    offer = DO._parse_env_offer!()
    @test offer isa DO._EarlyWorkerOffer
    @test offer.dir == "/tmp/do-early-app-test"
    @test offer.pid == Int32(424242)
    @test offer.protocol == 1
    @test !any(k -> startswith(k, "DO_EARLY_WORKER_"), keys(ENV))
end
end

@testmodule EarlyWorkerFixtures begin
using DynamicObjects
export launcher_setup, run_launcher

function launcher_setup(dir)
    fixtures = joinpath(@__DIR__, "fixtures", "workers")
    julia_exe = first(Base.julia_cmd().exec)
    project = Base.active_project()
    load_path = join(unique(vcat(LOAD_PATH, [fixtures])), ":")
    launcher = DynamicObjects.install_worker_launcher(joinpath(dir, "with-queue-worker"))
    (; launcher, julia_exe, project, load_path)
end

function run_launcher(cmd)
    out, err = IOBuffer(), IOBuffer()
    proc = run(pipeline(ignorestatus(cmd); stdout=out, stderr=err))
    out_str, err_str = String(take!(out)), String(take!(err))
    success(proc) || error("Launcher failed: $cmd\nSTDOUT:\n$out_str\nSTDERR:\n$err_str")
    out_str, err_str
end
end

@testitem "early worker: takeover succeeds when DynamicObjects initializes before worker_startup.jl" tags=[:core, :workers] setup=[EarlyWorkerFixtures] begin
if !Sys.isunix()
    @test_skip "early worker launcher is Unix-only"
else
    mktempdir() do dir
        (; launcher, julia_exe, project, load_path) = launcher_setup(dir)
        sysimage = unsafe_string(Base.JLOptions().image_file)
        # Loading DynamicObjects via -L runs DynamicObjects.__init__() before
        # worker_startup.jl executes, matching a system image holding DynamicObjects.
        preload_do = joinpath(dir, "preload_do.jl")
        write(preload_do, "using DynamicObjects\n")

        app_script = joinpath(dir, "app_preinit.jl")
        write(app_script, """
        using DynamicObjects, WorkerToy
        const DO = DynamicObjects

        early_pid = DO._EARLY_WORKER_OFFER[] === nothing ? Int32(0) : DO._EARLY_WORKER_OFFER[].pid
        @assert early_pid > 0 "expected early worker offer captured at __init__"
        @assert !any(k -> startswith(k, "DO_EARLY_WORKER_"), keys(ENV)) "handoff env should be cleared at __init__"

        # A package image can inline the constructor where a system image dispatches
        # to it. Exercise the standalone method without registering a second hook.
        offer = DO._EARLY_WORKER_OFFER[]
        @assert Base.inferencebarrier(DO._CleanupOfferAtExit)(offer).offer === offer

        t0 = time()
        DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy],
                            worker_exeflags=["-t", "1,1", "-J", $(repr(sysimage)), "-L", $(repr(preload_do))])
        t = Toy(3, mktempdir())
        res = t.square(4)
        @assert res.value == 48
        @assert res.pid == early_pid "expected adopted early worker (\$early_pid), got \$(res.pid)"
        @assert DO.worker_status().pid == early_pid
        # Let Malt's 0.5 s ExternalProcess wait timer tick before shutting down so any
        # uncompiled wait-polling task closure surfaces in `--trace-compile`.
        rem = 0.7 - (time() - t0)
        rem > 0 && sleep(rem)
        DO.configure_queue!(; workers=0)
        println("PREINIT_TAKEOVER_OK ", early_pid)
        """)

        app_trace = joinpath(dir, "app.trace")
        cmd = addenv(
            `$launcher --preload=WorkerToy --worker --threads=1,1 --sysimage=$sysimage -L $preload_do -- $julia_exe --startup-file=no --sysimage=$sysimage --project=$project --trace-compile=$app_trace -L $preload_do $app_script`,
            "JULIA_LOAD_PATH" => load_path,
        )
        out_str, err_str = run_launcher(cmd)
        @test occursin("PREINIT_TAKEOVER_OK ", out_str)
        trace = read(app_trace, String)
        @test occursin("precompile(", trace)
        @test !occursin("Tuple{Type{DynamicObjects._CleanupOfferAtExit}, DynamicObjects._EarlyWorkerOffer}", trace)
        if isdefined(DynamicObjects.Malt, :_PollExternalExit)
            @test !occursin("Malt.ExternalProcess}, Base.Timer", trace)
            @test !occursin("_PollExternalExit", trace)
        end
        @test !occursin("early queue worker", err_str)
        @test !occursin("ArgumentError", err_str)
    end
end
end

@testitem "early worker: install_worker_launcher writes executable script and respects force" tags=[:core, :workers] begin
using DynamicObjects
const DO = DynamicObjects

dir = mktempdir()
try
    dest = joinpath(dir, "bin", "with-queue-worker")
    written = DO.install_worker_launcher(dest)
    @test written == abspath(dest)
    @test isfile(written)
    Sys.isunix() && @test (filemode(written) & 0o111) != 0
    src = read(written, String)
    @test occursin("DO_EARLY_WORKER_MODE=worker", src)
    @test !occursin("@@PROTOCOL@@", src)
    @test !occursin("@@WORKER_STARTUP_SOURCE@@", src)
    @test_throws ArgumentError DO.install_worker_launcher(dest; force=false)
    @test DO.install_worker_launcher(dest; force=true) == written
finally
    rm(dir; recursive=true, force=true)
end
end

@testitem "early worker: launcher starts beside app, takes over on match, forwards stdio, exit status, and restarts normally" tags=[:core, :workers] setup=[EarlyWorkerFixtures] begin
if !Sys.isunix()
    @test_skip "early worker launcher is Unix-only"
else
mktempdir() do dir
    (; launcher, julia_exe, project, load_path) = launcher_setup(dir)

    # 1. Happy path: exact takeover with preload, stdout/stderr, shouts (SIGKILL), exits(7), and restart
    app_script = joinpath(dir, "app_happy.jl")
    write(app_script, """
    using DynamicObjects, WorkerToy
    const DO = DynamicObjects
    const TB = DO.Treebars

    early_pid = DO._EARLY_WORKER_OFFER[] === nothing ? Int32(0) : DO._EARLY_WORKER_OFFER[].pid
    @assert early_pid > 0 "expected early worker offer captured at __init__"
    @assert !haskey(ENV, "DO_EARLY_WORKER_DIR") "handoff env should be cleared at __init__"

    DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy],
                        worker_exeflags=["--threads=1,1"])
    t = Toy(3, mktempdir())
    node = TB.initialize_progress!(:state; description="early-first")
    res = DO.fetchindex!(node, t.square, 4)
    @assert res.value == 48
    @assert res.pid == early_pid "expected computation to run in adopted early worker (\$early_pid), got \$(res.pid)"
    @assert DO.worker_status().pid == early_pid
    @assert !occursin(r"Loading packages: [^\\n]*WorkerToy", TB.render_text(node))

    # Adopted worker crash via SIGKILL captures full stderr tail including unterminated line and signal name
    err = try
        t.shouts(10)
        nothing
    catch e
        e
    end
    @assert err isa ComputeAbandoned "expected ComputeAbandoned, got \$(typeof(err))"
    @assert occursin("killed by signal 9 (SIGKILL)", err.reason) "unexpected reason: \$(err.reason)"
    @assert occursin("toy line 1 of 10", err.worker_stderr)
    @assert occursin("toy line 10 of 10", err.worker_stderr)

    # Replacement after crash is a fresh normal worker (different PID, no second adoption)
    res2 = t.square(5)
    @assert res2.value == 75
    @assert res2.pid != early_pid && res2.pid != getpid()
    DO.configure_queue!(; workers=0)
    println("HAPPY_OK ", early_pid, " ", res2.pid)
    """)

    cmd = addenv(
        `$launcher --preload=WorkerToy --worker --threads=1,1 -- $julia_exe --startup-file=no --project=$project $app_script`,
        "JULIA_LOAD_PATH" => load_path,
    )
    out_str, err_str = run_launcher(cmd)
    @test occursin("HAPPY_OK ", out_str)
    @test occursin("toy stdout only", out_str)
    @test occursin(r"\[Worker \d+\]: toy line 10 of 10", err_str)
    @test !occursin("WARNING: Detected access to binding", err_str)

    # 2. Empty preload + default flags + exit code 7 reporting + restart_worker! "was stopped"
    app_default = joinpath(dir, "app_default.jl")
    write(app_default, """
    using DynamicObjects, WorkerToy
    const DO = DynamicObjects

    early_pid = DO._EARLY_WORKER_OFFER[].pid
    DO.configure_queue!(; workers=1, worker_start=:now)
    t = Toy(2, mktempdir())
    res = t.square(3)
    @assert res.value == 18
    @assert res.pid == early_pid "expected default-flag early worker (\$early_pid), got \$(res.pid)"

    # Non-zero exit code reported via waitpid reaping on adopted child
    err = try
        t.exits(7)
        nothing
    catch e
        e
    end
    @assert err isa ComputeAbandoned
    @assert occursin("with exit code 7", err.reason) "unexpected exit status: \$(err.reason)"
    DO.configure_queue!(; workers=0)
    println("DEFAULT_OK ", early_pid)
    """)

    cmd2 = addenv(
        `$launcher -- $julia_exe --startup-file=no --project=$project --threads=1,1 $app_default`,
        "JULIA_LOAD_PATH" => load_path,
    )
    out2 = read(cmd2, String)
    @test occursin("DEFAULT_OK ", out2)

    # 3. restart_worker! on adopted early worker reports "was stopped" and starts a normal replacement
    app_restart = joinpath(dir, "app_restart.jl")
    gate_dir = mktempdir(dir)
    write(app_restart, """
    using DynamicObjects, WorkerToy
    const DO = DynamicObjects

    early_pid = DO._EARLY_WORKER_OFFER[].pid
    DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy],
                        worker_exeflags=["--threads=1,1"])
    t = Toy(2, mktempdir())
    p = memoize!(t.gated, 1; dir=$(repr(gate_dir)), fetch=identity)
    t0 = time()
    while !isfile(joinpath($(repr(gate_dir)), "started_1_1"))
        time() - t0 < 60 || error("gated computation did not start")
        sleep(0.02)
    end
    @assert DO.worker_status().pid == early_pid
    DO.restart_worker!()
    err = try
        fetch(p)
        nothing
    catch e
        e
    end
    @assert err isa ComputeAbandoned && occursin("was stopped", err.reason) "unexpected reason: \$(err)"
    res = t.square(2)
    @assert res.pid != early_pid && res.pid != getpid()
    DO.configure_queue!(; workers=0)
    println("RESTART_OK ", early_pid, " ", res.pid)
    """)
    cmd3 = addenv(
        `$launcher --preload=WorkerToy --worker --threads=1,1 -- $julia_exe --startup-file=no --project=$project $app_restart`,
        "JULIA_LOAD_PATH" => load_path,
    )
    out3 = read(cmd3, String)
    @test occursin("RESTART_OK ", out3)
end
end
end

@testitem "early worker: mismatches stop the early worker, print what differed, and start a normal worker" tags=[:core, :workers] setup=[EarlyWorkerFixtures] begin
if !Sys.isunix()
    @test_skip "early worker launcher is Unix-only"
else
mktempdir() do dir
    (; launcher, julia_exe, project, load_path) = launcher_setup(dir)

    function run_mismatch_case(name, launcher_args, app_body)
        script = joinpath(dir, "mismatch_$(name).jl")
        write(script, """
        using DynamicObjects, WorkerToy
        const DO = DynamicObjects
        early_pid = DO._EARLY_WORKER_OFFER[].pid
        $app_body
        res = Toy(2, mktempdir()).square(3)
        @assert res.value == 18
        @assert res.pid != early_pid "expected mismatch to reject early worker \$early_pid"
        @assert res.pid != getpid()
        # Early worker must have been stopped and reaped
        t0 = time()
        while ccall(:uv_kill, Cint, (Cint, Cint), early_pid, Cint(0)) == 0 && time() - t0 < 5
            ccall(:waitpid, Cint, (Cint, Ptr{Cint}, Cint), early_pid, C_NULL, Cint(1))
            sleep(0.02)
        end
        @assert ccall(:uv_kill, Cint, (Cint, Cint), early_pid, Cint(0)) == Base.UV_ESRCH "early worker \$early_pid still alive"
        DO.configure_queue!(; workers=0)
        println("MISMATCH_OK_", $(repr(name)))
        """)
        cmd = addenv(
            `$launcher $launcher_args -- $julia_exe --startup-file=no --project=$project $script`,
            "JULIA_LOAD_PATH" => load_path,
        )
        out_s, err_s = run_launcher(cmd)
        @test occursin("MISMATCH_OK_" * name, out_s)
        err_s
    end

    # End-to-end subprocess mismatch checks: real rejection, worker killed/reaped, fallback works
    # 1. Threads mismatch
    err = run_mismatch_case("threads",
        ["--preload=WorkerToy", "--worker", "--threads=2,1"],
        """DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy], worker_exeflags=["--threads=1,1"])""")
    @test occursin("threads", err)

    # 2. Environment mismatch (must name variable, never print secret value)
    err = run_mismatch_case("env",
        ["--preload=WorkerToy", "--worker", "--threads=1,1"],
        """
        ENV["DO_EARLY_TEST_SECRET_KEY"] = "super-secret-value-never-log"
        DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy], worker_exeflags=["--threads=1,1"])
        """)
    @test occursin("DO_EARLY_TEST_SECRET_KEY", err)
    @test !occursin("super-secret-value-never-log", err)

    # 3. Early worker exits before announcing its port (invalid flag) -> warns and falls back
    err = run_mismatch_case("badflag",
        ["--preload=WorkerToy", "--worker", "--threads=invalid"],
        """DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy], worker_exeflags=["--threads=1,1"])""")
    @test occursin("exited before announcing its port", err)
end
end
end

@testitem "early worker: flag values can be separate arguments" tags=[:core, :workers] begin
using DynamicObjects: _parse_worker_flags

joined = _parse_worker_flags(["--sysimage=dir/α=β.so", "--threads=2,1", "--heap-size-hint=512M",
                              "--cpu-target=native", "--optimize=3", "-g1"])
@test joined == (; sysimage="dir/α=β.so", project=nothing, threads="2,1", heap_hint="512M",
                  codegen=Dict("--cpu-target"=>"native", "--optimize"=>"3", "-g"=>"1"), other=String[])
@test _parse_worker_flags(["-J", "dir/α=β.so", "-t", "2,1", "--heap-size-hint", "512M",
                          "-C", "native", "-O", "3", "-g", "1"]) == joined
@test _parse_worker_flags(["--sysimage", "dir/α=β.so", "--threads", "2,1", "--heap-size-hint", "512M",
                          "--cpu-target", "native", "--optimize", "3", "-g1"]) == joined
@test _parse_worker_flags(["-Jdir/α=β.so", "-t2,1", "--heap-size-hint=512M", "-Cnative", "-O3", "-g1"]) == joined

flags = _parse_worker_flags(["--project", "--code-coverage", "--track-allocation", "-L", "-t2",
                            "--startup-file", "no", "--threads=1", "-t", "3", "--custom=a=b"])
@test flags.project == "@."
@test flags.codegen == Dict("--code-coverage"=>"user", "--track-allocation"=>"user")
@test flags.threads == "3"
@test flags.other == ["-L", "-t2", "--custom=a=b"]
end

@testitem "early worker: mismatch classifier checks every configured dimension" tags=[:core, :workers] begin
using DynamicObjects, Serialization
const DO = DynamicObjects

q = DO.JobQueue()
DO.configure_queue!(q; workers=0, worker_exeflags=["--threads=2,1", "--heap-size-hint=512M"])
conn = DO._WorkerConn(1)
pkg_a = Base.PkgId(Base.UUID("eedc8c5f-94ff-4122-b769-ca7cfd93ae52"), "WorkerToy")
pkg_b = Base.PkgId(Base.UUID("f6d9a3c2-1e0b-4c57-8a44-7d2e9b6c1f30"), "WorkerOnlyFault")

function baseline_ready()
    env = Dict{String,String}(String(k) => String(v) for (k, v) in ENV)
    haskey(env, "OPENBLAS_NUM_THREADS") || (env["OPENBLAS_NUM_THREADS"] = "1")
    Dict{String,Any}(
        "protocol" => DO._EARLY_WORKER_PROTOCOL,
        "pid" => Int32(getpid()),
        "port" => UInt16(9000),
        "julia_exe" => Base.julia_cmd().exec[1],
        "sysimage" => unsafe_string(Base.JLOptions().image_file),
        "project" => Base.active_project(),
        "load_path" => String[String(x) for x in LOAD_PATH],
        "depot_path" => String[String(x) for x in DEPOT_PATH],
        "threads_default" => 2,
        "threads_interactive" => 1,
        "heap_size_hint" => 512 * 1024^2,
        "julia_flags" => String[c for c in Base.julia_cmd().exec[2:end]],
        "worker_flags" => String["--threads=2,1", "--heap-size-hint=512M"],
        "preload" => Tuple{String,String}[(string(pkg_a.uuid), pkg_a.name)],
        "preload_unresolved" => String[],
        "env" => env,
    )
end

@test isempty(DO._early_worker_mismatches(q, conn, [pkg_a], baseline_ready()))

# Protocol mismatch
r = baseline_ready(); r["protocol"] = 99
@test any(s -> occursin("protocol", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Sysimage mismatch
r = baseline_ready(); r["sysimage"] = "/nonexistent/other.so"
@test any(s -> occursin("sysimage", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Project mismatch
r = baseline_ready(); r["project"] = "/nonexistent/Project.toml"
@test any(s -> occursin("project", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Threads mismatch
r = baseline_ready(); r["threads_default"] = 4
@test any(s -> occursin("threads", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Heap-size-hint mismatch
r = baseline_ready(); r["heap_size_hint"] = 256 * 1024^2
@test any(s -> occursin("heap-size-hint", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Codegen flag mismatch (and explicit matching/default flags still match, including under Pkg.test --check-bounds=yes)
app_codegen = DO._normalize_codegen(DO._parse_worker_flags(Base.julia_cmd().exec[2:end]).codegen)
cur_bounds = get(app_codegen, "--check-bounds", "auto")
diff_bounds = cur_bounds == "yes" ? "no" : "yes"
r = baseline_ready(); push!(r["julia_flags"], "--check-bounds=$diff_bounds")
@test any(s -> occursin("--check-bounds", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))
r = baseline_ready(); push!(r["julia_flags"], "--check-bounds=$cur_bounds")
@test isempty(DO._early_worker_mismatches(q, conn, [pkg_a], r))
cur_math = get(app_codegen, "--math-mode", "ieee")
diff_math = cur_math == "ieee" ? "fast" : "ieee"
r = baseline_ready(); push!(r["julia_flags"], "--math-mode=$diff_math")
@test any(s -> occursin("--math-mode", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))
r = baseline_ready(); push!(r["julia_flags"], "--math-mode=$cur_math")
@test isempty(DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Extra non-semantic worker flag mismatch
r = baseline_ready(); push!(r["worker_flags"], "--trace-compile=w.jl")
@test any(s -> occursin("worker flags", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# LOAD_PATH and DEPOT_PATH mismatch
r = baseline_ready(); push!(r["load_path"], "/extra/load")
@test any(s -> occursin("LOAD_PATH", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))
r = baseline_ready(); push!(r["depot_path"], "/extra/depot")
@test any(s -> occursin("DEPOT_PATH", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Preload mismatch (extra, missing, unresolved)
r = baseline_ready(); push!(r["preload"], (string(pkg_b.uuid), pkg_b.name))
@test any(s -> occursin("preloaded packages", s) && occursin("WorkerOnlyFault", s),
          DO._early_worker_mismatches(q, conn, [pkg_a], r))
r = baseline_ready(); r["preload"] = Tuple{String,String}[]
@test any(s -> occursin("preloaded packages", s) && occursin("WorkerToy", s),
          DO._early_worker_mismatches(q, conn, [pkg_a], r))
r = baseline_ready(); r["preload_unresolved"] = ["NoSuchPkg"]
@test any(s -> occursin("NoSuchPkg", s), DO._early_worker_mismatches(q, conn, [pkg_a], r))

# Environment mismatch names variable without leaking value
r = baseline_ready(); r["env"]["MY_APP_TOKEN"] = "top-secret-xyz"
diffs = DO._early_worker_mismatches(q, conn, [pkg_a], r)
@test any(s -> occursin("MY_APP_TOKEN", s) && !occursin("top-secret-xyz", s), diffs)

# The ready file this version's early worker writes reads back field for field, with and
# without an active project; one an earlier version's early worker serialized still reads.
ready_dir = mktempdir()
ready_path = joinpath(ready_dir, "ready")
for project in (Base.active_project(), nothing)
    d = baseline_ready(); d["project"] = project; d["env"]["WITH=EQUALS"] = "a=b"
    written = DO._EarlyReady(d)
    DO._publish_early_ready(ready_dir, DO._write_early_ready(ready_dir, written))
    back = DO._read_early_ready(ready_path)
    @test all(f -> isequal(getfield(back, f), getfield(written, f)), fieldnames(DO._EarlyReady))
end
open(io -> serialize(io, baseline_ready()), ready_path, "w")
@test isempty(DO._early_worker_mismatches(q, conn, [pkg_a], DO._read_early_ready(ready_path)))
write(ready_path, DO._EARLY_READY_HEADER * "protocol\0" * "1\0port")
@test_throws ArgumentError DO._read_early_ready(ready_path)
end

@testitem "early worker: token auth rejects rogue local clients, unconnected workers self-exit, and SIGTERM kills a stopped worker" tags=[:core, :workers] setup=[EarlyWorkerFixtures] begin
if !Sys.isunix()
    @test_skip "early worker launcher is Unix-only"
else
mktempdir() do dir
    (; launcher, julia_exe, project, load_path) = launcher_setup(dir)

    # 1. Rogue client sending wrong token is rejected, then real app connects and runs
    rogue_app = joinpath(dir, "rogue_app.jl")
    write(rogue_app, """
    using DynamicObjects, WorkerToy
    const DO = DynamicObjects
    const Sockets = DO.Malt.Sockets

    offer = DO._EARLY_WORKER_OFFER[]
    early_pid = offer.pid
    ready_path = joinpath(offer.dir, "ready")
    t0 = time()
    while !isfile(ready_path)
        time() - t0 < 60 || error("early worker did not announce ready")
        sleep(0.01)
    end
    port = DO._read_early_ready(ready_path).port

    # Connect with a wrong token and verify the worker rejects and closes it
    rogue = Sockets.connect(Sockets.localhost, port)
    write(rogue, "0"^64, '\\n')
    flush(rogue)
    reply = try; readline(rogue); catch; ""; end
    close(rogue)
    @assert reply != "OK" "rogue client with wrong token must not be accepted"

    # Real app still adopts the exact same early worker
    DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy],
                        worker_exeflags=["--threads=1,1"])
    res = Toy(4, mktempdir()).square(3)
    @assert res.value == 36
    @assert res.pid == early_pid
    DO.configure_queue!(; workers=0)
    println("ROGUE_REJECTED_OK ", early_pid)
    """)
    cmd_rogue = addenv(
        `$launcher --preload=WorkerToy --worker --threads=1,1 -- $julia_exe --startup-file=no --project=$project $rogue_app`,
        "JULIA_LOAD_PATH" => load_path,
    )
    @test occursin("ROGUE_REJECTED_OK ", read(cmd_rogue, String))

    # 2. Unconnected early worker exits cleanly by itself after --timeout
    no_connect_jl = joinpath(dir, "no_connect.jl")
    write(no_connect_jl, """
    let
        dir = ENV["DO_EARLY_WORKER_DIR"]
        wpid = parse(Cint, ENV["DO_EARLY_WORKER_PID"])
        ready = joinpath(dir, "ready")
        t0 = time()
        while !isfile(ready)
            time() - t0 < 30 || (ccall(:uv_kill, Cint, (Cint, Cint), wpid, Cint(9)); exit(99))
            sleep(0.05)
        end
        status = Ref{Cint}(0)
        t0 = time()
        reaped = false
        while time() - t0 < 25
            r = ccall(:waitpid, Cint, (Cint, Ptr{Cint}, Cint), wpid, status, Cint(1)) # WNOHANG = 1
            if r == wpid
                reaped = true
                break
            end
            sleep(0.05)
        end
        if !reaped
            ccall(:uv_kill, Cint, (Cint, Cint), wpid, Cint(9))
            exit(98)
        end
        rm(dir; recursive=true, force=true)
        raw = status[]
        sig = raw & Cint(0x7f)
        code = (raw >> 8) & Cint(0xff)
        (sig == 0 && code == 0) || exit(100 + Int(code == 0 ? sig : code))
        println("TIMEOUT_EXIT_OK")
    end
    """)
    no_connect = joinpath(dir, "no_connect.sh")
    write(no_connect, """#!/usr/bin/env bash
    set -euo pipefail
    exec $(Base.shell_escape(julia_exe)) --startup-file=no $(Base.shell_escape(no_connect_jl))
    """)
    chmod(no_connect, 0o755)
    cmd_to = addenv(
        `$launcher --timeout=2 --julia=$julia_exe --worker --project=$project --threads=1,1 -- $no_connect`,
        "JULIA_LOAD_PATH" => load_path,
    )
    @test occursin("TIMEOUT_EXIT_OK", read(cmd_to, String))

    # 3. SIGTERM to app holding a SIGSTOPped adopted early worker exits within 15 s and kills worker
    sigterm_app = joinpath(dir, "sigterm_app.jl")
    ready_flag = joinpath(dir, "sigterm_ready")
    wpid_file = joinpath(dir, "sigterm_wpid")
    write(sigterm_app, """
    using DynamicObjects, WorkerToy
    const DO = DynamicObjects
    early_pid = DO._EARLY_WORKER_OFFER[].pid
    DO.configure_queue!(; workers=1, worker_start=:now, worker_preload=[WorkerToy],
                        worker_exeflags=["--threads=1,1"])
    res = Toy(2, mktempdir()).square(2)
    @assert res.pid == early_pid
    write($(repr(wpid_file)), string(early_pid))
    touch($(repr(ready_flag)))
    sleep(60)
    """)
    cmd_sig = addenv(
        `$launcher --preload=WorkerToy --worker --threads=1,1 -- $julia_exe --startup-file=no --project=$project $sigterm_app`,
        "JULIA_LOAD_PATH" => load_path,
    )
    local wpid = Int32(0)
    proc = run(cmd_sig; wait=false)
    try
        t0 = time()
        while !isfile(ready_flag) && process_running(proc) && time() - t0 < 60
            sleep(0.05)
        end
        @test isfile(ready_flag)
        wpid = parse(Int32, strip(read(wpid_file, String)))
        run(`kill -STOP $wpid`)
        sleep(0.1)
        kill(proc, Base.SIGTERM)
        @test timedwait(() -> process_exited(proc), 15.0; pollint=0.05) === :ok
        @test timedwait(() -> ccall(:uv_kill, Cint, (Cint, Cint), wpid, Cint(0)) == Base.UV_ESRCH,
                        5.0; pollint=0.05) === :ok
    finally
        process_running(proc) && kill(proc, Base.SIGKILL)
        wpid > 0 && ccall(:uv_kill, Cint, (Cint, Cint), wpid, Base.SIGKILL)
    end
end
end
end
