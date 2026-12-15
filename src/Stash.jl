"""
    Stash

Persistent disk memoization for deterministic Julia functions.

Exports `@stash`, `@from_cache`, `load`, `refresh`, `exists`, `cachepath`, `invalidate!`,
`cache_info`, and `clear!`. Extension hooks and diagnostic types
(`Stash.cachekey`, `Stash.CacheInfo`, `Stash.StashError`, `Stash.CacheMissError`,
`Stash.ValueTypeError`, `Stash.StorageFormatError`, and
`Stash.DigestMismatchError`) are qualified under `Stash`.
"""
module Stash

using ExprTools
using SHA

export @stash, @from_cache, load, refresh, exists, cachepath, invalidate!, cache_info, clear!

include("errors.jl")
include("entries.jl")
include("digest.jl")
include("storage.jl")
include("macro.jl")
include("atomic.jl")

end
