# Qualified public contracts need an explicit inventory: Documenter's :exports
# check does not catch their removal from the reference pages.
const QUALIFIED_PUBLIC_DOCS = [
    "DynamicObjects.$name" for name in (
        "MemCacheEntry", "memo_native_bytes", "clear_cache!", "canonical_hash", "RemountSharedContextError",
        "save", "load", "progress_notes", "run!", "abandon!", "property_executor",
        "await_deferred", "property_settled", "configure_queue!", "queue_settings",
        "job_queue", "JobQueue", "QueuedItem", "observe_queue!", "unobserve_queue!",
        "queued_items", "queue_position", "abandon_queued!", "QueuedCall", "enqueue!",
        "QueueExecutor", "worker_status", "restart_worker!", "install_worker_launcher",
        "RemoteComputationError",
        "carry_to_worker!", "on_requester_message!", "send_to_requester",
        "ComputeTraceEvent", "ComputeTraceInvalidation", "observe_waits!", "unobserve_waits!",
        "precompile_indexed_property!", "has_ended",
    )
]

# The lint that all our documentation sites share, from the DocsFits commit that
# Project.toml pins. It needs no installed package: `julia docs/lint.jl`.
# Through git, because raw.githubusercontent.com refuses some GitHub runners (503).
using TOML
include("pages.jl")
let source = TOML.parsefile(joinpath(@__DIR__, "Project.toml"))["sources"]["DocsFits"], dir = mktempdir()
    run(`git clone -q --no-checkout $(source["url"]) $dir`)
    run(`git -C $dir checkout -q --detach $(source["rev"])`)
    include(joinpath(dir, "src", "Lint.jl"))
end
Lint.lint_docs(@__DIR__, DOCS_PAGES; figure="fit_figure(", documented=QUALIFIED_PUBLIC_DOCS)
