using TestItemRunner

@testitem "selective runner preserves execution and catalog contracts" tags=[:core] default_imports=false begin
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
        @testsnippet FixtureSetup begin
            using Test
            fixture_value = 7
        end
        @testitem "shared name" tags=[:alpha] default_imports=false setup=[FixtureSetup] begin
            @test fixture_value == 7
            println("EXEC:a")
        end
        @testitem "second::item" tags=[:beta] default_imports=false setup=[FixtureSetup] begin
            @test fixture_value == 7
            println("EXEC:second")
        end
        """)
        write(joinpath(testdir, "b.jl"), raw"""
        @testitem "shared name" tags=[:beta] default_imports=false setup=[FixtureSetup] begin
            @test fixture_value == 7
            println("EXEC:b")
        end
        """)

        function invoke(args...)
            output = IOBuffer()
            cmd = `$(first(Base.julia_cmd().exec)) --startup-file=no --color=no --project=$(Base.active_project()) $runner $args`
            process = run(pipeline(ignorestatus(cmd); stdout=output, stderr=output))
            (ok=success(process), output=String(take!(output)))
        end
        executed(result) = sort!(filter(line -> startswith(line, "EXEC:"), split(result.output, '\n')))
        catalog(result) = filter(line -> startswith(line, "test/") && occursin("::", line), split(result.output, '\n'))
        a = "test/a.jl::shared name"
        second = "test/a.jl::second::item"
        b = "test/b.jl::shared name"
        keys = sort!([a, second, b])

        all = invoke()
        @test all.ok
        @test executed(all) == ["EXEC:a", "EXEC:b", "EXEC:second"]
        listed = invoke("--list")
        @test listed.ok
        @test catalog(listed) == keys
        @test isempty(executed(listed))

        for args in [("--htmxo-test=$a",), ("--htmxo-test", a),
                     ("--htmxo-test=test\\a.jl::shared name",),
                     ("--htmxo-test=$a", "--htmxo-test=$a")]
            result = invoke(args...)
            @test result.ok
            @test executed(result) == ["EXEC:a"]
        end
        batch = invoke("--htmxo-test=$a", "--htmxo-test=$second", "--htmxo-test=$b")
        @test batch.ok
        @test executed(batch) == executed(all)

        for (args, expected) in [
            (("--name=shared name",), [a, b]),
            (("--tag=beta",), [second, b]),
            (("--file=test\\a.jl",), [second, a]),
            (("--htmxo-test=$a", "--htmxo-test=$b", "--tag=beta"), [b]),
            (("--htmxo-test=$a", "--name=shared name", "--tag=alpha", "--file=test/a.jl"), [a]),
        ]
            result = invoke(args..., "--list")
            @test result.ok
            @test catalog(result) == sort(expected)
            @test isempty(executed(result))
        end

        for args in [("--htmxo-test=test/missing.jl::absent",),
                     ("--htmxo-test=$a", "--htmxo-test=test/missing.jl::absent")]
            for mode in [(), ("--list",)]
                result = invoke(args..., mode...)
                @test !result.ok
                @test occursin("unknown item key", result.output)
            end
        end
        for (args, diagnostic) in [
            (("--name=absent",), "Unknown name"),
            (("--tag=absent",), "Unknown tag"),
            (("--file=test/missing.jl",), "Unknown file"),
            (("--name=second::item", "--tag=alpha"), "matched zero tests"),
            (("--htmxo-test=$a", "--tag=beta"), "matched zero tests"),
            (("--htmxo-test=",), "nonempty file::name"),
            (("--htmxo-test",), "missing file::name"),
        ]
            result = invoke(args..., "--list")
            @test !result.ok
            @test occursin(diagnostic, result.output)
        end
        empty_run = invoke("--name=second::item", "--tag=alpha")
        @test !empty_run.ok
        @test occursin("matched zero tests", empty_run.output)

        # A fresh child must load source edits and retain TestItemRunner failures.
        source = joinpath(testdir, "a.jl")
        write(source, replace(read(source, String), "EXEC:a" => "EXEC:edited"))
        edited = invoke("--htmxo-test=$a")
        @test edited.ok
        @test executed(edited) == ["EXEC:edited"]
        write(source, replace(read(source, String), "fixture_value == 7" => "fixture_value == 8"))
        failed = invoke("--htmxo-test=$a")
        @test !failed.ok
        @test occursin("Test Failed", failed.output)
        @test occursin("fixture_value == 8", failed.output)
        failed_catalog = invoke("--htmxo-test=$a", "--list")
        @test failed_catalog.ok
        @test catalog(failed_catalog) == [a]
        @test isempty(executed(failed_catalog))
    end
end
