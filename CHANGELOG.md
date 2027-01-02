# Changelog

All notable changes to DynamicObjects.jl are documented here, newest first.

Every landing that adds or changes public API (an export, a macro or marker, a
keyword, a method, or documented behaviour a dependant can rely on) bumps the
patch digit in `Project.toml` and adds its entry under a new heading at the
top of this file. An entry that breaks something a dependant relies on says
**Breaking:** and what to change. The minor digit, the breaking one in
[semantic versioning](https://semver.org/) before 1.0, last moved at 0.5.0.
A package or app that calls that API states the version as its floor, for
example `[compat] DynamicObjects = "0.5.1"`. An environment that pins an older
DynamicObjects commit is then refused when it resolves, with
`Unsatisfiable requirements detected for package DynamicObjects`, instead of
failing or silently behaving differently at run time.

## 0.5.93

- `@clear_cache! obj.item()` now drops just the entry with no arguments, including
  when a splat is empty. Use `@clear_cache! obj.item` to drop all keys and dependents.
  If `c = PropertyCall(3)`, `@clear_cache! obj.item(c)` clears the call with `c` as
  its index. `DynamicObjects.clear_cache!(obj, :item, c)` clears `obj.item(3)`
  like `invalidate!(obj.item, c)`, even before the first read from disk.
- `execute_materialization` again calls a function supplied for a constructor
  input such as `transform(i)`. A fetch selector requires a memoized property.

## 0.5.92

- A property's keyword named `transient` now reaches only the property. On an object with a
  progress node, the node took it as a setting of its own. A value other than `true` or
  `false` then threw `TypeError: non-boolean ... used in boolean context`, and a `@queued`
  call never returned. A documented property that requires the keyword always threw, and
  `false` kept every finished node in the tree. A label such as `"Shows $transient"` now
  shows the given value.

## 0.5.91

- **Breaking:** A call of an indexed property now passes every keyword to the property.
  Before, `fetch` and `retry_failed` were taken as read options, so a property with a
  keyword of that name ran with its default or threw. Inside `@fetch!` and
  `@progress`, `force` was taken too. This also holds for `maybememoize!` and
  `maybefetchindex!`.
  Change a call that passes an option: `object.work(1; fetch=Deferred(executor))`
  becomes `memoize!(object.work, 1; fetch=Deferred(executor))`. An unchanged one throws an
  unsupported keyword error, unless the property collects keywords with `kw...`.
- `PropertyCall(args...; kwargs...)` holds a property's own arguments apart from the options
  of the function that reads it. `memoize!`, `fetchindex`, `fetchindex!`, `fresh`,
  `getstatus`, `invalidate!` and `execute_materialization` accept one in place of loose
  arguments. Use it when a property has a keyword named `fetch`, `retry_failed` or `force`,
  or to forward keywords of any name.
- `fetchindex!(nothing, ip, ...)` accepts `force=true`, as it does with a progress node.
- A call that finds its value in memory no longer allocates. It took 64 bytes or more.
- **Breaking:** `precompile_indexed_property!` takes the types of `fetch` and `retry_failed`
  in its new `options` keyword, for a `memoize!` call with a `PropertyCall`. `kwargs` holds
  only the property's own keywords.

## 0.5.90

- A `remount` view can now be the first to read a registered external
  `@include` child, including an indexed one, and share its memoized and
  in-flight work with the retained object and later views. This applies to
  direct constructors whose arguments are independent of request context.
  Each view keeps its own parent, request, prefix and progress.

## 0.5.89

- Inside `@fetch!`, `@progress` and `@PROGRESS`, an explicit `@fresh` call now
  bypasses a cached value and `@memo!` reuses a result even for a property
  declared `@fresh`. Ordinary calls still follow the declaration.
- **Breaking:** The checks for a cache version that reads its own cache path and for an
  identity that reads the version now consider all overloads of a property.
  Changing their order used to hide a forbidden read. If only one overload
  needs that read, give it a separate name outside the version or identity.
- `print_structure` now shows properties named `cache`, including their children.
  The internal storage field stays hidden.

## 0.5.88

- A name with two underscores at both ends, such as `__appdata__`, may again be declared both
  as an input and with a value, and the input wins. 0.5.87 meant to allow this for a default
  that a surrounding macro adds, but on Julia 1.14 it refused one added by a macro that
  expands to `@dynamicstruct`.

## 0.5.87

- `@dynamicstruct` refuses a name that is declared both as an input and with a value, such
  as `x` beside `x(k) = 10k` or `x = 5`, and names both lines. Before, reading `x` always
  returned the input: `object.x(2)` failed with `objects of type Int64 are not callable`,
  and `x = 5` had no effect. Rename or remove one of the two. For an input with a default
  value, keep only `x = 5` and pass `x` as a keyword.

## 0.5.86

- A property, an indexed property or an `@include` may be named `cache`. Before, the
  declaration was accepted but `object.cache` still returned the internal storage that every
  object keeps in a field of that name, so `object.cache(2)` failed with
  `objects of type DynamicObjects.PropertyCache{...} are not callable`.
- An input named `cache` is refused with a message that says why. It never worked: Julia
  refused the struct with `duplicate field name: "cache" is not unique`.

## 0.5.85

- `@dynamicstruct` warns about a description that no declaration follows, with the file and
  line it was written at. Its text belongs to no property: another description comes next,
  or the body ends. Before, it was dropped silently. The struct is still defined.

## 0.5.84

- `@clear_cache! object.property` drops a recorded failure of a bare property and of what
  reads it. Before, only an indexed property lost its failures, so
  `materialization_state` still answered `:failed` after the clear and
  `fetchproperty` threw the old error. The same holds for a property that a `remount`
  view holds itself, and for `sync!` after a tracked input changed.
- `clear_cache!` and `sync!` also return the names whose failure they dropped, and
  dropping one with `clear_cache!` or `clear_mem_caches!` moves `object_version`. An
  object that failed because of the cleared one computes afresh after its next `sync!`.

## 0.5.83

- New `DynamicObjects.has_ended(handle)` tells, without waiting, whether the computation a
  `Pending` handle was given for has returned, failed or been invalidated. It stays `true`
  while a retry runs. `isready` is only `true` while a value is there, so it never became
  `true` after a failure.

## 0.5.82

- `unwrap_error` looks inside a `CapturedException`, which is what `asyncmap` throws.
  Before, it returned that wrapper instead of the error, so a caller that tells errors
  apart by type did not recognize one thrown inside `asyncmap`.
- A computation that failed because work it read inside `asyncmap` was abandoned
  (`ComputeAbandoned`) is computed afresh at the next read. Before, the failure was kept.
- In a `remount` view, a shared `@include` child can read request data from its parent
  inside `asyncmap`. Before, this threw `RemountSharedContextError`.

## 0.5.81

- **Breaking:** every `remount` view has its own progress tree. Before, the views of an
  object whose type does not declare `__status__` all reported into the retained object's
  tree, which kept entries for every request. Render the view's `__status__` instead of
  the retained object's. An object built with `__status__ = nothing` has silent views.
- A view that waits for work another view started shows that work in its own tree.
- `remount(obj; __status__ = node)` works for every type, not only for one that declares
  `__status__`.
- Trying a failed property again replaces its failed progress node. Before, every attempt
  left one more in the tree.
- An `@include` child in a plain `@dynamicstruct` can read request data from its parent in
  a view. Before, this threw `RemountSharedContextError` when the child's constructor call
  read no request data. Views still share the child's other work.
- A child of a type that does not declare `__parent__` belongs to the view that reads it.
  Before, a view could read the retained object's value of a parent property through such
  a child instead of its own, if the retained object had built the child first and the
  child was registered as nested, as `@htmx` does.

## 0.5.80

- **Breaking:** polling a failed bare property with `fetchproperty` throws the recorded
  failure, as `fetchindex` does. Before, every poll started the failing computation over
  and returned a new `Pending`. To compute it afresh, pass the new keyword
  `retry_failed=true` or read `o.name`.
- A `@cached` value that is `nothing` is loaded from disk. Before, every new object
  computed it again unless `__strict__ = false`.
- Properties read in the argument defaults of an indexed property, a local function or a
  lambda now count as its dependencies, so `remake`, `remount` and `clear_cache!` no
  longer keep a value built from an old default. Likewise for the defaults of an inline
  child's indexed properties that read `__parent__`.
- Argument defaults follow Julia's scoping: a later default sees the earlier arguments,
  so with a property `x`, `f(; x=1, b=x)` uses the argument for `b`. A type parameter
  with bounds, such as `where {Int<:T<:Real}`, shadows a property of the same name.
- Bodies under `@fetch!`, `@progress`, `@PROGRESS`, `@dynamic_progress`, `@memo!` and
  `@fresh` may contain local methods, assignments to fields and qualified macro calls.
  These failed to compile.
- An inline child that declares a parent's name as `fit(k)::T = …`, `(a, b) = …`,
  `(; a) = …` or a nested `struct` replaces the forwarded one. Before, the name was
  declared twice.
- `(; a::T, b) = cfg` in a declaration declares `a` too; it was dropped without a
  message. A slurp there (`(; a, rest...) = cfg`) is refused with an explanation.
- `structure`, `print_structure` and the lints handle properties typed as a `Union`, a
  `Tuple` or an abstract type, and calls with optional, variadic or unnamed arguments.
  The lints for a thin `@cached` property and for a child used once also cover indexed
  properties and inline children. `lint_index` warns when it cannot analyze a type,
  instead of reporting no lints. Results are listed in declaration order.
- A `PropertyComputationError` nested in another one prints when it has no backtrace.

## 0.5.79

- Clearing or invalidating a property that returns another object's indexed
  handle now drops the cached reference and preserves the owner's entries.
  `clear_mem_caches!` also preserves entries behind a borrowed constructor
  override, even when both objects use the same property name.
- After `clear_cache!` refreshes children in a container, the next unchanged
  `sync!` keeps results recomputed from those children. An independent change
  to any element still invalidates its dependents.
- A child held by another object or an older remount view now refreshes
  cached parent reads when the parent changes. Each view keeps its own inputs.

## 0.5.78

- On Windows, an `@mmap` DataFrame can now be recomputed when switching
  Arrow versions. The reader releases the rejected file before cache recovery
  deletes it. A successful read keeps its columns mapped as before.

## 0.5.77

- `execute_materialization(context, object, :result, :draft)` now accepts a
  `Symbol` as the first index. It uses the same cache entry as
  `execute_materialization(context, object, object, :result, :draft)`.

## 0.5.76

- When Arrow 3 rejects a string with invalid UTF-8, automatic storage now
  serializes the DataFrame so its original bytes survive a cache reload.
  An explicit `@mmap` reports the offending column and suggests `@cached`.
  Valid strings still use memory mapping.

## 0.5.75

- `DynamicObjects.precompile_indexed_property!` no longer throws `Tuple field type
  cannot be Union{}` for a memoized call that always throws, such as
  `boom(i::Int) = error("always")`. It requests the call's other steps and returns the
  report, with `result_type` `Union{}` and no `:store` step: such a call never stores a
  value, so nothing is missing. `Union{}` in `result_types` is ignored in the same way.
  A `__status__`, `__substatus__` or `property_executor` that always throws no longer
  stops it either: the steps that need its value are reported as `skipped`.

## 0.5.74

- `@mmap` DataFrames work with Arrow 3 as well as Arrow 2 (`[compat] Arrow = "2, 3"`),
  and no longer need a fork of Arrow. Cache files that Arrow 2 wrote stay valid with
  Arrow 3, except that a frame with a list, tuple, record or `Dict` column is recomputed.
  Arrow 2 recomputes every frame that Arrow 3 wrote.
  CategoricalArrays releases after 0.10.8 accept only Arrow 2, so a project that uses
  one stays on Arrow 2. With Arrow 3 a categorical column comes back as `String`.
- With Arrow 3, a loaded `@mmap` DataFrame keeps the element types it was saved with:
  `String`, `DateTime` and `Dict` values do not become Arrow 3's own types. They are
  converted as they are read, so text stays in the mapped file; Arrow 3 itself keeps 16
  bytes per string in memory.
- **Breaking** once a project moves to Arrow 3: a declared `@mmap` DataFrame with a
  string that is not valid UTF-8 fails to save. So does one with a tuple, record or
  `Dict` column that holds a type Arrow stores with a label, such as `Symbol`, `UUID`,
  `Char` or `Day`, or with tuples that can hold `missing`. Store the property with
  `@cached` instead.
- With Arrow 3, assigning into a column of a loaded `@mmap` DataFrame is still an error,
  but no longer a `ReadOnlyMemoryError`. Copy the frame to change it.
- New dependency: MappedArrays.

## 0.5.73

- `DynamicObjects.precompile_indexed_property!` now covers indexed calls with two
  or more positional arguments, owners with nested `@struct` / `@include` children,
  and `fresh` / `@fresh` calls on progress-enabled objects without leaving
  DynamicObjects methods to compile on the first call. The indexed-call pipeline
  specializes on argument count (`Vararg{Any,N}`) instead of widening trailing
  arguments to `Vararg{Any}`, `_adopt_source_child` guards its `remount`-view
  dispatch inline so ordinary objects do not dynamically dispatch on abstract
  `PropertyCache`, and fresh calls request `_computeproperty_body` with
  `__status__::Nothing` as runtime calls pass it.

## 0.5.72

- `DynamicObjects.precompile_indexed_property!(T, name, args; kwargs, fresh)` asks
  Julia to compile a call such as `catalog.item(7; lang="en")` from its types,
  without constructing a `T`, running the property or storing a value. It reports
  which steps of the call (`:call`, `:lookup`, `:progress`, `:body`, `:store`) were
  accepted, declined or skipped, so a package can decide whether incomplete coverage
  is an error. A package that requested DynamicObjects' internal methods by name
  can call this instead.

## 0.5.71

- Pin `nsiccha/Malt.jl` `dogfood` to `ca7ef5b8` and precompile its
  `ExternalProcess` exit-polling task (`_PollExternalExit`), removing the last
  remaining early-worker-specific application compilation (the `Timer` callback
  closure inside `Base.wait(::Malt.ExternalProcess)` that previously compiled
  0.5 s after taking over a `with-queue-worker` worker). Consumers using the
  launcher should advance both `DynamicObjects` and `Malt` (`dogfood`
  `ca7ef5b8`) and rebuild their system image; launchers installed by 0.5.69 or
  later work unchanged.

## 0.5.70

- Precompile the constructor of the early worker's cleanup hook. The
  0.5.69 results below apply to the package image. With a system image,
  the application could still compile this constructor when it received
  an offer from `with-queue-worker`. Rebuild the image to include the fix.
  The launcher from 0.5.69 works unchanged.

## 0.5.69

- Taking over an early queue worker started by `with-queue-worker` no longer
  compiles DynamicObjects' handoff code in either process. Compared with a
  worker the queue starts itself, on Julia 1.10 with DynamicObjects' package
  image, the takeover compiled 32 more methods in the application and 30 more
  in the worker; it now compiles one more in the application (the timer of
  Malt's `wait` on a process Malt did not start) and none more in the worker.
  The worker's side of the handoff (`worker_startup.jl`'s
  `DynamicObjectsWorkerStartup` module) was a script, which no package image
  or system image can hold, and the application's side was outside the
  precompile workload and checked the worker's announcement, a serialized
  `Dict{String,Any}`, by dispatching at run time on each value. Both sides now
  live in `DynamicObjects`, the workload runs the handoff in one process over
  a loopback socket, and the early worker announces itself in a NUL-separated
  file that DynamicObjects reads into concrete types. `worker_startup.jl`
  keeps only top-level code that loads `DynamicObjects`, which also removes
  most of the startup program's compilation from workers that
  `configure_queue!(; worker_preload=...)` starts. The launcher embeds the
  startup program, so rerun `DynamicObjects.install_worker_launcher` after
  upgrading; a launcher installed by an earlier version still works with this
  one, but its early worker compiles its startup code as before.

## 0.5.68

- A blocking read or `fetch(::Pending)` that would wait for a property already
  computing on the same Julia task now reports the cycle (for example,
  `a → b → a`) through `PropertyComputationError`. Other readers waiting for
  that result receive the failure. Nonblocking polls still return a handle.

## 0.5.67

- Early queue workers launched through `with-queue-worker` now start cleanly
  when `DynamicObjects` is baked into the worker's Julia system image.
  `DynamicObjects.__init__()` previously parsed and stripped all
  `DO_EARLY_WORKER_*` environment variables before `worker_startup.jl` ran,
  causing `run()` to fall through to `pop!(ARGS)` and exit with
  `ArgumentError: array must be non-empty`. `_parse_env_offer!()` now leaves
  those variables intact whenever `DO_EARLY_WORKER_MODE == "worker"`.

## 0.5.66

- `type_descriptor`, `declaration_graph`, `_type_description`, and the
  `@dynamicstruct`-generated `Base.Docs.getdoc` fallback now read module
  docstring metadata with `Base.Docs.meta(mod; autoinit=false)` instead of
  auto-initializing undocumented modules. Reflecting or querying docs for a
  `@dynamicstruct` defined in a separately precompiled dependency module that
  has no docstrings no longer mutates that module or fails downstream package
  precompilation (`Evaluation into the closed module … breaks incremental
  compilation`).

## 0.5.65

- `DynamicObjects.install_worker_launcher(path)` writes the `with-queue-worker`
  launcher script for Unix applications that start from a large Julia system
  image. Running an app through that launcher starts one queue worker beside
  the application process, authenticates takeover over loopback with a one-time
  token, and hands the running child to `configure_queue!` when flags, project,
  load and depot paths, preloaded packages and environment match. Mismatched
  early workers are stopped and logged with every difference before a normal
  worker starts. Adopting an early worker requires Malt with running-process
  connect support (`nsiccha/Malt.jl` `dogfood` until upstream adopts it); apps
  that do not use the launcher work unchanged on registered Malt 1.5.

## 0.5.64

- With default `@versioned` retention, switching versions retires all entries
  for the previous version even when an open mapping prevents deletion.
  Returning to that key on a fresh object now misses consistently. Cleanup
  warns and retries on later disk access. Failure to record the switch raises
  an error. Use `__hold_recent_version__ = false` on all readers and writers
  that need to keep multiple versions.

## 0.5.63

- `with_cache_entry(reader, object, :property, args...; kwargs...)` lets a
  reader validate or restore a disk entry without computing the property or
  changing its memory cache. On a versioned object, cleanup waits until the
  reader returns successfully and the selected file exists and is nonempty.

## 0.5.62

- `declaration_graph(base, contributions)` extends a previous graph without
  reflecting its types or calling metadata hooks again. It preserves existing
  fragments, lookup data and declaration order. The original graph is unchanged.
- Graph construction and selection share more compiled code across application
  types and allocate fewer temporary collections.

## 0.5.61

- On Linux with glibc, process memory checks skip the measuring collection
  when the cache index has no cold entry. If measurement alone clears pressure,
  repeated probes back off until a poll reaches the 80% target. An eviction
  attempt that finds nothing to release also backs off without another
  collection. New eligible bytes can still shorten the wait, and Julia heap
  checks remain independent.

## 0.5.60

- `TrackedDict` and `PersistentSet` share one live handle per destination and
  process. Relative and absolute links work even before the target exists.
  Reopen a retargeted link to use its new destination. A failed nested
  `get!` on a file-backed dictionary rolls back its own edits even if the
  outer initializer catches the exception.
- **Breaking:** A saved file-backed `TrackedDict` reopens the referenced
  store on restore, including in older records. Keep the referenced files
  available. Use `deepcopy` to save a detached snapshot of nested dictionaries.
  Upgrade all readers before saving records with the new reference format.
- **Breaking:** Open `PersistentSet` handles now see one another's changes,
  including restored and deep-copied handles. Use `collect` for a snapshot.
  `LazyPersistentDict` publishes the dictionary it
  wrote, without repeating conversions. Read through the wrapper to see edits
  instead of retaining the dictionary passed to the constructor.

## 0.5.59

- `TrackedDict{K,V}(pairs...; path)` keeps an application-owned dictionary in a
  file, so it survives a restart. The file is read at the first access, not at
  construction; the given pairs are the initial content, written only when the
  file does not exist yet, so a dictionary emptied before a restart stays empty.
  Each change (`setindex!`, `delete!`, `get!` inserting, `pop!`, `empty!`,
  `notify_change!`) is applied to a fresh copy that is written to a temporary
  file and renamed over the store before the change becomes visible: a write
  that throws leaves the file, the entries and `tracked_version` unchanged, and
  a process killed mid-write leaves the previous file. `sync!`, `on_change!` and
  `tracked_version` work as for an in-memory `TrackedDict`. Constructing a
  dictionary for a file whose dictionary is still reachable in this process
  returns that dictionary, so a store constructed per request shares every
  change; differing key or value types throw an `ArgumentError`. Writers in
  other processes are not coordinated, and the file is not flushed to the device
  (`fsync`) before the rename.

## 0.5.58

- `PersistentSet`, `LazyPersistentDict`, `SharedFileTracker` and `@persist`
  write a store file all or nothing: each change writes the whole content to a
  temporary file beside the store and renames it over the store. A process that
  crashes or is killed mid-write, or a disk that fills, leaves the previous
  content, where before it left a truncated file that the next load (for
  example `PersistentSet(path)`) failed to read. A write the disk accepts only
  in part (a full disk) now raises instead of being renamed into place. A
  mutation whose write throws leaves the in-memory set or dict unchanged too.
  The store file keeps its permission bits, and a symlinked store file is
  written at its target. The new file is not flushed to the device (`fsync`)
  before the rename, so an operating-system crash or power loss is outside this
  guarantee.

## 0.5.57

- **Breaking:** Versioned inline children now store entries below
  `parent_path/child_segment/child_version`. Their version selects their own
  directory, and keeping only the latest version prunes only that child's old
  versions. Existing entries at the former unversioned child path are recomputed
  once; callers inspecting these paths must include the child version. Parent
  and sibling entries, nonversioned children, and explicit path overrides retain
  their existing layout.
- `sync!` settles cyclic object and tracked-collection graphs in one call,
  including remount views. It observes the retained graph before invalidation
  and stamps final object versions after propagation. Each affected object's
  version advances at most once per call; a second call with unchanged inputs
  leaves values and versions unchanged.

## 0.5.56

- Property bodies resolve each `for` range before binding its iterator names.
  Self-named ranges such as `for values in values`, destructuring ranges, and
  ranges that read a property reused by a later iterator now follow Julia's
  scope rules and record their property dependencies. Earlier iterators remain
  visible to later ranges; loop bindings stay inside the loop.

## 0.5.55

- Export `TrackedDict{K,V}` for application-owned mutable collections with
  atomic `get!`, locked reads and writes, snapshot enumeration, and strong
  retention until explicit removal. Mutations advance `tracked_version` and
  notify observers outside the lock. `sync!` observes those changes and nested
  tracked values or dynamic objects, preserving the dictionary while dropping
  affected derived memory and disk entries. Use `@state` when cache clears must
  preserve a collection. The experimental `ThreadSafeDict` and `ProviderRoots`
  constructors migrate to `TrackedDict{K,V}` and `TrackedDict{String,Any}`.

## 0.5.54

- Disk-cache keys encode the property name, positional arguments and sorted
  keyword arguments as separate fields. Calls such as `f(:a_b)` / `f(:a, :b)`
  and `f(Symbol("1"))` / `f(1)` no longer read each other's persisted values.
  Inline-child directories use the same encoding. Names remain bounded and
  portable, including on case-insensitive filesystems, and whole-property
  invalidation matches the full property identity.
- **Breaking:** every disk-entry filename and inline-child directory changes,
  including bare properties and single-Symbol calls such as `f(:north_east)`.
  Existing results recompute once when accessed. Old files are not migrated,
  deleted automatically, or read as a fallback. `clear_disk_caches!` still
  reclaims old files in the current directory; old inline-child directories
  need cache-directory cleanup. Use `@cache_path` to obtain paths rather than
  assembling filenames. Numeric/container `isequal` normalization, keyword
  ordering and stable DynamicObjects argument identities are preserved.

## 0.5.53

- Queue-position updates with progress disabled no longer construct unused
  localized messages. Integer positions, eager progress updates, FIFO
  admission and abandonment behavior are unchanged. Draining a queue still
  updates the remaining positions eagerly; this does not remove that
  quadratic operation count.

## 0.5.52

- Parent invalidation scans only evaluated parts of quoted code. A child's
  quoted `__parent__.name`, `__self__.__parent__.name` or parent-alias access
  no longer causes `sync!` or `clear_cache!` to discard the child's unchanged
  value. Interpolations that read the parent still invalidate, including
  those evaluated through nested quotes.
- Whole-property invalidation retracts opaque remount computations even when
  the shared namespace has no settled value yet, and removes recorded failures.
  Previously a computation in that state could publish stale data after
  `sync!` or `clear_cache!`, and a reader could replay a cleared failure.
  Existing callers retain their own outcome; poll handles and later reads
  resolve a computation started after invalidation.

## 0.5.51

- The read that starts a computation through an executor (a `@queued`
  property, a declared `property_executor`, a blocking call with
  `Deferred`) gets that computation's value or failure, as an inline read
  does, also when an invalidation retracted the computation while it ran.
  The value is then not stored, and the next read computes afresh. Before,
  that read re-resolved like any read waiting for the computation and
  started it again. A `@queued` body that invalidates its own input (a data
  refresh ending in `notify_change!` + `sync!(__self__)`, or
  `clear_cache!`) therefore re-ran without bound, one nested retry per run,
  until `StackOverflowError`. Read through `fetchindex!`, a `@queued @fresh`
  body did the same. Reads that joined the computation (blocking calls,
  `fetch` of a `Pending`) still re-resolve at the invalidation.
- A blocking read whose in-flight computation was retracted re-resolves in a
  loop, not by recursion, so repeated invalidations never grow its stack.

## 0.5.50

- A `ComputeAbandoned` is no longer kept as a key's failure. The reads already
  waiting for the computation when its worker process died, was restarted or
  its executor abandoned it still get the error. The next access starts a
  fresh compute, whatever its `retry_failed`. Before, `@fetch!` reads, sibling
  reads in an `@progress` body, `fetchindex!` and polls through `fetchindex`
  replayed the dead worker's error until `force=true`, `invalidate!`, the
  object was dropped or the process restarted. A plain call of a property
  that read the abandoned one through such a read failed again too. The same
  now holds for a memo whose failure was caused by an abandoned read (its
  `unwrap_error` is the `ComputeAbandoned`), so a whole chain of memos
  recovers from one read. Other recorded failures are replayed as before.
- `fetchindex` documents its `retry_failed` default.

## 0.5.49

- A release batch counts only the results it releases. The cache entries of
  objects that have since died, or that turned ineligible, are dropped from
  the release order as a batch meets them instead of using up its size, so a
  batch can no longer release nothing (and back off) when many cached objects
  have died, as request views and replaced roots do.
- A heap-hint probe no longer waits for growth after a measurement that
  already found pressure. The rule that waits until the estimate is a tenth of
  the hint above the last measurement is for a measurement that found none;
  one above the trigger, such as a measurement taken before the hint was
  lowered, is measured again at the next check. Before, such a process could
  stay above its trigger without measuring or releasing while nothing grew
  (the heap feedback test's intermittent stall on hosted Julia 1.13.4).

## 0.5.48

- A release batch no longer ends at the first cold result whose cache lock
  another task holds. Every result of a cache shares that lock, so under
  concurrent reads and publications a footprint batch sized to the excess
  often stopped after a few results; those few were judged against the whole
  excess, read as ineffective and started the 5-second backoff, and a process
  could stay far over its budget. A release now waits out such a hold for at
  most 10 ms, yielding and never blocking. A sized footprint batch that is
  still interrupted is finished at the next check and judged only once
  complete, against the excess it was decided on; a heap batch interrupted
  that way releases the rest at the next check instead of backing off.
- A footprint batch sized to the excess is judged net of what other tasks
  published while it ran: their results also show in the reading after it, so
  during a burst of computations a release that worked read as ineffective
  and backed off. A batch of at most 16 results, released where the cold
  cache cannot cover the excess, is still judged on the reading alone.
- On Linux with glibc, a footprint-driven batch is decided on the footprint
  that a full collection and `malloc_trim(0)` leave, no longer on a reading
  taken between collections. Between collections the footprint also holds
  garbage and pages the allocator kept, often more than the whole cache, so
  the cold results' size estimates rarely covered the excess and batches
  stayed at 16 results. Such a reading, and the one after each batch, stands
  while the footprint stays within a tenth of the budget of it, so a process
  runs at most one extra full collection per tenth of its budget that its
  footprint moves; `full_collections` counts them. A heap measurement in the
  same check serves as that collection.

## 0.5.47

- `DynamicObjects.observe_waits!(f)` registers a process-wide observer that is
  called as `f(outcome, started, ended)` (Unix seconds) for each stretch a task
  spends inside DynamicObjects on something other than its own code: `:wait`
  (a read joined a computation another read started, including a blocking
  `fetch` of a polling read's `Pending` for it), `:queue` (a `@queued`
  computation waited for a slot), `:worker_start`, `:worker_send` and
  `:worker_reply` (a queue worker's startup and the transfer of a computation
  and its result, reported by each process for its own part), and
  `:disk_load` / `:disk_save` (reading or writing a stored entry, naming it
  included). It runs with the requesting code's `ScopedValue`s in force, in a
  queue worker the carried ones, and receives no object, property, argument
  or value. Registered in a package's `__init__`, it is active in each worker
  that loads the package. With nothing registered a report site costs one
  atomic load; `DynamicObjects.unobserve_waits!(f)` removes it.
- A queue worker now keeps the carried `ScopedValue`s bound while it waits for
  a computation's result and sends it back, not only while it computes.

## 0.5.46

- A call form can be declared without a body: `transform(i)` or
  `lookup(key::Symbol; fallback::Int=0)` on its own line. It is a required
  constructor input, positional like any other fixed field, and its argument
  list is recorded in `meta(T)` (`indices`), `property_signature` and the
  descriptors. Sibling bodies call it as written, `transform(scale)`. Before,
  `@dynamicstruct` failed with
  `MethodError: no method matching union!(::Nothing, ::Set{Any})`.
- A declaration without a body may carry any marker that DynamicObjects does
  not own, such as HTMXObjects' `@include`. The marker is kept in `meta(T)`
  for the package that reads it. DynamicObjects' own markers that act on a
  body (`@cached`, `@mmap`, `@fresh`, `@queued`, `@state`, `@progress`,
  `@PROGRESS`, `@fetch!`, `@dynamic_progress`) are refused there by name, with
  an error that names the property. Before, every marker except `@versioned`
  failed an assertion. `@versioned` on a fixed field is unchanged.
- `property_source_info` works on fixed fields. It threw
  `MethodError: no method matching iterate(::Nothing)` for every fixed field,
  such as `a::Int`.
- `property_source_info(T, prop).signature` prints a call form as Julia
  prints the call, `lookup(key::Symbol; fallback::Int = 0)`, and a call form
  without arguments as `name()`. Keyword arguments printed as a raw
  `$(Expr(:parameters, …))` before.

## 0.5.45

- Open computation scopes no longer keep otherwise unreachable objects,
  their cache keys, inputs or memoized values alive. This also applies inside
  queued worker jobs and with heap-hint retention enabled. Reachable objects
  still share their scoped results until their last reader finishes. Cache
  ownership records follow the cache's lifetime, and scopes discard dead
  records incrementally during continued work.

## 0.5.44

- `mem_cache_entries` lists the entries of an indexed property that a
  `remount` view shares with its retained object under the retained object
  (`entry.object`), also once the view has read the property, as it already
  listed the view's other shared work; `prune_mem_caches!` hands its predicate
  the same entries. Each shared entry is one slot, which the retained object
  and every view read, so a release or prune of it frees the value for all of
  them. Before, a view that had read such a property listed its entries under
  itself, so a census that walked each request view a queue worker keeps (up
  to 64) counted one slot once per view.

## 0.5.43

- Under an explicit heap hint, a process starts by releasing up to 16 cold
  results and measures the change in live Julia heap. Later batches use the
  observed bytes freed per slot to approach the 80% target, up to 1,024 slots
  per batch. Ordinary cache access can continue trimming between Julia's own
  full collections and while footprint-driven releases wait. When other
  owners keep results alive and releases give little relief, heap-driven
  retries back off.

## 0.5.42

- `materialization_state(object, :property, args...; kwargs...)` returns the
  cache state without sizing the cached value. Request handlers can check for
  work already available or in flight even when a result holds a large graph.

## 0.5.41

- On Linux with glibc, the footprint trigger calls `malloc_trim(0)` after the
  collection that follows a released batch, before it reads the footprint
  again. Julia's collector returns freed memory to the system only when the
  peak resident set has grown by a quarter since its last trim, so once a
  process had peaked, released results stayed resident, every batch read as
  ineffective, and the 0.5.37 backoff stopped releasing while the process
  stayed over `DYNAMICOBJECTS_PROCESS_BUDGET_BYTES`.
- Where that trim is available and the estimated sizes of the cold cached
  results cover the excess over the 80% target, a footprint-driven batch
  releases enough results to cover it, up to 1,024, instead of 16. A batch
  still releases at most 16 results without a size estimate. When the cold
  results cannot cover the excess, batches stay at 16 with the 0.5.37 backoff,
  which keeps the cache of a process whose footprint is mostly memory the
  cache does not own. macOS keeps 16-result batches.

## 0.5.40

- Release under an explicit heap hint is decided on live data. Each process
  compares the hint with the live heap a full collection measured. Before, it
  compared it with `Base.gc_live_bytes()`, which also counts everything
  allocated since the last collection and, between full collections, old
  objects that have since died, so it released results every 50 ms on a
  reading that the next collection would have taken under the trigger. When
  Julia's own estimate (what its last collection kept) passes 90% of the hint
  and no full collection has measured it since, the process runs one with
  `GC.gc(true)`. Julia's own full collections count as measurements. One
  measurement decides at most one batch. After a measurement that found no
  pressure or released nothing, the next waits until Julia's estimate exceeds
  it by a tenth of the hint.
- `memo_retention_stats()` reports `full_collections`, the full collections the
  process ran to decide releases.

## 0.5.39

- `materialization_observation(view, :property, arguments...)` on a `remount`
  view reports an indexed entry where the view's next read would find it. An
  entry the retained object or another view computed now reads `:ready`
  (`:pending` while it computes) before this view has read the property. Before,
  a fresh request view reported `:unmaterialized` until it had read the
  property, so a route that branched on the observation showed its "compute"
  path for a value the retained root already held.
- The `@is_cached` docstring says it reads the disk entry only and names
  `materialization_observation(...).state` for an entry in memory.

## 0.5.38

- A package can declare a type it owns as a rebuildable native result once,
  with the one-argument method `DynamicObjects.memo_native_bytes(::T)`. The
  declaration covers every property that returns the type, in any owner,
  including inline `@struct` children and objects that store a copy.
- A three-argument declaration for one property takes precedence over the
  declaration of its result type. Returning `nothing` there keeps that
  property in memory.
- A property without a declaration that returns the same mutable object as a
  declared slot is released with it. Before, the copy kept the resource alive
  after its producer's slot was released, and the next read of the producer
  built a second instance.

## 0.5.37

- When releasing cold cache entries barely reduces the process footprint,
  retries start five seconds apart and back off to once every five minutes.
  A fresh pressure episode or enough newly eligible cache data can trigger
  an earlier attempt. Julia heap pressure continues to trigger its own releases.

## 0.5.36

- A cold worker configured with `worker_start=:now` and a nonempty
  `worker_preload` receives the package list at process launch. Configuration
  returns once the child has been launched. The worker can load the application
  concurrently with the parent's import. Repeating the configuration with the
  same packages keeps the worker and its progress.

## 0.5.35

- The requester and each worker use their explicit Julia heap hint as a soft
  budget for process memory on Linux and macOS. Set
  `DYNAMICOBJECTS_PROCESS_BUDGET_BYTES` at launch to override this budget, or
  set it to zero to use only Julia's heap signal.
- Producers of rebuildable native models can specialize
  `DynamicObjects.memo_native_bytes` for the property and result type.
  `memo_retention_stats` reports the process footprint, estimated native
  bytes released from slots, and the count of released slots of unknown size.

## 0.5.34

- Queue workers warn before sending a result larger than 64 MiB. The warning
  identifies the call and its serialized byte count. Adjust the threshold on a
  running queue with `configure_queue!(; worker_reply_warn_bytes=n)`.
- When a worker disconnects, the requester logs its outstanding calls and the
  total size of any event whose transfer was interrupted.

## 0.5.33

- `remount` views share work that depends on a retained construction keyword,
  even when the keyword's declared default reads request context. Rebinding
  that keyword in a view gives its dependents a separate cache.

## 0.5.32

- Queue workers deliver large in-memory results across multiple socket replies
  so each read fits within the macOS size limit. Replies that combine smaller
  events also have a size limit.

## 0.5.31

- With `worker_start=:now`, an unexpected worker exit starts a
  replacement and loads the configured `worker_preload` packages even when the
  queue is idle. Requests already running in the lost process receive
  `ComputeAbandoned`. Repeated failures trigger up to three background retries.

## 0.5.30

- When `restart_worker!` stops a worker, every computation interrupted on it
  reports `was stopped` followed by the exit code or signal. A worker that
  exits independently still reports `exited while computing it`, even with
  exit code 0.

## 0.5.29

- Restore `memo_retention_stats(queue)` for zero or one configured worker.
  With multiple workers, `stats.workers` reports one snapshot per slot and
  `nothing` for a stopped process.

## 0.5.28

- `configure_queue!(; workers=2)` lets independent queued work run in different
  Julia processes even when it shares one root. The queue assigns work to the
  least-busy process and prefers recent roots on ties. All processes share
  the admission limit, and each has its own progress, failures and memory cache.
- `worker_status().processes` reports the processes in a pool.
  `restart_worker!(; pid)` targets the observed process. Additional processes
  release their memory after `worker_idle_timeout` seconds idle (default 300).
  Default compute threads and the inherited heap hint are split at startup.
- Invalidation and explicit worker cache pruning reach every live replica.
  An invalidated disk writer can discard its temporary file safely while
  another process publishes a replacement.

## 0.5.27

- **Breaking:** With an explicit Julia heap-size hint, the requester and queue
  worker can release cold memoized results under pressure. A later read of a
  memory-only property can run the body again. Use `@cached` when the exact
  result must survive eviction, including stochastic results. The default zero
  hint retains ordinary memoization for the object's lifetime.
- `memo_retention_stats()` reports local releases and heap use.
  `memo_retention_stats(DynamicObjects.job_queue())` includes the live worker.

## 0.5.26

- `with_compute_scope() do … end` releases derived cache entries a group of
  computations created in the caller and queue worker, including on failure.
  Other active scopes keep the entries they use. An ordinary reader keeps its
  usual warm cache. `compute_targets(root, targets)` can release entries at
  an earlier target when the remaining declarations have known dependencies.
- `prune_worker_mem_caches!(keep, root)` runs a predicate on the worker's
  existing copy of a root and returns its eviction counts. Disk files and
  object versions survive pruning.

## 0.5.25

- When a queue worker dies, each affected request's `ComputeAbandoned` prints
  the worker's last stderr lines below the exit reason. This puts Julia crash
  reports in per-request error logs. The `worker_stderr` field holds the excerpt
  (up to 100 lines of output and 64 KiB, with an omission notice when needed).
  The `reason` field keeps its one-line summary. A worker that writes no stderr
  produces no stderr section.

## 0.5.24

- A computation that fails with `ComputeAbandoned` because its worker process
  ended now says how the process ended: the signal that killed it, by number
  and, for the common ones, by name, or its exit code. For example
  `the worker process (pid 14783) exited while computing it, killed by signal 9
  (SIGKILL)`, which a `kill -9` or a system memory killer sends, against
  `killed by signal 6 (SIGABRT)` or `killed by signal 11 (SIGSEGV)` for a crash
  and `with exit code 1` for an exit. The same goes for a worker that dies before
  a computation starts there or during its own start-up, and for one
  `restart_worker!` stops (`was stopped, with exit code 0`, or the signal that
  stop needed). Before, the reason ended at `exited while computing it`, so a
  route log could not tell a memory kill from a crash. The text before the comma
  is unchanged, so a check that matches it still does.
- Everything a worker process writes to its stdout and stderr is printed on this
  process's, prefixed `[Worker <pid>]: ` as before, including what it wrote just
  before it died, such as Julia's crash report. Before, the forwarding stopped as
  soon as the process was gone: of 200 lines a worker wrote to stderr right
  before a `SIGKILL`, 2 were printed.

## 0.5.23

- A `remount` view keeps the keywords its retained object was constructed with.
  Before, a view recomputed such a property from its declared default whenever
  that default read rebound context, handed `__self__` to other code, copied a
  parent property or built a nested child: `remount(T(; a=0.4); ctx=1).a`
  returned the default's value, while `T(; a=0.4).a`, `remake` and
  `clear_mem_caches!` kept `0.4`. An external `@include` child that a view shares
  with its retained object keeps the keywords of its constructor call the same
  way. A name the `remount` call rebinds still takes the rebound value, and the
  request-scoped `__status__`, `__req__` and `__prefix__` stay the view's own.
  Properties that depend on a kept keyword are routed as before.

## 0.5.22

- `sync!` keeps a property the object was constructed with a keyword for, as
  `clear_cache!` and `clear_mem_caches!` already did. Before, a `sync!` that
  dropped what read a changed tracked value dropped the keyword too when its
  declared default read that value, and the next read recomputed the default.
  The same holds wherever the drop step meets an input: what a holder derived
  from a child that dropped something (for `sync!` and `clear_cache!`), a
  computed `@versioned` version given as a keyword, which `sync!` no longer
  re-keys, and the context a `remount` view rebinds.

## 0.5.21

- Queue workers inherit the parent's full `--heap-size-hint` at startup and
  restart, including on Julia versions whose `Base.julia_cmd()` omits it.
  An explicit hint in `worker_exeflags` takes precedence.
  Automatic inheritance preserves the default worker thread settings. The hint
  applies to each process separately and is not a combined memory cap.

## 0.5.20

- Declaration reflection shares dependency analysis, preserving declaration order
  and overloaded-property metadata while avoiding repeated transitive walks.
  Invalidation uses direct reverse edges instead of repeated whole-graph scans.
- `remake` copies settled values directly using a bounded carry plan. Hash/path
  reads no longer hide other dependencies, so overrides invalidate those values
  correctly even when a property also reads an object hash or an opaque property.
- Constant fixed-field reads infer their declared type. Indexed cache hits avoid
  constructing computation/progress closures; constructor overrides, trace events,
  and attached progress retain their existing behavior.
- Macro lowering reuses each declaration's lowered body for analysis and emission.
  Saturated queues update only the appended item's position, and worker child
  lookup avoids copying all indexed entries.
- A small synthetic precompile workload warms shared declaration, reflection,
  property-access and remake paths to reduce first-use compilation for user types.
- Tracing, queues, macro expansion, structure traversal, reflection and invalidation
  now live in separate source files. Retained performance probes cover wide,
  chained and nested declarations, partial/full caches and fresh-process startup.

## 0.5.19

- `declaration_selection(graph, roots; boundaries=())` selects local declaration
  requirements without evaluating properties. It follows dependencies and domain
  links, stops at explicit boundaries, and preserves containing declarations as
  context without selecting their siblings. Results retain original records,
  source/provenance, traversal reasons, and diagnostics for opaque, missing or
  nested dependencies. Selections may overlap or leave declarations unselected.
- `declaration_graph` now links a sibling dependency to every same-name method
  declaration and records dependency-analysis uncertainty on properties and
  domains. Selection remains a declaration plan, not a proof of purity or a
  complete execution graph.

## 0.5.18

- `configure_queue!(; worker_preload=[AppModule], worker_start=:now, workers=1)`
  loads the selected packages in the background worker at boot and after a
  restart, moving their package load off the first computation. Entries may be
  package modules or `Base.PkgId`s. Under `:lazy` they load with the first
  computation; updating the list under `:now` also preloads a running worker.
  The default list is empty, an omitted list is unchanged, and `[]` clears it
  without unloading packages. Failures are logged and remain failures for
  computations requiring the preload. Property evaluation and first-call
  compilation still happen when requested.

## 0.5.17

- A process with a worker (`configure_queue!(; workers=1)`) no longer waits on the
  worker when it exits: its exit hooks kill the worker (`SIGKILL`) and return at
  once, whatever state the worker is in. Before, Malt's exit hook asked the worker
  to exit and waited for it, up to 50 s, so a stuck worker held the exit 30 s and
  more, and on Julia 1.10 a `SIGTERM` could leave the process spinning at full CPU
  forever instead of exiting. A deployed app restarted by `SIGTERM` exits within
  seconds now. The worker no longer runs its own exit hooks when the process
  exits. A process that ends without running its exit hooks (a crash, `SIGKILL`)
  leaves the worker to exit by itself once the connection closes, as before.

## 0.5.16

- `DynamicObjects.canonical_hash`, and with it every `__hash__`, cache directory,
  `@versioned` tag and hashed `@cached` file name, is now the same on every Julia
  version from 1.10 on. On Julia 1.10 every digest is the one earlier versions
  computed; Julia 1.11 and later now compute those same digests, where before
  every digest changed with the Julia minor version (a key computed on a 1.10
  host and in a 1.12 CI job never agreed). This holds for strings, numbers,
  symbols, chars, `nothing`, `missing`, arrays, ranges, tuples, named tuples,
  pairs, Dicts, Sets, types, structs defined in packages, `@dynamicstruct`
  objects and DataFrames, and containers of these. Anonymous functions and
  closures are excluded, and so is a Dict or Set inside a value hashed as
  serialized (an arbitrary struct, an array wrapper), whose iteration order
  changed in Julia 1.13. Digests computed on Julia 1.11 or later move once, to
  the 1.10 values. `file_version(path; by = :hash)` follows the same rule.

## 0.5.15

- A computation sent to the job queue's worker process
  (`configure_queue!(; workers=1)`) that has to wait before the worker can run
  it now shows the wait on its progress node, as phases of their own, ahead of
  the worker's phases and kept once done: "Starting the worker process" while
  the worker starts (the first computation, the first after the worker exited
  or was restarted, or one arriving while `worker_start=:now` still starts
  it), then "Loading packages: …", naming the packages the worker loads for it.
  Before, the node showed nothing during these waits.
- `DynamicObjects.progress_notes` gains `starting_worker` and
  `loading_packages` (`{packages}`), in English and German, so a page writes
  these phases in its own language and an app can reword them.
- The worker is no longer asked to load a package it already loaded as a
  dependency of another; such a package shows no phase.

## 0.5.14

- `property_signature` and `property_descriptor` now read an argument's or
  result's type the same while a package image is written as at run time. A
  `@compile_workload`, or an `__init__` run while another package precompiles,
  that reflected a type from a package it depends on read every annotation as
  `nothing`, because Julia refuses `Core.eval` into that package's module then.
  HTMXObjects' `reflect` and route warm-up read those types.
- New `DynamicObjects.resolve_annotation(mod, ex)`, not exported: the value an
  annotation expression names in `mod`, found by looking names up and applying
  them (names, `Mod.T`, `T{…}` with `<:`/`>:` parameters, `where` clauses,
  calls, tuples, macro calls such as `@NamedTuple{…}`) rather than by
  evaluating into `mod`. Other syntax is still evaluated; while an image is
  written into another module that raises an `ArgumentError` saying to name the
  annotation (`const T = …`, then `x::T`), and `property_signature` reads such
  an annotation as `nothing` with a warning. State
  `DynamicObjects = "0.5.14"` to rely on either.

## 0.5.13

- A worker computation's failure now reads in the requesting process as it does
  in one process. `unwrap_error(err)` returns the worker's exception itself, of
  its type and with its fields, wherever in the computation it was thrown, so a
  layer that recognises its own exception types needs no change for
  `configure_queue!(; workers=1)`. No registration is involved; state
  `DynamicObjects = "0.5.13"` to rely on it.
- **Breaking:** `unwrap_error(err)` no longer returns
  `DynamicObjects.RemoteComputationError` for such a failure. That error stays the
  property's cause in `err.cause`, gains an `exception` field, and still prints the
  worker's printout and backtrace in `showerror(err)`. Code that recognised a worker
  failure by the `unwrap_error` result reads the `cause` chain instead.
- An exception that cannot cross stays a `RemoteComputationError`, and its printout
  says why: it serializes to more than 1 MiB, holds a DynamicObjects object or
  something else that cannot be serialized, or has a type from a package the
  requesting process has not loaded.
- A worker's printout is now written with `:limit`, so a large array an exception
  holds prints its ends and not every element.

## 0.5.12

- A `__hash__` or `__hash_fields__` passed to the constructor now names the
  object's cache directory on every type, which makes it the supported way to
  read an entry stored under an earlier key:
  `T(args...; __hash__ = DynamicObjects.canonical_hash((T, earlier_fields)))`.
  `@is_cached`, reads, `invalidate!`, `clear_cache!` and `clear_disk_caches!`
  act on that directory, and a worker computation publishes there too. Types
  that declare `__hash_fields__` or `__hash__`, and types that are not
  `@versioned`, already behaved this way; tests now pin it.
- Fixed: a `@versioned` type that declares neither ignored both keywords for
  its directory, while `o.__hash__` read the keyword back. Such an object looked
  under the current identity, served or stored its value there, and its
  `clear_cache!` deleted the current entry. `remake(o; __hash__ = key)` did the
  same. An object that passes one of these keywords moves to the directory it
  names; no other object's key moves.
- `o.__identity_hash__` now equals the keyword on every type, as the directory
  does. Before, a non-`@versioned` type reported the hash of its fields.
- Consumers that pass either keyword to a `@versioned` type with no declared
  identity must set `DynamicObjects = "0.5.12"` as their compatibility floor.

## 0.5.11

- A computation whose worker process exits while the computation is being
  sent to it, before the worker has received it, now runs on a fresh worker,
  as the send intended. Its log records (with `worker=<pid>`), requester
  messages, progress and value reach its requester as usual. Before, the
  requester got `ComputeAbandoned` (`the worker process … exited while
  computing it`) while the fresh worker still computed it for nobody: its
  records, messages and value were dropped, and a retry of the same key
  joined that computation in the worker and got the value without any of the
  body's log records. A worker that exits after a computation reached it
  still fails that computation with `ComputeAbandoned`.
- Consumers that rely on a computation's log records or messages after a
  worker restart must set `DynamicObjects = "0.5.11"` as their compatibility
  floor.

## 0.5.10

- A worker process keeps each root by what it was built from, not by its
  `__hash__` alone. Roots that share `__hash__` but differ in a construction
  input identity leaves out get separate worker roots, and each computes with
  its own inputs, as it would in-process. Such inputs include request context
  (`__prefix__`, a page parameter), `__cache_base__`, `__strict__`, `@state`
  and `@versioned` overrides, and a fixed field that a declared
  `__hash_fields__`/`__hash__` omits. Before, a second fresh request root
  computed with the first one's context. A second root with another
  `__cache_base__` failed with `the two processes do not agree on the cache
  location`. A root built from its identity alone is kept as before, and a
  content-equal root still finds its warm memo.
- The worker keeps at most 64 request-context objects (roots built with such
  inputs, and `remount` views), the most recently used, plus every one a
  computation in flight resolves through. An evicted one is built again by the
  next computation that names it. Before, it kept one object per distinct
  context for its whole life. Roots built from their identity alone are never
  evicted.
- Consumers that send fresh request roots to a worker must set
  `DynamicObjects = "0.5.10"` as their compatibility floor.

## 0.5.9

- `DynamicObjects.canonical_hash` now sorts built-in `Dict` entries and `Set`
  elements deterministically. Equal contents with different insertion histories
  or serialization layouts give the same object identity, so a worker publishes
  a Dict-bearing object's cached result at the path its requester reads.
- Identity replacement now descends through `Pair` and dense `Array` as well as
  tuples, named tuples, dictionaries and sets. Nested dynamic objects hash by
  `__hash__`, and DataFrames by their names and columns, without memoized state.
  Concrete container types and scalar type distinctions remain significant;
  other array wrappers and arbitrary structs retain their serialized form.
- **Breaking:** affected identities miss their old disk entries once. Old
  files remain; no cache deletion or migration occurs. Plain scalar and numeric
  array identities keep their bytes. Consumers relying on deterministic
  Dict-bearing worker identities must set `DynamicObjects = "0.5.9"` as their
  compatibility floor. This does not promise stability across Julia versions
  or order-independent hashing of cyclic container graphs.

## 0.5.8

- `DynamicObjects.carry_to_worker!(owner::Module, name::Symbol; wire=identity,
  unwire=identity)` carries a package's named `ScopedValue` into memoized and
  fresh worker computations. Register in the owning package's `__init__`;
  nested modules are supported. The caller's value, including its default,
  travels as serializable data, and the worker binds its own variable while
  reconstructing the object and computing. Converters stay in their owning
  process. Missing registrations and conversion errors fail the computation.
- Worker context remains isolated across concurrent requests and restarts.
  In-process scope inheritance and first-caller memoization are unchanged;
  this does not add scope values to cache keys. A layer using the registration
  API must declare `DynamicObjects = "0.5.8"` as its compatibility floor.

## 0.5.7

- `@queued` computations can run in a separate Julia worker process:
  `DynamicObjects.configure_queue!(; workers=1)`. Every memoized or fresh
  computation of a `@queued` property that the job queue admits then runs in one
  long-lived worker instead of on a `:default` task of this process, so a
  compile, a GC pause or a deadlock in heavy work no longer stalls the process
  serving pages. `workers=0`, the default, keeps everything here as before.
  Slots, FIFO order and the "queued · #k" note are unchanged.
- What travels is an address: the root object's type, fixed fields and
  construction inputs, the memoized steps to an inline child, and a `remount`
  view's context. The worker builds the same object, keeps it by `__hash__` so
  its memo stays warm, and computes through its own memoized path. A `@cached`
  or `@mmap` value comes back through its disk entry, which this process loads;
  any other value is serialized. A returned DO object travels by address and
  resolves to the requester's existing object. The root object's type must be defined in a
  package (the worker loads it); a type defined in `Main` is refused with an
  `ArgumentError`. A body that reads `__req__` stays in this process, with one
  warning per property.
- The value lands in this process's cache as a local computation's does: the
  in-flight fence holds (an invalidation during the worker's computation
  publishes nothing, here or there), `property_settled` runs once, same-key
  callers share one worker computation. `clear_cache!`, `invalidate!`,
  `clear_mem_caches!` and `sync!` are forwarded to the worker's objects.
- A worker's exception arrives as a `PropertyComputationError` caused by the new
  `DynamicObjects.RemoteComputationError`. A worker that exits fails what it
  ran with `ComputeAbandoned`, whose new `started` field is then `true`; the next
  computation starts a fresh worker.
- Log records of a worker computation go to the requester's logger, tagged
  `worker=<pid>`. A computation can send its requester messages:
  `DynamicObjects.send_to_requester(tag, payload)`, handled by
  `DynamicObjects.on_requester_message!(f, tag)` in the requester's scope (in one
  process, at once). The worker's progress tree is rebuilt live under the
  requester's node with the worker's final timestamps, and a Stop on it reaches the worker. Requires Treebars
  0.1.6 or later.
- `DynamicObjects.worker_status()` and `DynamicObjects.restart_worker!()` give a
  watchdog the worker's pid, start time, last message and computations in
  flight, and a way to replace it. `configure_queue!` takes `worker_start`
  (`:lazy`, or `:now` to start the worker at boot) and `worker_exeflags`
  (replacing the default `--threads=<this process's>,1`).
- `DynamicObjects.run!(produce, d)` publishes a value an executor produced
  elsewhere through the cache's guarded path, as `run!(d)` publishes its own.
- `queue_settings()` also reports `workers`, so a comparison against the whole
  named tuple needs the new field.
- New dependency: Malt.jl.

## 0.5.6

- A property that reads a member of an inline `@struct` child is shared across
  `remount` views unless that member reaches rebound context. It was recomputed
  for every view, and so was everything derived from it, so a retained request
  root paid for that work on every request. With `model = make(pins.ap3)`,
  `fit = model.fit()` and `evaluation = score(fit)`, all three now compute once.
  It stays per view, with each view's value, when the member reads context
  directly, through a forwarded parent name or `__parent__`, or through a nested
  child, or through a keyword default of the child's call; when the body holds
  the child itself (`f(pins)`); and when the member is opaque. `sync!` and
  `clear_cache!` reach these properties as before.
- Such a property now follows the contract of every shared property. One that
  also depends on something no input records, such as the clock or a file read
  through a plain path, used to be recomputed per request by accident and now
  keeps its first value: declare it `@fresh`, or read the file through a
  `TrackedFile`. As a shared property, a `@cached` or `@mmap` one now uses its
  disk entry through a view.
- `remount` decides its routing once per type and set of rebound names, instead
  of on every call. On a struct of 300 properties it takes 125 µs, down from
  579 µs.

## 0.5.5

- One disk entry per memo entry. Calls whose arguments are `isequal` share a
  memory entry, and they now share a `@cached`/`@mmap` entry too, for positional
  and keyword arguments and for an indexed inline child's directory and
  `__hash__`. `f(-50)` and `f(-50.0)` used to name two files, so a restart
  recomputed whichever spelling had not computed first. This covers numbers of
  any type, a `SubString` and its `String`, ranges, views and arrays of any
  numeric element type, tuples, named tuples, pairs, and `Dict`s and `Set`s
  whatever their insertion history.
- Fixed: a non-dyadic `Float32` shared a file with the `Float64` that prints the
  same, so `f(0.1)` could return the value stored by `f(0.1f0)`. An existing file
  cannot tell which of the two wrote it. If a property was called with both
  types, bump its `v"N"`.
- Fixed: an argument printing a `/` (`1//3`, `Symbol("a/b")`) wrote a nested file
  that `clear_disk_caches!` never removed. It is now a flat entry, `f_1over3.sjl`.
- A later spelling gets the result the first spelling computed, across a restart
  as within a process. A property whose result depends on an argument's type
  rather than its value, or that has same-name methods split by numeric type
  (`f(x::Int)` and `f(x::Float64)`), already behaved this way in memory.
- These stay separate entries, which costs a recompute and never serves a wrong
  value: `Bool` against numbers, a range longer than 2^24 against its array, array
  wrappers such as sparse arrays against their dense equal, an argument holding
  one array twice against one holding two equal arrays, and types with their own
  cross-type `isequal` (`Day(1)` and `Hour(24)`).
- **Breaking:** these disk keys move once. The next access recomputes the entry,
  and the old file stays as an orphan no process reads until
  `clear_disk_caches!`, `clear_cache!` or your own cleanup removes it: an
  integer-valued float (`mwc_24.0.sjl` becomes `mwc_24.sjl`), an array whose
  elements are all integer-valued floats, a tuple holding an integer-valued float
  (`(0.5, 1.0)`), a non-dyadic `Float32`, a rational, a range, view or bit array,
  a `SubString`, a complex number with integer-valued float parts, an array of any
  other numeric or abstract element type, every `Dict` or `Set` argument, and the
  `__hash__` of an indexed inline child whose index has one of these spellings.
  Keys of `Int`, `Bool`, `Symbol`, `String`, non-integer floats, `Vector{Int}`,
  float vectors holding a non-integer, `@dynamicstruct` objects and `DataFrame`s
  do not move.

## 0.5.4

- DynamicObjects states its Treebars floor where Pkg sees it:
  `[compat] Treebars = "0.1.1"`. Treebars 0.1.1 (`14068fa`) is the first
  Treebars version number that carries everything DynamicObjects uses, the
  last of it being `treebar_notes` (Treebars `753f826`, needed since 0.5.2).
  An environment that pins an older Treebars is now refused when it resolves,
  with `Unsatisfiable requirements detected for package Treebars`, instead of
  resolving and then failing to load. That includes the commits from `753f826`
  up to `14068fa`: they carry `treebar_notes` but still say 0.1.0.
  **Breaking:** an environment pinning one of those commits moves its Treebars
  pin to `14068fa` (0.1.1) or later when it moves to DynamicObjects 0.5.4.
  The load-time check stays, for an environment that loads DynamicObjects
  without resolving it. Its message now names Treebars 0.1.1.

## 0.5.3

- Quoted code in a property body stays as written. A name inside `:(…)` or
  `quote … end` that equals a sibling property is no longer rewritten to
  `__self__.name`, and it no longer counts as a dependency of the property:
  `fragment = :(1 + source)` returns `:(1 + source)`, and `@fetch!`,
  `@dynamic_progress`, `@memo!` and `@fresh` leave calls inside a quote alone.
  An assignment in a quote (`:(source = 1)`) is no longer refused as shadowing
  a property. What the quote interpolates when it is built is ordinary body
  code: `$source` reads the sibling, and the read nests under the body's
  progress node. A nested quote takes one more `$`, as in Julia.
  **Breaking:** a body that relied on the old rewrite gets a bare symbol
  instead of `__self__.name`; interpolate the value with `$name`.

## 0.5.2

- The notes DynamicObjects writes into Treebars progress nodes follow the
  language of the page that renders them: `from disk: 26.9 MB` while a
  `@cached` value loads, `queued · #k` while a computation waits in the job
  queue, and `(cached)` on an in-memory hit. A page declaring
  `__lang__ = "de"` shows `aus dem Zwischenspeicher (26,9 MB)`,
  `wartet · Nr. 2` and `(zwischengespeichert)`; English renders the old
  strings. DO's words are the table `DynamicObjects.progress_notes`, which an
  app rewords through Treebars' `treebar_texts` (`9cc0d8a`).
- An in-memory hit's `(cached)` is now the node's note instead of a suffix on
  its label, so it replaces an earlier `from disk: …` note: a node loaded from
  disk and later hit reads `X — (cached)`, no longer
  `X (cached) — from disk: 26.9 MB` (`9cc0d8a`).
- Loading DynamicObjects needs Treebars `753f826` or later (`treebar_notes`)
  and says so if it is older. Treebars is still at 0.1.0, so `[compat]`
  cannot state this floor (`9cc0d8a`).

## 0.5.1

The first version since 0.5.0 that names an API line. It carries everything on
`pre-inference` from 0.5.0 (`3840678`) up to this release, so a
"DynamicObjects ≥ `<commit>`" floor stated for any earlier commit is met by
0.5.1. Among it:

- Deferred and `@queued` work runs in its requester's `ScopedValue` scope, so
  a layer's request context (HTMXObjects' reader and page language) reaches a
  computation that another job's slot release admits or an executor's worker
  runs. Only the job queue's slot stays the running task's own. New
  dependency: ScopedValues 1.6 (`ffb9d70`).
- Deferred and queued work logs to its requester's logger (`ba25e73`).
- `@queued` marks an indexed property whose computations run through the
  process-wide job queue; `DynamicObjects.configure_queue!(; max_running)`
  bounds how many run at once and `DynamicObjects.queue_settings()` reports
  it (`64aba0c`).
- `DynamicObjects.property_executor(o, Val(name))` declares where an indexed
  property's computations run, and `DynamicObjects.await_deferred` is the hook
  a blocking caller waits through (`5db38c6`); a `Deferred` selector hands
  background computations to an executor (`463b82a`).
- `invalidate!(ip, args...; kwargs...)` drops one indexed entry (`a2576d3`).
- `BackgroundCache`: a standalone stale-while-revalidate cache, with batched
  refresh through `build_many` and an `on_settle` callback after each store
  (`331aefd`, `700816f`, `ef11fe2`).
- `TrackedFile`, `TrackedDirectory`, `sync!`, `on_change!`, `notify_change!`,
  `object_version` and `dependents`: tracked file values, and `sync!` drops
  what read a changed input (`9a37cf4`).
- `@clear_cache! obj.prop` and `DynamicObjects.clear_cache!(obj, :name)` drop
  the property's dependents too (`7dacad2`).
- `@state` declares per-instance state that clears keep (`cd2c284`).
- `DynamicObjects.property_settled` reports each value a memoized property
  stores (`d92f2d2`).
- An invalidated in-flight computation publishes nothing, and its waiters
  wake and re-resolve (`515f6ec`, `bddc145`).
- `DynamicObjects.canonical_hash(x)` is the public digest for a custom
  `__hash__` (`24a7d68`).
- `mem_cache_entries(root)` and `prune_mem_caches!(keep, root)` walk and prune
  the in-memory caches (`c228a2c`).
- `with_compute_trace`, `ComputeTrace` and `compute_trace_rows`: an opt-in
  record of what a computation read, computed, waited on and invalidated
  (`8a3b3f7`).
- Property reads written in any body nest in its Treebars progress node, and
  unmarked bodies run inline phases (`ed0f8bc`, `704256e`); a `@progress`
  label may read properties (`7613902`, needs Treebars `3282255`).
- Progress labels take a docstring's summary section (`bfde319`).
- Composite mmap streams accept bounded read-only blocks (`b20ab45`).
- Cache identity changed, so the affected entries are computed once more and
  the old directories stay on disk until deleted:
  - DynamicObjects arguments in disk-cache keys are keyed by their `__hash__`
    (`f0b896f`);
  - the default identity covers the construction inputs an object reads
    (`6818ea9`);
  - a `@versioned` type's identity follows its declared `__hash__` or
    `__hash_fields__` (`5829ce4`).
- Automatic storage never changes a value's type, and memory-maps only large
  values (`9aafcd6`).

## 0.5.0

Every commit from `3840678` until 0.5.1. The number names no API line, so a
dependant cannot use it as a floor for API added after `3840678`.
