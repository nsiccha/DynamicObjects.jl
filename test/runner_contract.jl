using TestItemRunner

# SelectiveTests tests the selection itself. This checks what `runtests.jl` adds: the
# package root, the `--htmxo-test` flag, and that a failing item fails the process.
@testitem "test runner selects by --htmxo-test key and fails with a failing item" tags=[:core] default_imports=false begin
    using Test

    mktempdir() do root
        testdir = mkpath(joinpath(root, "test"))
        write(joinpath(root, "Project.toml"), """
        name = "RunnerFixture"
        uuid = "95210ba5-0704-4810-a827-131e3ff31f80"
        version = "0.1.0"
        """)
        runner = joinpath(testdir, "runtests.jl")
        cp(joinpath(@__DIR__, "runtests.jl"), runner)
        write(joinpath(testdir, "a.jl"), raw"""
        @testitem "passes" default_imports=false begin
            using Test
            println("EXEC:passes")
            @test true
        end
        @testitem "fails" default_imports=false begin
            using Test
            println("EXEC:fails")
            @test 1 == 2
        end
        """)

        function invoke(args...)
            output = IOBuffer()
            cmd = `$(first(Base.julia_cmd().exec)) --startup-file=no --color=no --project=$(Base.active_project()) $runner $args`
            process = run(pipeline(ignorestatus(cmd); stdout=output, stderr=output))
            (ok=success(process), lines=split(String(take!(output)), '\n'))
        end
        executed(result) = filter(startswith("EXEC:"), result.lines)

        listed = invoke("--list")
        @test listed.ok
        @test filter(startswith("test/"), listed.lines) == ["test/a.jl::fails", "test/a.jl::passes"]
        @test isempty(executed(listed))
        selected = invoke("--htmxo-test=test/a.jl::passes")
        @test selected.ok
        @test executed(selected) == ["EXEC:passes"]
        all = invoke()
        @test !all.ok
        @test sort(executed(all)) == ["EXEC:fails", "EXEC:passes"]
        @test any(contains("1 == 2"), all.lines)
        unknown = invoke("--htmxo-test=test/a.jl::absent")
        @test !unknown.ok
        @test isempty(executed(unknown))
    end
end
