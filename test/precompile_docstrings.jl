using TestItemRunner

# snag type-descriptor-86ca2679: `_type_docstring` (used by `type_descriptor`,
# `declaration_graph`, and `_type_description`) and the macro-emitted
# `Base.Docs.getdoc(::Type{T})` called `Base.Docs.meta(mod)` with its default
# `autoinit=true`. On a module that defines no docstrings, `Base.Docs.initmeta`
# calls `Core.eval` into that module — mutating it at run time and failing
# downstream package precompilation ("Evaluation into the closed module …
# breaks incremental compilation").

@testitem "type docstring lookups do not initialize Docs.META on docless modules" tags=[:core] begin
    using DynamicObjects

    # Fresh module with no docstrings at all.
    M = Module(:DoclessRuntimeFixture)
    Core.eval(M, :(using DynamicObjects))
    Core.eval(M, quote
        @dynamicstruct struct CoreRoutes
            x::Int = 1
            doubled = 2x
        end
        @dynamicstruct struct ParamRoutes{K}
            x::Int = 1
        end
    end)

    @test !isdefined(M, Base.Docs.META)

    desc = type_descriptor(M.CoreRoutes)
    @test desc.type === M.CoreRoutes
    @test desc.name === :CoreRoutes
    @test desc.description === nothing
    @test isempty(desc.options)
    @test !isdefined(M, Base.Docs.META)

    pdesc = type_descriptor(M.ParamRoutes{:a})
    @test pdesc.type === M.ParamRoutes{:a}
    @test pdesc.name === :ParamRoutes
    @test pdesc.description === nothing
    @test !isdefined(M, Base.Docs.META)

    @test DynamicObjects._type_description(M.CoreRoutes) === nothing
    @test DynamicObjects._type_description(M.ParamRoutes{:a}) === nothing
    @test !isdefined(M, Base.Docs.META)

    graph = declaration_graph(M.CoreRoutes)
    @test graph.schema == "dynamicobjects.declaration-graph/v1"
    @test !isdefined(M, Base.Docs.META)

    # Auto-generated property-list fallback still works without mutating M.
    gd = Base.Docs.getdoc(M.CoreRoutes)
    @test gd !== nothing
    @test occursin("CoreRoutes", string(gd))
    @test Base.Docs.getdoc(M.ParamRoutes{:a}) !== nothing
    @test !isdefined(M, Base.Docs.META)

    # Positive control: user-attached docstrings still take precedence over
    # the auto-generated getdoc fallback.
    D = Module(:DocumentedRuntimeFixture)
    Core.eval(D, :(using DynamicObjects))
    Core.eval(D, quote
        "Explicit type label."
        @dynamicstruct struct NamedRoutes
            x::Int = 1
        end
        @dynamicstruct struct PlainRoutes
            x::Int = 1
        end
    end)
    @test type_descriptor(D.NamedRoutes).description == "Explicit type label."
    @test DynamicObjects._type_description(D.NamedRoutes) == "Explicit type label.()"
    @test Base.Docs.getdoc(D.NamedRoutes) === nothing
    @test type_descriptor(D.PlainRoutes).description === nothing
    @test Base.Docs.getdoc(D.PlainRoutes) !== nothing
end

@testitem "reflecting a docless dependency package succeeds while a package image is written" tags=[:core] begin
    using DynamicObjects

    dir = mktempdir()
    depot = mktempdir()

    write(joinpath(dir, "DoclessOwner.jl"), """
    # Comments only: no docstrings anywhere in this package.
    module DoclessOwner
    using DynamicObjects
    @dynamicstruct struct CoreRoutes
        x::Int = 1
        doubled = 2x
    end
    @dynamicstruct struct ParamRoutes{K}
        x::Int = 1
    end
    end
    """)

    write(joinpath(dir, "DocumentedOwner.jl"), """
    module DocumentedOwner
    using DynamicObjects
    "Named routes label."
    @dynamicstruct struct NamedRoutes
        x::Int = 1
    end
    @dynamicstruct struct PlainRoutes
        x::Int = 1
    end
    end
    """)

    write(joinpath(dir, "DownstreamWorkload.jl"), """
    module DownstreamWorkload
    using DynamicObjects, DoclessOwner, DocumentedOwner, PrecompileTools

    @dynamicstruct struct App
        @include core = DoclessOwner.CoreRoutes()
        @include named = DocumentedOwner.NamedRoutes()
    end

    const GENERATING = Ref(0)
    const DOCLESS_DESC = Ref{Any}(nothing)
    const PARAM_DESC = Ref{Any}(nothing)
    const NAMED_DESC = Ref{Any}(nothing)
    const PLAIN_DESC = Ref{Any}(nothing)
    const TYPE_DESCR_DOCLESS = Ref{Any}(:unset)
    const TYPE_DESCR_NAMED = Ref{Any}(:unset)
    const GETDOC_DOCLESS_PRESENT = Ref(false)
    const GETDOC_PARAM_PRESENT = Ref(false)
    const GETDOC_NAMED_IS_NOTHING = Ref(false)
    const GETDOC_PLAIN_PRESENT = Ref(false)
    const GRAPH_NODE_COUNT = Ref(0)
    const DOCLESS_META_DURING_PRECOMPILE = Ref(true)

    @compile_workload begin
        GENERATING[] = Int(ccall(:jl_generating_output, Cint, ()))
        DOCLESS_DESC[] = type_descriptor(DoclessOwner.CoreRoutes)
        PARAM_DESC[] = type_descriptor(DoclessOwner.ParamRoutes{:a})
        NAMED_DESC[] = type_descriptor(DocumentedOwner.NamedRoutes)
        PLAIN_DESC[] = type_descriptor(DocumentedOwner.PlainRoutes)
        TYPE_DESCR_DOCLESS[] = DynamicObjects._type_description(DoclessOwner.CoreRoutes)
        TYPE_DESCR_NAMED[] = DynamicObjects._type_description(DocumentedOwner.NamedRoutes)
        GETDOC_DOCLESS_PRESENT[] = Base.Docs.getdoc(DoclessOwner.CoreRoutes) !== nothing
        GETDOC_PARAM_PRESENT[] = Base.Docs.getdoc(DoclessOwner.ParamRoutes{:a}) !== nothing
        GETDOC_NAMED_IS_NOTHING[] = Base.Docs.getdoc(DocumentedOwner.NamedRoutes) === nothing
        GETDOC_PLAIN_PRESENT[] = Base.Docs.getdoc(DocumentedOwner.PlainRoutes) !== nothing
        GRAPH_NODE_COUNT[] = length(declaration_graph(App).nodes)
        DOCLESS_META_DURING_PRECOMPILE[] = isdefined(DoclessOwner, Base.Docs.META)
    end

    function report()
        println("GENERATING ", GENERATING[])
        println("DOCLESS_DESC_MATCH ", isequal(DOCLESS_DESC[], type_descriptor(DoclessOwner.CoreRoutes)))
        println("DOCLESS_DESCRIPTION ", repr(DOCLESS_DESC[].description))
        println("PARAM_DESC_MATCH ", isequal(PARAM_DESC[], type_descriptor(DoclessOwner.ParamRoutes{:a})))
        println("NAMED_DESCRIPTION ", repr(NAMED_DESC[].description))
        println("PLAIN_DESCRIPTION ", repr(PLAIN_DESC[].description))
        println("TYPE_DESCR_DOCLESS ", repr(TYPE_DESCR_DOCLESS[]))
        println("TYPE_DESCR_NAMED ", repr(TYPE_DESCR_NAMED[]))
        println("GETDOC_DOCLESS_PRESENT ", GETDOC_DOCLESS_PRESENT[])
        println("GETDOC_PARAM_PRESENT ", GETDOC_PARAM_PRESENT[])
        println("GETDOC_NAMED_IS_NOTHING ", GETDOC_NAMED_IS_NOTHING[])
        println("GETDOC_PLAIN_PRESENT ", GETDOC_PLAIN_PRESENT[])
        println("GRAPH_MATCH ", GRAPH_NODE_COUNT[] == length(declaration_graph(App).nodes))
        println("DOCLESS_META_DURING_PRECOMPILE ", DOCLESS_META_DURING_PRECOMPILE[])
        println("DOCLESS_META_AT_RUNTIME ", isdefined(DoclessOwner, Base.Docs.META))
    end
    end
    """)

    project = dirname(Base.active_project())
    code = "pushfirst!(LOAD_PATH, $(repr(dir))); using DownstreamWorkload; DownstreamWorkload.report()"
    cmd = addenv(`$(Base.julia_cmd()) --startup-file=no --project=$project -e $code`,
        "JULIA_DEPOT_PATH" => join([depot; DEPOT_PATH], Sys.iswindows() ? ';' : ':'))
    out, err = IOBuffer(), IOBuffer()
    proc = run(pipeline(ignorestatus(cmd); stdout=out, stderr=err))
    output, errors = String(take!(out)), String(take!(err))
    @test success(proc)
    success(proc) || println(errors)

    kv = Dict(let parts = split(l; limit=2)
        parts[1] => (length(parts) == 2 ? parts[2] : "")
    end for l in eachline(IOBuffer(output)) if !isempty(strip(l)))

    # Proves the workload ran during image generation, not vacuously at load.
    @test get(kv, "GENERATING", "") == "1"
    @test get(kv, "DOCLESS_DESC_MATCH", "") == "true"
    @test get(kv, "DOCLESS_DESCRIPTION", "") == "nothing"
    @test get(kv, "PARAM_DESC_MATCH", "") == "true"
    @test get(kv, "NAMED_DESCRIPTION", "") == "\"Named routes label.\""
    @test get(kv, "PLAIN_DESCRIPTION", "") == "nothing"
    @test get(kv, "TYPE_DESCR_DOCLESS", "") == "nothing"
    @test get(kv, "TYPE_DESCR_NAMED", "") == "\"Named routes label.()\""
    @test get(kv, "GETDOC_DOCLESS_PRESENT", "") == "true"
    @test get(kv, "GETDOC_PARAM_PRESENT", "") == "true"
    @test get(kv, "GETDOC_NAMED_IS_NOTHING", "") == "true"
    @test get(kv, "GETDOC_PLAIN_PRESENT", "") == "true"
    @test get(kv, "GRAPH_MATCH", "") == "true"
    @test get(kv, "DOCLESS_META_DURING_PRECOMPILE", "") == "false"
    @test get(kv, "DOCLESS_META_AT_RUNTIME", "") == "false"
end
