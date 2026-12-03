# title: Disk-cached property (@cached)
# description: See computation, memory reuse, and disk reuse in one trace.
# tags: cached, disk, trace

# `@cached` persists a value below `__cache_path__`, using an owned, hashed
# filename. It does not change whether a property is indexed. A new instance
# with the same inputs can read that value, including after a process restart.
@dynamicstruct struct ExperimentDemo
    n::Int
    __cache_base__::String
    @cached result = sum(1:n)
end

# Each visit owns a temporary directory, so the first read is always cold.
mktempdir() do cache_dir
    e = ExperimentDemo(100, cache_dir)
    values, trace = DynamicObjects.with_compute_trace() do
        first_value = e.result
        repeated = e.result
        from_disk = ExperimentDemo(100, cache_dir).result
        (; first_value, repeated, from_disk)
    end
    row = only(filter(r -> r.property == :result, DynamicObjects.compute_trace_rows(trace)))
    @assert values.first_value == values.repeated == values.from_disk == 5050
    @assert (row.computed, row.hits, row.disk) == (1, 1, 1)
    h.article(
        h.h4("ExperimentDemo(100)"),
        h.p("All three reads return ", h.code(string(values.first_value)), "."),
        h.ul(
            h.li("Body computations: ", h.code(string(row.computed))),
            h.li("Memory hits: ", h.code(string(row.hits))),
            h.li("Disk loads by a new instance: ", h.code(string(row.disk))),
        ),
        h.p("These are operation counts, not timings. The demonstration removes its ",
            "temporary directory after these reads."),
        h.p(h.small(
            "Ordinary reads memoize in memory; ", h.code("@cached"),
            " adds persistence. Bump ",
            h.code("@cached v\"2\" result = …"), " to invalidate stale files.",
        )),
    )
end
