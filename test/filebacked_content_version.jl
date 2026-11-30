# Regression: the file-backed / externally-backed DO pattern.
#
# A DO whose semantic identity is the *contents* of files it reads must cache
# while the files are unchanged and invalidate exactly when they change. One
# answer that is NOT viral `@fresh` (never-cache): model the file state as a
# `content_version` fixed field set from an external probe (mtime / content-hash
# / git-HEAD) and `remake(obj; content_version=new)` at the mutation boundary.
# `remake` is NOT a fresh object with an empty cache: it carries every settled
# scalar that reads no changed keyword by name (decision yf4z8x, `8fbddc4`). So
# each reader must read `content_version` in its body, or be a call form or an
# inline child, which `remake` never carries. The second item pins that.

"""
Pins the supported file-backed pattern: carry external content identity in a
fixed field and use remake to invalidate cached reads at mutation boundaries.
"""
@testitem "file-backed content-version identity" tags=[:versioned] begin
    using DynamicObjects: remake

    @dynamicstruct struct FileBackedCV
        path::String
        content_version::String        # external probe: mtime / blob-hash / git HEAD
        load_lines() = begin
            _pin = content_version     # honest dependency: output is a function of the
                                       # committed state; also the edge remake's
                                       # carry-over keys on.
            isfile(path) ? readlines(path) : String[]
        end
        line_count() = length(load_lines())
        # Inline child: reads the parent's file-backed
        # loader via __parent__. Plain @struct (NOT @fresh) → caches, rebuilt by remake.
        @struct tagged(tag::String) = begin
            n = __parent__.line_count()
            label = string(tag, ":", n)
        end
    end

    tmp = tempname()
    write(tmp, "a\nb\n")
    fb1 = FileBackedCV(tmp, "v1")

    # caches within a version (memoized; no per-access re-read) — no @fresh needed
    @test fb1.line_count() == 2
    @test fb1.line_count() == 2
    @test fb1.tagged("m").label == "m:2"     # inline child cached
    @test fb1.tagged("m").label == "m:2"

    # THE SNAG: editing the file without a remake serves the stale cached value
    write(tmp, "a\nb\nc\nd\n")
    @test fb1.line_count() == 2              # stale — identity unchanged

    # THE FIX: remake with the new probe invalidates the file-derived subtree
    fb2 = remake(fb1; content_version="v2")
    @test fb2.line_count() == 4              # fresh
    @test fb2.tagged("m").label == "m:4"     # inline child rebuilt (no @fresh)
    @test fb1.line_count() == 2              # old object keeps its identity

    # disk-cache key is content-sensitive: content_version flows into __hash__
    @test fb1.__hash__ != fb2.__hash__
end

"""
Pins the carry-over contract the file-backed pattern depends on (user decision
yf4z8x: carry-over on by default, purity is the contract; do-use §6 "`remake` —
what the new object carries over", snag remake-carryover-5eed1fa6). `remake`
drops what reads a changed keyword by name and carries every other settled
scalar, so a scalar that reads the file without reading the version keeps its
old value. Call forms and inline children are never carried. A keyword's name
decides, not its value, and `clear_mem_caches!` on the result recomputes all.
"""
@testitem "remake carries a file reader that does not read the changed version" tags=[:core] begin
    using DynamicObjects: remake, clear_mem_caches!

    @dynamicstruct struct FileBackedCarry
        path::String
        content_version::String
        unpinned = readlines(path)             # reads the file, not the version
        unpinned_count = length(unpinned)
        pinned = begin                         # names the version in its body
            content_version
            readlines(path)
        end
        lines() = readlines(path)              # call form: never carried
        @struct child = begin
            listing = readlines(path)          # inline child: never carried
        end
    end

    tmp = tempname()
    write(tmp, "a\n")
    old = FileBackedCarry(tmp, "v1"; __status__=nothing)
    @test (old.unpinned, old.unpinned_count, old.pinned, old.lines(), old.child.listing) ==
          (["a"], 1, ["a"], ["a"], ["a"])
    write(tmp, "a\nb\n")

    remade = remake(old; content_version="v2")
    @test remade.unpinned == ["a"]             # carried: reads no changed keyword
    @test remade.unpinned_count == 1
    @test remade.pinned == ["a", "b"]
    @test remade.lines() == ["a", "b"]
    @test remade.child.listing == ["a", "b"]

    @test remake(old; path=old.path).unpinned == ["a", "b"]   # same value, still dropped

    clear_mem_caches!(remade)
    @test remade.unpinned == ["a", "b"]
    @test remade.unpinned_count == 2
    @test remade.content_version == "v2"       # inputs survive the clear
end
