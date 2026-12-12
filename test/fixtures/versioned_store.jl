using DynamicObjects

const total_calls = Ref(0)
@dynamicstruct struct VersionedOwner
    dir::String
    __cache_base__ = joinpath(dir, "cache")
    @state entries = TrackedDict{String,Any}("a" => 1; path = joinpath(dir, "records.sjl"))
    @versioned content_version = file_version(joinpath(dir, "records.sjl"); by = :hash)
    @cached disk_total = begin
        total_calls[] += 1
        sum(values(entries))
    end
end
