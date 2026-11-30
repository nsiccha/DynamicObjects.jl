# --- Wait observers -------------------------------------------------------------------------
#
# A process-wide registry of callbacks that DynamicObjects tells, with the outcome and the
# start and end time only, about the time a task spends inside DynamicObjects on something
# other than its own code: joining a computation another read started, waiting for a job-queue
# slot, a queue worker's startup and the transfer of a computation and its result, and reading
# or writing a disk entry (snag `render-timings-w-893c712e`). A layer above keeps its own
# record in its own scope: every call runs with the requesting code's `ScopedValue`s in force,
# in a queue worker too.
#
# Unregistered, a report site costs one atomic load (`_WAITS_OBSERVED`), and the read paths
# reach it only once they know they must wait: a read that hits, or starts its own
# computation, never does.

const _WAITS_OBSERVED = Threads.Atomic{Bool}(false)
const _WAIT_OBSERVERS_LOCK = ReentrantLock()
mutable struct _WaitObservers
    @atomic list::Vector{Any}   # replaced on every change, never mutated
end
const _WAIT_OBSERVERS = _WaitObservers(Any[])

"""
    DynamicObjects.observe_waits!(f) -> f

Call `f(outcome::Symbol, started::Float64, ended::Float64)` for each stretch of time a task
spends inside DynamicObjects on something other than its own code, in every process where it
is registered: register it in the owning package's `__init__`, which also runs in each queue
worker that loads the package. `started` and `ended` are `time()` readings (seconds since the
Unix epoch, so records from the requester and its workers line up). `f` receives no object,
property, argument or value. `outcome` is one of:

- `:wait` — a read found the computation it needs already running, started by another read,
  and blocked until it ended: a blocking read, or a blocking `fetch` of the
  [`Pending`](@ref) a polling read got back for such a computation. A read that waits for a
  computation it started itself (through an executor, `@queued` or as a poll) reports no
  `:wait`; that time is the computation's own plus the outcomes below. Neither does a
  `fetch` of a hand-made `Pending` or of one from [`entries`](@ref), as a job ledger's
  watcher uses.
- `:queue` — a `@queued` computation waited for a slot of a capped job queue
  ([`configure_queue!`](@ref DynamicObjects.configure_queue!)), from its enqueue until it
  started.
- `:worker_start` — a computation sent to a queue worker waited for the worker process to
  start or to load packages.
- `:worker_send` — sending a computation to a queue worker: in the requesting process,
  addressing the object and arguments, reserving a worker and sending the call; in the
  worker, rebuilding the object and arguments and bringing them up to date (`sync!`).
- `:worker_reply` — returning a worker computation's result: in the worker, preparing and
  serializing it; in the requesting process, receiving and rebuilding it.
- `:disk_load` — reading a stored entry (`@cached`, `@mmap`, governed automatic storage, or
  one a worker published), including naming it, which hashes the arguments. A path-lock wait
  for another writer of the same entry is included.
- `:disk_save` — writing an entry, and for `@mmap` mapping it back.

`f` runs on the task that spent the time, or, for `:queue` and the requesting side of the
worker outcomes, on the task running the queued computation. Either way the `ScopedValue`s of
the code that asked for the computation are in force: the reader's for `:wait`, the
requester's for queued work (as `@queued` bodies see them), and in a worker the values
[`carry_to_worker!`](@ref DynamicObjects.carry_to_worker!) carried. So a layer keeps its own
records under its own scoped value and records nothing outside it.

Each call to `f` is one stretch, reported once it ended, also when it ended with an error.
The stretches reported on one task do not overlap one another; they can lie inside the time
of a computation running on that task, as a body's own read of a stored entry does. Keep `f`
short: it runs inside the read, the queued computation or the worker's control loop. A
throwing `f` is logged and the work continues.

With nothing registered, each report site costs one atomic load. Registering the same `f`
again does nothing. Remove it with [`unobserve_waits!`](@ref DynamicObjects.unobserve_waits!).
"""
function observe_waits!(f)
    lock(_WAIT_OBSERVERS_LOCK) do
        list = @atomic :acquire _WAIT_OBSERVERS.list
        if !any(g -> g === f, list)
            @atomic :release _WAIT_OBSERVERS.list = Any[list; Any[f]]
        end
        _WAITS_OBSERVED[] = true
    end
    f
end

"""
    DynamicObjects.unobserve_waits!(f)

Stop calling `f` (registered with [`observe_waits!`](@ref DynamicObjects.observe_waits!)).
"""
function unobserve_waits!(f)
    lock(_WAIT_OBSERVERS_LOCK) do
        list = filter(g -> g !== f, @atomic :acquire _WAIT_OBSERVERS.list)
        @atomic :release _WAIT_OBSERVERS.list = list
        _WAITS_OBSERVED[] = !isempty(list)
    end
    nothing
end

# The start of a stretch that may be reported: `time()`, or 0.0 while nothing is registered.
_wait_clock() = _WAITS_OBSERVED[] ? time() : 0.0

# Report a stretch of `outcome` from `started` (a nonzero `_wait_clock()`) to `ended`.
function _observe_wait!(outcome::Symbol, started::Float64, ended::Float64=time())
    for f in @atomic :acquire _WAIT_OBSERVERS.list
        try
            Base.invokelatest(f, outcome, started, ended)
        catch err
            @error("DynamicObjects: a wait observer threw; the work continues",
                   observer=f, outcome, exception=(err, catch_backtrace()), maxlog=10)
        end
    end
    nothing
end
