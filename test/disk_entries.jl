using TestItemRunner

# A `@cached` property reads its entry, or computes and stores it, the same way with and
# without the per-path lock of `__strict__`.
@testmodule DiskEntryFixtures begin
using DynamicObjects
export StoredLookup, RUNS, entry_file

const RUNS = Ref(0)
@dynamicstruct struct StoredLookup
    answer::Any
    @cached lookup(key) = (RUNS[] += 1; answer)
end
entry_file(base) = only(joinpath(dir, f) for (dir, _, files) in walkdir(base) for f in files if endswith(f, ".sjl"))
end

@testitem "a stored nothing is a value" tags=[:core] setup=[DiskEntryFixtures] begin
    for strict in (true, false)
        base = mktempdir()
        RUNS[] = 0
        open_lookup() = StoredLookup(nothing; __cache_base__=base, __strict__=strict)
        @test open_lookup().lookup("a") === nothing
        @test open_lookup().lookup("a") === nothing
        @test RUNS[] == 1
    end
end

@testitem "an unusable entry is recomputed and replaced" tags=[:core] setup=[DiskEntryFixtures] begin
    value = collect(1:100)
    # An interrupted write leaves part of the entry, or an empty file.
    for strict in (true, false), (kept, message) in ((1//2, r"Cache read failed"), (0, r"has size 0"))
        base = mktempdir()
        RUNS[] = 0
        open_lookup() = StoredLookup(value; __cache_base__=base, __strict__=strict)
        open_lookup().lookup("a")
        file = entry_file(base)
        open(io -> truncate(io, floor(Int, kept * filesize(file))), file, "r+")
        @test (@test_logs (:warn, message) open_lookup().lookup("a")) == value
        @test (@test_logs open_lookup().lookup("a")) == value
        @test RUNS[] == 2
    end
end
