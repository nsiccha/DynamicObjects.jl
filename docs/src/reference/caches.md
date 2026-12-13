# Caches

## Inspection

```@docs
@cache_status
@is_cached
@cache_path
with_cache_entry
entries
cached_entries
mem_cache_entries
memo_retention_stats
DynamicObjects.memo_native_bytes
DynamicObjects.MemCacheEntry
```

## Version retention

For `@versioned` objects, an ordinary `@cached` or `@mmap` disk access retires
other versions of that identity before decoding or computing. A successful
[`with_cache_entry`](@ref) read does so after validation. Fresh objects
reading versions `A → A → B → A` compute, reuse, compute and compute again.
Existing memory entries and live mappings stay usable.

DynamicObjects moves the whole version directory aside before deleting
files. If the move fails, it records a new location for that key on disk.
Use [`@cache_path`](@ref) for the current file location. Blocked cleanup
warns and retries on a later disk access for that identity. Failure to
record retirement raises an error. Memory hits, `@cache_path` and
`@is_cached` never trigger cleanup.

To keep multiple versions, set `__hold_recent_version__ = false` on every
object sharing that identity. Opting out cannot recover a retired version.

## Invalidation

```@docs
@clear_cache!
DynamicObjects.clear_cache!
invalidate!
clear_mem_caches!
clear_disk_caches!
clear_all_caches!
prune_mem_caches!
prune_worker_mem_caches!
```

## Scoped computations

```@docs
with_compute_scope
compute_targets
```

## Persistence

```@docs
@persist
PersistentSet
LazyPersistentDict
DynamicObjects.canonical_hash
```

## Key tracking

```@docs
KeyTracker
SharedFileTracker
NoKeyTracker
key_tracker
record!
load_keys
```

## Refresh

```@docs
BackgroundCache
```
