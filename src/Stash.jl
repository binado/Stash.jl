"""
    Stash

Persistent disk memoization for deterministic Julia functions.

The package is under construction; see the design issue on GitHub for the
planned API (`@stash`, `refresh`, `cachepath`, `invalidate!`, `cache_info`,
`clear!`) and storage contract.
"""
module Stash

using ExprTools
using SHA

export @stash, refresh, exists, cachepath, invalidate!, cache_info, clear!

include("errors.jl")
include("entries.jl")
include("digest.jl")
include("storage.jl")
include("macro.jl")
include("atomic.jl")

end
