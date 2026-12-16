# Stash.jl

[![CI](https://github.com/binado/Stash.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/binado/Stash.jl/actions/workflows/CI.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

Persistent disk memoization for deterministic Julia functions.

## Usage

### Single cached method (inline form)

```julia
using Stash

@stash directory="results" version="2" ignore=(:workers,) function simulate(
    x;
    seed = 42,
    workers = 4,
)
    return (samples = x .* seed, total = sum(x))
end

x = [1.0, 2.0]
simulate(x)                         # load from disk, or compute and store
simulate(x; workers = 8, seed = 42) # hit: same entry (`:workers` is ignored)
load(simulate, x; seed = 42)        # read the cached result or throw Stash.CacheMissError
@from_cache simulate(x; seed = 42)   # same read using ordinary call syntax
refresh(simulate, x)                # recompute and atomically replace on success
exists(simulate, x)                 # Bool, presence only
cachepath(simulate, x)              # metadata.json path without touching disk
invalidate!(simulate, x)            # delete this entry; returns Bool
cache_info(simulate)                # Stash.CacheInfo(entries, size_bytes)
clear!(simulate)                    # delete all entries for the current version
```

Use `load` when a notebook should only consume previously computed results.
It validates the entry and returns its value, including a cached `nothing`.
If the entry is missing, it throws `Stash.CacheMissError` without running the
function body or writing to the cache. If another package also exports
`load`, use `Stash.load(simulate, x)`.

### Multiple cached methods (declaration form)

Declare shared generic-function options once before defining cached methods:

```julia
using Stash

@stash directory="results" namespace="analysis.fit" version="2" function fit end

@stash ignore=(:verbose,) fit(x::Vector; verbose = false) = sum(x)
@stash fit(x::Matrix) = sum(x; dims = 1)
fit(x::Number) = x                  # ordinary uncached method

cache_info(fit)                     # both cached methods in version "2"
clear!(fit)                         # same scope
```

### Custom key types (`Stash.cachekey`)

User-defined structs are not hashed implicitly. Define `Stash.cachekey` to
project them onto supported built-in values:

```julia
struct Grid
    lo::Float64
    hi::Float64
    n::Int
end

Stash.cachekey(g::Grid) = (g.lo, g.hi, g.n)
```

### Options and contract

- **`directory`** (default `".stash"`): root directory for cache entries.
- **`namespace`** (default `"<Module>.<name>"`): subdirectory for the function.
  In Pluto notebooks, pass an explicit stable `namespace` per function and keep
  result types in a stable, loaded module.
- **`version`** (default `"1"`): manual cache version. Bump `version` whenever
  the code, dependencies, external data, `Stash.cachekey` projections, or stored
  result types change.
- **`ignore`** (default `()`): per-method tuple of parameter names excluded from
  the cache key. Ignore a parameter only if it cannot affect the result.

A relative `directory` is resolved against `pwd()` at each operation, so calling
`cd` mid-session moves the cache; use an absolute path to pin it.

Cache keys include type names as printed by Julia (`show`) and, for
`Stash.cachekey` types, their module paths. A Julia upgrade that changes type
printing, or a different defining module (for example a Pluto workspace), yields
new keys and recomputation: this causes cache misses, never wrong results. Set an
explicit stable `namespace` and bump `version` as needed.

Stash hashes all NaNs of the same floating-point type identically, including
those in arrays. Only cache functions whose results are independent of NaN
signs and payloads.

Stash sorts `Dict{String,V}` keys before hashing. Only use these dictionaries
when the result is independent of iteration order. Functions, random number
generators and array views are unsupported as cache keys.

Each entry lives in `<directory>/<namespace>/<version>/<sha256>/`. Its
`metadata.json` sidecar records the format, argument digest, result type,
diagnostic versions, payload filename, and SHA-256 checksums. The referenced
JLD2 file contains a single `result` dataset and can be opened directly with
JLD2. Stash publishes the entry by atomically replacing `metadata.json` after
the payload is complete. `invalidate!` and `clear!` remove the entire digest
directory, which is reserved for Stash files.

A failed `refresh` preserves any existing good entry. A corrupted entry raises
`Stash.StorageFormatError` or `Stash.DigestMismatchError`.
An intact entry whose type cannot be rebuilt (for example, the defining module
is not loaded) or no longer matches the inferred return type is recomputed and
replaced by a `@stash` call, while `load` and `@from_cache` throw
`Stash.StorageFormatError`. Checksums detect
accidental corruption only; always use a trusted cache root.

Only a missing or unrestorable entry triggers automatic computation. Errors raised by
restoration hooks propagate to the caller, including missing-file errors.

## License

MIT. See [LICENSE](LICENSE).
