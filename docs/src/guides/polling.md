# Polling and progress

Request a property without blocking the caller, distinguish a pending result
from a completed value, and inspect progress. Both scalar and indexed
properties support polling. A normal blocking read computes inline on its
caller's task unless an executor changes that policy.

## Scalar polling

`fetchproperty` starts or observes a scalar computation and passes the result
and status to a callback. This example holds the computation behind a channel,
so the pending state is reproducible without timing assumptions.

```@example polling
using DynamicObjects

@dynamicstruct struct Work
    gate::Channel{Nothing}
    "A gated scalar computation."
    value = (take!(gate); 42)
    scaled(gain) = gain * value
end

work = Work(Channel{Nothing}(1))
pending = fetchproperty(work, :value) do result, status
    result
end
@assert pending isa Pending # hide
__docs_output__ = begin # hide
pending isa Pending
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

The callback runs with a `Pending` handle while work is in flight. It can
render a waiting state without fetching the value. Calling `fetch` on that
handle blocks until the computation completes or throws.

```@example polling
put!(work.gate, nothing)
@assert fetch(pending) == 42 # hide
__docs_output__ = begin # hide
fetch(pending)
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

Once a computation has failed, later polls throw its error again instead of
starting it over. An ordinary read `work.value`, or `retry_failed=true`, computes
it afresh. So does the first poll after `@clear_cache! work.value`, which drops the
failure. This holds for `fetchindex` too.

To ask a handle without waiting, use `isready(pending)` for "is a value there?" and
[`DynamicObjects.has_ended`](@ref) for "has this computation ended?". After a failure only
the second is true, and it stays true while a retry runs under a new handle. That makes it
the test for releasing whatever a program keeps for each running computation.

## Indexed polling

`fetchindex` is the corresponding operation for an argument-taking property.
Its callback also receives `(result, status)`. A completed entry returns its
value immediately; an unfinished entry returns a handle.

```@example polling
result = fetchindex(work.scaled, 2) do value, status
    value
end
value = result isa Pending ? fetch(result) : result
@assert value == 84 # hide
__docs_output__ = begin # hide
value
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

Polling does not require `@cached`. Disk persistence is a separate choice.
Repeated requests for the same entry share its in-flight computation.
`force=true` on `fetchindex` invalidates the requested entry before requesting
it again; use the [cache guide](caches.md) to choose the invalidation scope.

## Read options

A call passes every keyword to the property. The functions that read a property
take options too: `fetchindex` has `force` and `retry_failed`, `memoize!` has
`fetch` and `retry_failed`, and `fetchindex!` has all three. For example,
`memoize!(work.scaled, 2; fetch=identity)` returns a handle, while
`work.scaled(2; fetch=identity)` throws because `scaled` has no such keyword.

If a property has a keyword with one of these names, put its arguments in a
[`PropertyCall`](@ref). Do the same when forwarding keywords you did not choose,
such as the parameters of a web request.

```@example polling
@dynamicstruct struct Exports
    report(format; retry_failed=false) = "$format, retry_failed = $retry_failed"
end

exports = Exports()
call = PropertyCall("pdf"; retry_failed=true)
result = fetchindex(exports.report, call; retry_failed=false) do value, status
    value isa Pending ? fetch(value) : value
end
@assert result == exports.report("pdf"; retry_failed=true) == "pdf, retry_failed = true" # hide
__docs_output__ = begin # hide
result
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

`getstatus(exports.report, call)` and `invalidate!(exports.report, call)` find the
same entry, which is the one `exports.report("pdf"; retry_failed=true)` uses.

## Progress

An object supplies a Treebars progress root by default. A property's docstring
labels its progress node. Reads visible inside a property body attach under
the reader; the status passed to a poll callback is the node for the observed
computation, or `nothing` when progress is disabled.

```@example polling
status = getstatus(work.scaled, 2)
__docs_output__ = begin # hide
(root_exists = work.__status__ !== nothing,
 entry_status_exists = status !== nothing)
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

Pass `__status__ = nothing` when constructing an object to turn its progress
off. To label a root, provide a Treebars node as that keyword. The
[`fetchindex!`](@ref) and [`fetchproperty!`](@ref) overloads accept a progress
node when a caller needs explicit attachment. `@fetch!` threads those reads
through a block; ordinary property bodies already attach their visible reads.

## Queued work

`@queued` on an indexed property routes its computations through the package's
process-wide [`job_queue`](@ref DynamicObjects.job_queue).
[`configure_queue!`](@ref DynamicObjects.configure_queue!) sets its concurrency
cap: `max_running=0` admits work immediately; a positive cap makes later work
wait in FIFO order. Cached values never queue, and callers with the same
arguments share one memoized computation. A queued computation gives back its
slot when it waits for another queued computation, allowing its child to run.

An application can also create a separate queue and submit a
[`QueuedCall`](@ref DynamicObjects.QueuedCall). This call returns its computed
value through `fetch` without creating a property cache entry.

```@example polling
queue = DynamicObjects.JobQueue(max_running=2)
call = DynamicObjects.QueuedCall(() -> sum(abs2, [1, 2, 3]))
DynamicObjects.enqueue!(queue, call)
result = fetch(call)
@assert result == 14 # hide
__docs_output__ = begin # hide
result
end # hide
show(stdout, MIME"text/plain"(), __docs_output__) # hide
println() # hide
```

Use [`queue_settings`](@ref DynamicObjects.queue_settings) and
[`queued_items`](@ref DynamicObjects.queued_items) to inspect admission.
[`observe_queue!`](@ref DynamicObjects.observe_queue!) registers an enqueue
observer; [`unobserve_queue!`](@ref DynamicObjects.unobserve_queue!) removes it.
[`abandon_queued!`](@ref DynamicObjects.abandon_queued!) withdraws waiting work
without interrupting computations already admitted.

## Worker processes

Use `DynamicObjects.configure_queue!(; workers=2, max_running=2)` to run two
independently submitted `@queued` computations concurrently. For example,
while a fit runs on one process, a figure from the same root can use the idle
process. A nested read in the fit runs on the fit's process. Each process
keeps its own memory cache. Workers send memory-only results in bounded
pieces, so a result can exceed the size of a single socket read on macOS.
The requester reassembles the result in memory. For `@cached` and `@mmap`
results, the worker publishes the file and the requester loads it.

For a result larger than 64 MiB, look for `DynamicObjects: large worker result`
in the forwarded worker stderr. It gives the worker PID, request ID, owning
type, property, abbreviated arguments and serialized byte count before the
first piece goes out. To inspect smaller results, run
`DynamicObjects.configure_queue!(; worker_reply_warn_bytes=1024^2)`.
The next submissions to that queue use the 1 MiB threshold, including on
already-running workers. Restore the default with `worker_reply_warn_bytes=64 * 1024^2`.

On disconnect, the requester logs a warning for each outstanding call assigned
to that worker. Match the worker PID and request ID across the two logs. If a
transfer was interrupted between pieces, the warning gives the event kind and
its full serialized byte count. Before a header arrives, the size is unknown.

The queue counts requests from assignment through completion, including time
spent starting a process or loading packages. When workers have equal loads,
the queue prefers one that recently used the root. The root type must belong to
a package each worker can load. `workers=1` uses one child and `workers=0`
runs admitted work in the requester.

In a pool, `DynamicObjects.worker_status().processes` lists each process's PID
and outstanding request count. Pass the observed PID to
`DynamicObjects.restart_worker!(; pid)` to replace that process. The other
processes continue their work. Surplus processes retire after five minutes idle
by default. An open compute scope keeps the processes it used until it closes.

To overlap package loading in the parent and worker, configure the queue before
importing the package. This example uses the `TOML` standard library. In an app
entry script, use the name of the package that defines your queued computations.

```@example eager_worker
import DynamicObjects
app_id = Base.identify_package("TOML")::Base.PkgId
DynamicObjects.configure_queue!(; workers=1, worker_start=:now, worker_preload=[app_id])
using TOML
settings = DynamicObjects.configure_queue!(; worker_preload=[TOML])
@assert settings.workers == 1 # hide
DynamicObjects.configure_queue!(; workers=0, worker_start=:lazy, worker_preload=[]) # hide
settings.workers
```

Configuration returns after launching the child with its package list.
The child can initialize the package during the parent's import. A later call
that names the same package by module keeps the worker. If the first request
arrives during preload, it waits for initialization.

With `worker_start=:now`, the queue starts a replacement after an unexpected
exit and loads its `worker_preload` packages even while idle. Work already
running in the lost process receives `ComputeAbandoned`. That failure is not
kept: the next read or poll of the property, or of anything that failed
because it read it, computes again. Other workers keep
their PIDs and their work. A surplus worker stopped by its idle timeout starts
again on demand. With the default `:lazy` setting, a request assigned to the
vacant slot starts its replacement.
The configuration reference describes retry limits and preload settings. Use
[`worker_status`](@ref DynamicObjects.worker_status) to inspect the process and
[`restart_worker!`](@ref DynamicObjects.restart_worker!) to replace it.
[`carry_to_worker!`](@ref DynamicObjects.carry_to_worker!) registers named
package scoped values for transport; unregistered scoped values do not travel.
Worker computations can send messages through
[`send_to_requester`](@ref DynamicObjects.send_to_requester) to a handler
registered with [`on_requester_message!`](@ref DynamicObjects.on_requester_message!).

To account for time a long run spends waiting rather than computing, a
package registers [`observe_waits!`](@ref DynamicObjects.observe_waits!) in its
`__init__`. Its observer hears of each join of another read's computation,
queue wait, worker startup, transfer to or from a worker, and disk read or
write, with only the outcome and the start and end time, under the scoped
values of the code it was spent for. A worker that loads the package reports
its own part too.

## Executors and errors

Framework code can supply a [`Deferred`](@ref) executor as the `fetch` option of
[`memoize!`](@ref), with
[`property_executor`](@ref DynamicObjects.property_executor) selecting it for
a declaration. [`await_deferred`](@ref DynamicObjects.await_deferred) lets its
blocking waits cooperate with the scheduler. Keep synchronous computations as
ordinary properties unless the application needs a scheduling policy.

A failed body is reported through [`PropertyComputationError`](@ref).
[`unwrap_error`](@ref) retrieves the underlying exception for error reporting.
Invalidation retracts a cached computation; it does not forcibly stop arbitrary
Julia code already running. See [`ComputeAbandoned`](@ref) for work abandoned
before execution.

### Cyclic property reads

If a property would wait for its own result on the same Julia task, the
read fails immediately. For example, with `a = b` and `b = a`, reading `a`
reports `Cyclic property computation: a → b → a`. Supplying `b=7` at
construction breaks the cycle and makes `a` return `7`.

The same check applies to `fetch` on a pending result. Polling without
fetching is safe. Other tasks can still wait for the result and receive
the same failure if the computation fails. A different index or a new
computation after invalidation can use the same property name. Cycles
that span multiple tasks are outside this check.

[Cached signal analysis](../examples/signal.md) uses [`with_compute_trace`](@ref)
to distinguish work from cache reuse without relying on elapsed times.
