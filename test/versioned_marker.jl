# Regression: the `@versioned` marker (A2 of the file-backed feature).
#
# `@versioned x` tags `x` as the cache VERSION dimension. DO excludes it from the
# object's identity hash and instead uses it to select a per-version path segment,
# so a versioned object caches under `base/<identity>/<version>/…`. `x` may be a
# FIXED field (probe passed in / `remake`d) OR — since b2tsvz, Option B — a
# COMPUTED property DO derives itself (e.g. `file_version(path)`): additive to
# identity, guarded against cache-path cycles.
#
# Fixtures are defined inside the item so the whole `@versioned` contract (fixed
# + computed) lives in one selectable unit; the nested `@testset`s keep the
# original structure. Previously this file used `Test.@testset` and never ran in
# CI (it wasn't `include`d) — folding it into a `@testitem` closes that gap.

"""
Exercises the complete @versioned cache identity contract: fixed and computed
versions, remake invalidation, cycle rejection, pruning, and retention opt-out.
"""
@testitem "@versioned marker" tags=[:versioned] setup=[DeclarationErrors] begin
    using DynamicObjects: remake, has_versioned_fields

    @dynamicstruct struct PlainNoVer
        a::Int
        b::Int
        s() = a + b
    end

    @dynamicstruct struct Versioned
        path::String
        @versioned content_version::String
        n() = length(path) + length(content_version)
    end

    @dynamicstruct struct VersionedDisk
        path::String
        @versioned content_version::String
        @cached payload() = string(path, ":", content_version)
    end

    # Computed @versioned (b2tsvz opt B): DO derives the version from the file's
    # content itself — identity stays the `path`, the version tracks the content hash.
    @dynamicstruct struct FileVersioned
        path::String
        @versioned content_ver = file_version(path; by = :hash)
    end

    @dynamicstruct struct FileVersionedDisk
        path::String
        @versioned content_ver = file_version(path; by = :hash)
        @cached payload() = string("v=", content_ver)
    end

    @testset "non-versioned struct is byte-identical" begin
        p = PlainNoVer(1, 2)
        @test !has_versioned_fields(PlainNoVer)
        @test p.__cache_path__ == joinpath(p.__cache_base__, p.__hash__)
        @test p.__identity_hash__ == p.__hash__
        @test p.__version_tag__ == ""
    end

    @testset "identity/version split" begin
        v1 = Versioned("/tmp/x", "v1")
        v2 = Versioned("/tmp/x", "v2")   # same identity (path), new version
        v3 = Versioned("/tmp/y", "v1")   # different identity, same version
        @test has_versioned_fields(Versioned)
        @test v1.__version_tag__ != ""
        @test v1.__version_tag__ != v2.__version_tag__          # version differs
        @test v1.__identity_hash__ == v2.__identity_hash__      # identity excludes version
        @test v1.__identity_hash__ != v3.__identity_hash__      # path differs → identity differs
        @test dirname(v1.__cache_path__) == dirname(v2.__cache_path__)  # share identity dir
        @test v1.__cache_path__ != v2.__cache_path__            # differ only in version segment
        @test basename(dirname(v1.__cache_path__)) == v1.__identity_hash__
        @test basename(v1.__cache_path__) == v1.__version_tag__
    end

    @testset "remake bumps the version → new path, same identity dir" begin
        v1 = Versioned("/tmp/x", "v1")
        v2 = remake(v1; content_version = "v9")
        @test v2.__identity_hash__ == v1.__identity_hash__
        @test v2.__cache_path__ != v1.__cache_path__
        @test dirname(v2.__cache_path__) == dirname(v1.__cache_path__)
    end

    @testset "computed @versioned: DO derives the version (b2tsvz opt B)" begin
        dir = mktempdir()
        f = joinpath(dir, "data.bin")
        write(f, "one")
        a = FileVersioned(f)
        @test has_versioned_fields(FileVersioned)
        @test a.content_ver == file_version(f; by = :hash)     # DO computes the probe itself
        id1, tag1 = a.__identity_hash__, a.__version_tag__
        @test tag1 != ""                                       # computed prop drives a real version
        @test basename(a.__cache_path__) == tag1
        @test basename(dirname(a.__cache_path__)) == id1

        write(f, "two")                                        # same path (identity), new content
        b = FileVersioned(f)
        @test b.__identity_hash__ == id1                       # identity EXCLUDES the computed version
        @test b.__version_tag__ != tag1                        # version tracks the derived content hash
        @test dirname(b.__cache_path__) == dirname(a.__cache_path__)  # share the identity dir
        @test b.__cache_path__ != a.__cache_path__             # differ only in the version segment
    end

    @testset "computed @versioned: a @cached payload auto-invalidates on file change" begin
        base = mktempdir()
        dir = mktempdir()
        f = joinpath(dir, "in.txt")
        write(f, "alpha")
        o1 = FileVersionedDisk(f; __cache_base__ = base)
        @test o1.payload() == "v=" * file_version(f; by = :hash)
        @test isfile(DynamicObjects.get_cache_path(o1, :payload))

        write(f, "beta")                                       # content changes under the same path
        o2 = FileVersionedDisk(f; __cache_base__ = base)
        @test o2.__identity_hash__ == o1.__identity_hash__     # same identity
        @test o2.__cache_path__ != o1.__cache_path__           # new version segment
        @test o2.payload() == "v=" * file_version(f; by = :hash)  # fresh, not the stale "alpha" value
    end

    @testset "computed @versioned rejects a cache-path cycle (acyclicity guard)" begin
        for (body, message) in (
            (:(@dynamicstruct struct BadVerCachedDep
                x::Int
                @cached expensive() = x * 2
                @versioned v = expensive() + 1
            end), "cycle"),
            (:(@dynamicstruct struct BadVerSelfCache
                x::Int
                @versioned @cached v() = x
            end), "@cached"),
            (:(@dynamicstruct struct BadVerCachePath
                x::Int
                @versioned v = length(__cache_path__)
            end), "cycle"),
        )
            err = expansion_error(body)
            @test err isa ErrorException
            @test occursin(message, sprint(showerror, err))
        end
    end

    @testset "hold only the most recent — a new version prunes the old" begin
        base = mktempdir()
        d1 = VersionedDisk("/data/f", "v1"; __cache_base__ = base)
        @test d1.payload() == "/data/f:v1"                         # computes + writes disk
        @test isfile(DynamicObjects.get_cache_path(d1, :payload))
        @test readdir(dirname(d1.__cache_path__)) == [basename(d1.__cache_path__)]

        d2 = VersionedDisk("/data/f", "v2"; __cache_base__ = base) # same identity, new version
        @test d1.__identity_hash__ == d2.__identity_hash__
        @test d2.payload() == "/data/f:v2"                         # writes v2 + prunes v1
        @test readdir(dirname(d2.__cache_path__)) == [basename(d2.__cache_path__)]  # only v2
        @test !isdir(d1.__cache_path__)                            # v1's version dir pruned
    end

    @testset "opt out: __hold_recent_version__=false keeps every version" begin
        base = mktempdir()
        k1 = VersionedDisk("/data/g", "v1"; __cache_base__ = base, __hold_recent_version__ = false)
        k1.payload()
        k2 = VersionedDisk("/data/g", "v2"; __cache_base__ = base, __hold_recent_version__ = false)
        k2.payload()
        @test Set(readdir(dirname(k2.__cache_path__))) ==
              Set([basename(k1.__cache_path__), basename(k2.__cache_path__)])
        @test isdir(k1.__cache_path__)
    end

    @testset "file_version probe helper" begin
        dir = mktempdir()
        f = joinpath(dir, "a.txt")
        @test file_version(f) == ""                       # missing file → stable ""
        @test file_version(f; by = :hash) == ""
        write(f, "hello")
        @test file_version(f; by = :mtime) != ""
        h1 = file_version(f; by = :hash)
        @test h1 == file_version(f; by = :hash)           # stable for unchanged content
        write(f, "changed!!")
        @test file_version(f; by = :hash) != h1           # content change → version changes
        @test file_version(f; by = :git) != ""            # git blob id (or :hash fallback)
        @test_throws ErrorException file_version(f; by = :bogus)
    end
end

"""
A versioned type that declares `__hash_fields__` or `__hash__` keeps its
`@cached` entries under that identity, `base/<__hash__>/<version>/`, as every
type does, and the declaration may not read the version (snag
`cache-a-versione-5429048f`).
"""
@testitem "@versioned identity follows a declared __hash_fields__ or __hash__" tags=[:versioned] setup=[DeclarationErrors] begin
    using DynamicObjects: canonical_hash

    const FIT_RUNS = Ref(0)

    # The reporter's shape: a computed version, and `__hash_fields__` leaving out
    # where the data lives, so a copy of the data at another path shares the fit.
    @dynamicstruct struct IdFieldsModel
        data_dir::String
        seed::Int
        revision::Int
        __hash_fields__ = (seed,)
        @versioned model_version = string("model-", revision)
        @cached fit() = (FIT_RUNS[] += 1; (seed, revision))
    end

    @dynamicstruct struct IdFieldsFixed
        path::String
        host::String
        @versioned content_version::String
        __hash_fields__ = (path,)
        @cached payload() = string(path, ":", content_version)
    end

    @dynamicstruct struct IdCustomHash
        path::String
        tag::Int
        __hash__ = canonical_hash((typeof(__self__), "format-1", tag))
        @versioned model_version = "model-1"
    end

    # The auto `__hash_fields__ = (__parent__, selection, K)` of an indexed inline
    # child is a declared override too, and reads no version.
    @dynamicstruct struct IdParent
        name::String
        version = "v1"
        @struct rows(selection; K::Int) = begin
            @versioned derived = __parent__.version
            __hold_recent_version__ = false
            @cached payload = (selection, K, name)
        end
    end

    @testset "__hash_fields__ names the identity directory" begin
        base = mktempdir()
        original = IdFieldsModel("/data/rain", 1, 1; __cache_base__ = base)
        elsewhere = IdFieldsModel("/copy/rain", 1, 1; __cache_base__ = base)
        @test original.__identity_hash__ == original.__hash__
        @test elsewhere.__identity_hash__ == original.__identity_hash__
        @test elsewhere.__cache_path__ == original.__cache_path__
        @test basename(dirname(original.__cache_path__)) == original.__hash__
        @test basename(original.__cache_path__) == original.__version_tag__

        @test original.fit() == (1, 1)
        @test elsewhere.fit() == (1, 1)
        @test FIT_RUNS[] == 1                 # the copy read the original's entry

        other_seed = IdFieldsModel("/data/rain", 2, 1; __cache_base__ = base)
        @test other_seed.__identity_hash__ != original.__identity_hash__

        # The version still selects the segment, and hold-most-recent still prunes.
        next = IdFieldsModel("/copy/rain", 1, 2; __cache_base__ = base)
        @test next.__identity_hash__ == original.__identity_hash__
        @test next.__version_tag__ != original.__version_tag__
        @test next.fit() == (1, 2)
        @test FIT_RUNS[] == 2
        @test readdir(dirname(next.__cache_path__)) == [basename(next.__cache_path__)]
    end

    @testset "a fixed @versioned field left out of __hash_fields__" begin
        base = mktempdir()
        v1 = IdFieldsFixed("/data/f", "alpha", "v1"; __cache_base__ = base)
        v2 = IdFieldsFixed("/data/f", "beta", "v2"; __cache_base__ = base)
        @test v1.__identity_hash__ == v1.__hash__ == v2.__identity_hash__
        @test v1.__version_tag__ != v2.__version_tag__
        @test v1.payload() == "/data/f:v1"
        @test v2.payload() == "/data/f:v2"
        @test readdir(dirname(v2.__cache_path__)) == [basename(v2.__cache_path__)]
    end

    @testset "a custom __hash__ names the identity directory" begin
        a = IdCustomHash("/x", 1)
        b = IdCustomHash("/y", 1)
        @test a.__identity_hash__ == a.__hash__ == canonical_hash((IdCustomHash, "format-1", 1))
        @test a.__cache_path__ == b.__cache_path__
        @test a.__cache_path__ == joinpath(a.__cache_base__, a.__hash__, a.__version_tag__)
        @test IdCustomHash("/x", 2).__identity_hash__ != a.__identity_hash__
    end

    @testset "indexed inline children keep their entries apart" begin
        base = mktempdir()
        parent = IdParent("p"; __cache_base__ = base)
        @test parent.rows(:north; K = 1).payload == (:north, 1, "p")
        @test parent.rows(:south; K = 2).payload == (:south, 2, "p")
        @test IdParent("q"; __cache_base__ = base).rows(:north; K = 1).payload == (:north, 1, "q")
    end

    # refused: `@versioned` makes the property the cache version, the directory
    # below identity; an identity override that reads it gives every version its
    # own identity directory, so hold-most-recent never prunes (snag
    # `cache-a-versione-5429048f`).
    refusal(ex) = sprint(showerror, expansion_error(ex))
    fixed_in_fields = refusal(:(@dynamicstruct struct IdBadFixed
        path::String
        @versioned content_version::String
        __hash_fields__ = (path, content_version)
    end))
    @test occursin("`__hash_fields__` (transitively) reads `@versioned` property `content_version`", fixed_in_fields)

    computed_via_sibling = refusal(:(@dynamicstruct struct IdBadComputed
        seed::Int
        @versioned model_version = "model-1"
        label = string(seed, model_version)
        __hash_fields__ = (label,)
    end))
    @test computed_via_sibling !== nothing
    @test occursin("reads `@versioned` property `model_version`", computed_via_sibling)

    hash_over_default_fields = refusal(:(@dynamicstruct struct IdBadHash
        path::String
        @versioned content_version::String
        __hash__ = canonical_hash((typeof(__self__), "format-1", __hash_fields__))
    end))
    @test hash_over_default_fields !== nothing
    @test occursin("`__hash__` (transitively) reads `@versioned` property `content_version`", hash_over_default_fields)
end

# Both guards follow property names, just like invalidation. An overload
# without the forbidden read used to erase an earlier overload's edges.
@testitem "version checks see every overload in either order" tags=[:versioned] setup=[DeclarationErrors] begin
    for (source, client, read, reason) in (
        (:(@cached table() = 1), :(@versioned ver = pick(1)), :(table()), "depends on `table`"),
        (:(@versioned ver::Int), :(__hash_fields__ = (pick(1),)), :ver, "reads `@versioned` property `ver`"),
    )
        function check_order(methods)
            expansion_error(:(@dynamicstruct struct Overloaded
                $source
                $client
                $(methods...)
            end))
        end
        bad = :(pick(i::Int) = $read)
        good = :(pick(i::String) = 0)
        for methods in ((bad, good), (good, bad))
            err = check_order(methods)
            @test err isa ErrorException && occursin(reason, err.msg)
        end
        @test check_order((:(pick(i::Int) = 1), good)) === nothing
    end
end

@testitem "with_cache_entry prunes only after a validated disk read" tags=[:versioned] begin
    using Serialization: serialize, deserialize

    const runs = Ref(0)
    @dynamicstruct struct SavedReport
        label::String
        @versioned revision::Int
        @cached summary = (runs[] += 1; (key=revision, value=:computed))
        @cached v"2" table(i; scale=1) = (runs[] += 1; i * scale)
    end

    mktempdir() do base
        report(label, rev; kwargs...) = SavedReport(label, rev; __cache_base__=base, kwargs...)
        old, current, other = report("a", 1), report("a", 2), report("b", 1)
        prior = @cache_path old.summary
        path = @cache_path current.summary
        unrelated = @cache_path other.summary
        for file in (prior, unrelated)
            mkpath(dirname(file))
            serialize(file, (key=1, value=:old))
        end

        # A miss reaches the reader. A normal return without a file, or
        # with only an empty placeholder, cannot authorize cleanup.
        @test with_cache_entry(identity, current, :summary) == path
        @test !ispath(path) && isfile(prior)
        mkpath(dirname(path))
        touch(path)
        @test with_cache_entry(filesize, current, :summary) == 0
        @test isfile(prior)
        if Sys.isunix()
            rm(path)
            symlink(prior, path)
            @test with_cache_entry(deserialize, current, :summary).key == 1
            @test isfile(prior)
            rm(path)
        end

        function checked(file)
            @test file == path && isfile(prior)
            saved = deserialize(file)
            saved.key == current.revision || throw(ArgumentError("wrong key"))
            return saved.value
        end
        write(path, b"7JL")
        @test @is_cached current.summary
        @test_throws EOFError with_cache_entry(checked, current, :summary)
        @test read(path) == b"7JL" && isfile(prior)
        cp(prior, path; force=true)
        @test_throws ArgumentError with_cache_entry(checked, current, :summary)
        @test deserialize(path) == deserialize(prior)

        serialize(path, (key=2, value=:local))
        @test with_cache_entry(checked, report("a", 2; __hold_recent_version__=false), :summary) === :local
        @test isfile(prior)
        @test with_cache_entry(checked, current, :summary) === :local
        @test !isdir(dirname(prior)) && isfile(path) && isfile(unrelated)
        @test materialization_state(current, :summary) === :stored

        # A failed restore can leave a nonempty target. Only a successful
        # retry may retire the last good version, including its other keys.
        next = report("a", 3)
        target = @cache_path next.table(4; scale=2)
        function interrupted(file)
            @test file == target && !ispath(file)
            mkpath(dirname(file))
            write(file, b"7JL")
            error("restore interrupted")
        end
        @test_throws "restore interrupted" with_cache_entry(interrupted, next, :table, 4; scale=2)
        @test isfile(path) && isfile(unrelated)
        rm(target)
        result = with_cache_entry(next, :table, 4; scale=2) do file
            @test file == target && !ispath(file)
            serialize(file, 8)
            @test isfile(path)
            deserialize(file)
        end
        @test result == 8
        @test !isdir(dirname(path)) && isfile(target) && isfile(unrelated)
        @test materialization_state(next, :table, 4; scale=2) === :stored
        @test runs[] == 0

        # An ordinary read still computes a miss. A later independent read
        # must neither use that warm result nor overwrite it.
        warm = next.summary
        @test runs[] == 1
        serialize((@cache_path next.summary), (key=3, value=:disk))
        @test with_cache_entry(deserialize, next, :summary).value === :disk
        @test next.summary === warm && runs[] == 1

        # A custom directory with no version segment can have other
        # identities as siblings. It is not a version directory.
        custom = report("a", 4; __cache_path__=mkdir(joinpath(base, "custom")))
        serialize((@cache_path custom.summary), (key=4, value=:custom))
        @test with_cache_entry(deserialize, custom, :summary).value === :custom
        @test isfile(target) && isfile(unrelated)
    end
end

@testitem "versioned inline children own only their version directories" tags=[:versioned] begin
    using Serialization: serialize, deserialize
    @dynamicstruct struct InlineVersionParent
        name::String
        @cached own() = "parent-own"
        @struct rows(selection) = begin
            @versioned revision = "v1"
            @cached payload = (selection, name, revision)
        end
        @struct single = begin
            @versioned revision = "v1"
            @cached payload = revision
        end
        @struct plain(selection) = begin
            @cached payload = selection
        end
    end
    mktempdir() do base
        p = InlineVersionParent("p"; __cache_base__=base, __status__=nothing)
        @test p.own() == "parent-own"
        own = DynamicObjects.get_cache_path(p, :own)
        north, south = p.rows(:north), p.rows(:south)
        @test north.payload == (:north, "p", "v1")
        north_path = north.__cache_path__
        @test south.payload == (:south, "p", "v1")
        south_file = DynamicObjects.get_cache_path(south, :payload)
        @test isfile(own)
        @test isdir(north_path)
        @test isfile(south_file)
        @test dirname(north_path) == joinpath(p.__cache_path__, DynamicObjects.cache_segment(:rows, :north))
        @test basename(north_path) == north.__version_tag__

        newer = remake(north; revision="v2")
        @test newer.__cache_path__ != north_path
        @test dirname(newer.__cache_path__) == dirname(north_path)
        @test newer.payload == (:north, "p", "v2")
        @test !isdir(north_path)
        @test isfile(own) && isfile(south_file)
        @test north.payload == (:north, "p", "v1") # other live memos are untouched

        kept = remake(newer; revision="v3", __hold_recent_version__=false)
        @test kept.payload == (:north, "p", "v3")
        @test isdir(newer.__cache_path__) && isdir(kept.__cache_path__)
        @test isfile(own) && isfile(south_file)

        restored = remake(newer; revision="v4")
        result = with_cache_entry(restored, :payload) do file
            mkpath(dirname(file))
            serialize(file, (:north, "p", "v4"))
            deserialize(file)
        end
        @test result == (:north, "p", "v4")
        @test !isdir(newer.__cache_path__) && !isdir(kept.__cache_path__)
        @test isfile(own) && isfile(south_file)
        @test newer.payload == (:north, "p", "v2")
        @test with_cache_entry(deserialize, p, :own) == "parent-own"
        @test isfile(@cache_path restored.payload) && isfile(south_file)

        @test p.single.payload == "v1"
        @test p.single.__cache_path__ == joinpath(p.__cache_path__,
            DynamicObjects.cache_segment(:single), p.single.__version_tag__)
        plain = p.plain(:north)
        @test plain.payload === :north
        @test plain.__cache_path__ == joinpath(p.__cache_path__, DynamicObjects.cache_segment(:plain, :north))
        @test isfile(own) && isfile(south_file)
    end
end

@testitem "retired versions stay invisible while a mapping is live" tags=[:versioned] begin
    const calls = Ref(0)
    @dynamicstruct struct Sample
        @versioned seed::Int
        @mmap draws::Vector{Float64} = [Float64(seed), Float64(calls[] += 1)]
        @cached info = (seed, draws[2])
    end
    sample(base, seed) = Sample(seed; __cache_base__=base, __status__=nothing)

    # Keep the first mapping alive across both switches, including on Windows.
    # Release all the objects before retrying cleanup and removing the temp tree.
    Base.@noinline function exercise(base)
        first = sample(base, 11)
        live = first.draws
        @test first.info == (11, 1)
        @test sample(base, 11).info == (11, 1)
        @test sample(base, 12).info == (12, 2)
        back = sample(base, 11)
        @test !@is_cached(back.draws)
        @test !@is_cached(back.info)
        @test back.info == (11, 3)
        @test back.draws == [11, 3]
        @test first.info == (11, 1) && live == [11, 1]
        GC.@preserve live nothing
    end
    mktempdir() do base
        exercise(base)
        GC.gc(true)
        # A subsequent disk hit retries deletion. Switch again to reclaim
        # any selector for the current version as well.
        @test sample(base, 11).info == (11, 3)
        last = sample(base, 13)
        with_cache_entry(last, :info) do path
            mkpath(dirname(path))
            DynamicObjects.save(Val(:serial), path, (13, 4))
        end
        @test readdir(dirname(last.__cache_path__)) == [last.__version_tag__]
    end
end

@testitem "a refused directory move redirects every disk lookup" tags=[:versioned] begin
    using Serialization: serialize, deserialize
    const DO = DynamicObjects
    const calls = Ref(0)
    @dynamicstruct struct Report
        @versioned revision::Int
        @cached summary = (revision, calls[] += 1)
        @cached cell(i) = (revision, i)
        @struct table = begin
            @cached data = 42
        end
    end
    mktempdir() do base
        report(n; kwargs...) = Report(n; __cache_base__=base, __status__=nothing, kwargs...)
        a = report(1)
        @test a.summary == (1, 1)
        @test a.cell(3) == (1, 3)
        @test a.table.data == 42
        old = @cache_path a.summary
        parent = dirname(dirname(old))
        b = report(2; __hold_recent_version__=false)
        @test b.summary == (2, 2)
        path_b = @cache_path b.summary
        write(joinpath(parent, "unrelated"), "keep")
        # Cache publication preserves the format writer's normal permissions.
        @test filemode(old) == filemode(joinpath(parent, "unrelated"))
        # Force the specific OS error even on hosts that can rename open files.
        refuse(src, dst) = Base.UV_EACCES
        @test_logs (:warn, r"Could not move retired cache") DO._retire_versions!(dirname(path_b); move=refuse)
        @test deserialize(old) == (1, 1)
        entries = readdir(parent)
        fresh = report(1)
        target = @cache_path fresh.summary
        @test target != old && !ispath(dirname(target))
        @test (@cache_path a.summary) == target
        @test !@is_cached(a.cell(3)) && !@is_cached(a.table.data)
        @test !@is_cached(fresh.summary)
        @test !@is_cached(report(1; __hold_recent_version__=false).summary)
        @test with_cache_entry(identity, fresh, :summary) == target
        @test_throws "refuse restore" with_cache_entry(_ -> error("refuse restore"), fresh, :summary)
        @test readdir(parent) == entries && isfile(old) && isfile(path_b)
        @test a.summary == (1, 1)
        @test calls[] == 2
        marker = dirname(old) * ".next"
        generation = read(marker, String)
        write(marker, "../outside")
        @test_throws "Invalid version selector" (@cache_path fresh.summary)
        write(marker, generation)

        # Populate a replacement with retention disabled. Both versions coexist,
        # and a second blocked switch must retire the replacement too.
        kept = report(1; __hold_recent_version__=false)
        @test kept.summary == (1, 3)
        @test kept.cell(3) == (1, 3)
        @test kept.table.data == 42
        @test startswith((@cache_path kept.table.data), dirname(target))
        @test !isempty(DO.clear_cache!(kept, :cell))
        @test !@is_cached(kept.cell(3))
        @test isfile(old) && isfile(target) && isfile(path_b)
        @test_logs (:warn, r"Could not move") (:warn, r"Could not move") DO._retire_versions!(dirname(path_b); move=refuse)
        restored = @cache_path fresh.summary
        @test restored != target && restored != old && !@is_cached(fresh.summary)
        result = with_cache_entry(fresh, :summary) do file
            @test file == restored
            mkpath(dirname(file))
            serialize(file, (1, 4))
            nothing
        end
        @test result === nothing
        @test !any(isfile, (old, target, path_b))
        @test fresh.summary == (1, 4) && calls[] == 3
        clear_disk_caches!(fresh)
        @test !isfile(restored)
        @test report(2).summary == (2, 4)
        @test readdir(parent) == sort([b.__version_tag__, "unrelated"])
        @test read(joinpath(parent, "unrelated"), String) == "keep"
    end
end

@testitem "partial deletion cannot expose a surviving entry" tags=[:versioned] begin
    @dynamicstruct struct Paired
        @versioned revision::Int
        @cached left = revision
        @cached right = revision
    end
    mktempdir() do base
        pair(n) = Paired(n; __cache_base__=base)
        a, b = pair(1), pair(2)
        @test a.left == a.right == 1
        old = @cache_path a.left
        moved = Ref("")
        function partial(path)
            moved[] = path
            @test !isdir(dirname(old))
            rm(joinpath(path, basename(old)))
        end
        mkpath(b.__cache_path__)
        DynamicObjects._retire_versions!(b.__cache_path__; remove=partial)
        @test length(readdir(moved[])) == 1
        @test !@is_cached(a.left) && !@is_cached(a.right)
        @test isdir(moved[])
        @test b.left == 2
        @test !isdir(moved[])
    end
end

@testitem "a writer finishing after A to B to A cannot replace the new result" tags=[:versioned] begin
    const calls = Ref(0)
    const entered = Channel{Nothing}(1)
    const resume = Channel{Nothing}(1)
    @dynamicstruct struct Writer
        @versioned revision::Int
        @cached value = begin
            n = calls[] += 1
            if n == 1
                put!(entered, nothing)
                take!(resume)
            end
            (revision, n)
        end
    end
    mktempdir() do base
        writer(n) = Writer(n; __cache_base__=base, __strict__=false, __status__=nothing)
        first = @async writer(1).value
        bind(entered, first)
        take!(entered)
        try
            @test writer(2).value == (2, 2)
            @test writer(1).value == (1, 3)
        finally
            put!(resume, nothing)
        end
        @test fetch(first) == (1, 1)
        @test writer(1).value == (1, 3)
        @test calls[] == 3
    end
end

@testitem "an inline child's tracked version rekeys only its own storage" tags=[:versioned] begin
    @dynamicstruct struct TrackedInlineParent
        root::String
        @cached own = "parent"
        @struct rows(key) = begin
            source = TrackedFile(joinpath(root, string(key)); read=p -> read(p, String), version=:hash)
            @versioned revision = read(source)
            @cached payload = string(key, ":", revision)
        end
    end
    mktempdir() do root
        write(joinpath(root, "north"), "v1")
        write(joinpath(root, "south"), "s1")
        p = TrackedInlineParent(root; __cache_base__=joinpath(root, "cache"), __status__=nothing)
        @test p.own == "parent"
        north, south = p.rows(:north), p.rows(:south)
        @test north.payload == "north:v1"
        @test south.payload == "south:s1"
        own = DynamicObjects.get_cache_path(p, :own)
        south_file = DynamicObjects.get_cache_path(south, :payload)
        old = north.__cache_path__
        sync!(p)
        write(joinpath(root, "north"), "v2")
        sync!(p)
        @test north.payload == "north:v2"
        @test north.__cache_path__ != old
        @test !isdir(old)
        @test isfile(own) && isfile(south_file)
        @test south.payload == "south:s1"
        @test isempty(sync!(p))
        fresh_parent = TrackedInlineParent(root; __cache_base__=joinpath(root, "cache"), __status__=nothing)
        @test fresh_parent.rows(:north).payload == "north:v2"
        @test isfile(own) && isfile(south_file)
    end
end
