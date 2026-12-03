# title: Indexed properties — memoized by default
# description: Repeated calls reuse their result; fresh computes without changing the memo.
# tags: indexed, IP, memo

# Call syntax declares an indexed property. Ordinary calls memoize per argument
# tuple; fresh(ip, args...) bypasses both reads and writes of that cache.
@dynamicstruct struct FilterDemo
    items = [1, 2, 3, 4, 5, 6]
    filter(pred) = Base.filter(pred, items)
end

let app = FilterDemo()
    first_value = app.filter(iseven)
    repeated = app.filter(iseven)
    fresh_value = DynamicObjects.fresh(app.filter, iseven)
    @assert repeated === first_value
    @assert fresh_value == first_value && fresh_value !== first_value
    @assert app.filter(iseven) === first_value
    h.article(
        h.h4("FilterDemo()"),
        h.p(h.code("app.filter(iseven)"), " returns ", h.code(repr(first_value)), "."),
        h.ul(
            h.li("A repeated call returns the same stored array: ",
                 h.code(string(repeated === first_value))),
            h.li(h.code("fresh(app.filter, iseven)"),
                 " computes an equal, separate array: ",
                 h.code(string(fresh_value == first_value && fresh_value !== first_value))),
            h.li("The original memo entry is retained: ",
                 h.code(string(app.filter(iseven) === first_value))),
        ),
        h.p("Treat returned arrays as read-only: mutating a cached value also changes ",
            "what later readers receive. Use a copy when mutable output is needed."),
    )
end
