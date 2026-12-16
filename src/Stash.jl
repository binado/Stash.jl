"""
    Stash

Persistent disk memoization for deterministic Julia functions.

Exports `@stash` and `@from_cache`. Qualify cache operations with `Stash`,
for example `Stash.refresh(f, x)` or `Stash.clear!(f)`.
"""
module Stash

using ExprTools
using SHA

export @stash, @from_cache

public load, refresh, exists, cachepath, invalidate!, cache_info, clear!

public cachekey, CacheInfo, StashError, CacheMissError, ValueTypeError,
    StorageFormatError, DigestMismatchError

include("errors.jl")
include("management.jl")
include("digest.jl")
include("storage.jl")
include("entries.jl")
include("macro.jl")

end
