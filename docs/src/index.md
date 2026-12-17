# Stash.jl

Stash persistently memoizes deterministic Julia functions on disk, so restarting
a session or rerunning a notebook loads results instead of recomputing them.

See the [API reference](api/reference.md) for full docstrings.

## Quick start (inline form)

For a single cached method, configure `@stash` inline:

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
simulate(x)                             # compute and publish on a miss
simulate(x; workers = 8, seed = 42)     # hit: same entry (`:workers` is ignored)
Stash.load(simulate, x; seed = 42)      # read the cached result or throw Stash.CacheMissError
@from_cache simulate(x; seed = 42)      # same read using ordinary call syntax
Stash.refresh(simulate, x)              # recompute and atomically replace on success
Stash.exists(simulate, x)               # Bool, presence only (does not read contents)
Stash.cachepath(simulate, x)            # metadata.json path without touching disk
Stash.invalidate!(simulate, x)          # Bool, true if removed
Stash.cache_info(simulate)              # Stash.CacheInfo(entries, size_bytes)
Stash.clear!(simulate)                  # remove all entries for the current version
```

## Read a result without computing it

Prefix a call with `@from_cache` to require an existing result. For example,
`result = @from_cache simulate(x; seed = 42)` leaves the call itself unchanged.

Use `Stash.load(simulate, x; seed = 42)` in a notebook that consumes results from
another session. Both sessions must use the same cache directory, version,
method signature and retained arguments. In Pluto, choose an explicit, absolute
directory shared by both notebooks.

Like a normal call, `Stash.load` evaluates argument defaults and validates the stored
result. It never runs the cached body or writes a new entry. A missing entry
raises `Stash.CacheMissError`. A cached `nothing` is a successful read.
Corruption and restoration errors propagate, so catch only `Stash.CacheMissError`
when handling an absent result.

## Multiple cached methods (declaration form)

To cache multiple methods on the same generic function, declare the shared
options (`directory`, `version`) once before defining the methods:

```julia
using Stash

@stash directory="results/analysis.fit" version="2" function fit end

@stash ignore=(:verbose,) fit(x::Vector; verbose = false) = sum(x)
@stash fit(x::Matrix) = sum(x; dims = 1)
fit(x::Number) = x                      # ordinary uncached method

Stash.cache_info(fit)                   # counts both cached methods in version "2"
Stash.clear!(fit)                       # clears both cached methods in version "2"
```

Uncached overloads dispatch normally without caching, and calling a cache
operation (`Stash.load`, `Stash.refresh`, `Stash.exists`, `Stash.cachepath`, `Stash.invalidate!`) on an uncached
method raises `ArgumentError`.

## Configuration options

| Option | Default | Scope | Meaning |
| --- | --- | --- | --- |
| `directory` | `".stash/<Module>.<name>"` | Generic function | Nonempty directory that identifies the computation |
| `version` | `"1"` | Generic function | Manual cache version, stored as a subdirectory of `directory` |
| `ignore` | `()` | Method | Tuple of parameter names excluded from keys |

`version` must be a nonempty string. The exact names `.` and `..` are reserved,
and it may not contain `/`, `\` or a NUL byte.

Entries live in `<directory>/<version>/<digest>/`. The directory and version
locate an entry but are not part of its digest, so moving a function to another
module does not invalidate its entries when you keep an explicit `directory` and
`version`. The default directory includes the module and function name, so
moving the function still changes it. Give each independent computation its own
directory: two computations that share a directory and version can hit each
other's entries, and `Stash.clear!` removes both.

A relative directory is resolved against the current working directory each time
you use the cache. Set an absolute directory to share entries between sessions
launched from different places.

## Use value semantics

Stash keys supported arguments by value. For example, two separately allocated
vectors with equal contents can share an entry. A cached method's result must
depend only on the values represented in the key. Object identity, sharing or
aliasing between arguments, and properties omitted from a custom key projection
must not affect the result. A return value read from disk may be a different
object and may no longer alias the current arguments.

A cache hit skips the method body. Cache only functions whose callers can do
without effects such as mutating arguments, consuming random state, writing to
disk, or printing progress. For reproducible random computations, pass a seed
as an ordinary argument and construct the random number generator inside the
cached function. Use `ignore` only for parameters that cannot change the
result, such as a worker count when the computation is independent of execution
order.

## Custom key projections (`Stash.cachekey`)

Built-in types (primitives, strings, symbols, tuples, named tuples, vectors,
`Dict{String,V}`, and dense `Array{T,N}` of supported `isbits` elements) are
hashed directly with a self-delimiting SHA-256 encoding. Stash sorts dictionary
keys before hashing, so use dictionaries only when iteration order cannot
affect the result.

Stash hashes all NaNs of the same floating-point type identically, including
those in arrays. Only cache functions whose results are independent of NaN
signs and payloads. For example, `signbit(NaN)` and `signbit(-NaN)` differ
even though the two inputs share a cache key.

Functions, random number generators, and array views are unsupported as
built-in keys. Keys include type names as shown by Julia and the defining module
path for custom key types. A change in type printing or module name can cause
cache misses across sessions.

For a user-defined struct, define `Stash.cachekey` to return a supported value.

```julia
struct Grid
    lo::Float64
    hi::Float64
    n::Int
end

Stash.cachekey(g::Grid) = (g.lo, g.hi, g.n)
```

## Storage, versioning, and safety

- **Layout** — Each entry occupies
  `<directory>/<version>/<64-hex-sha256>/`. The `metadata.json`
  sidecar identifies the current JLD2 payload and stores its checksum and the
  entry metadata. The payload contains only the `result` dataset and opens
  directly with JLD2. `Stash.cachepath` returns the path to `metadata.json`.
  `Stash.invalidate!` and `Stash.clear!` remove whole digest directories, which are reserved
  for Stash files.
- **Integrity trade-off:** The digest covers the method signature and retained
  arguments only. A matching digest can no longer detect an entry copied from
  another computation or version, so checksums catch damage but not misplaced
  entries.
- **Manual versioning:** You own invalidation. Bump `version` whenever the
  function body, its dependencies, external data, `Stash.cachekey` projections,
  or stored result types change.
- **Failure preservation** — Stash atomically replaces `metadata.json` once
  the new payload is ready. Failed refreshes and failed reads preserve existing
  good entries. Stash checks the metadata and payload before restoring the
  result. A `@stash` call recomputes and replaces an intact entry whose result
  type cannot be rebuilt or no longer matches the inferred return type.
  `Stash.load` and `@from_cache` throw for those entries.
- **Restoration:** Load the packages defining your result types before reading
  entries. If a restoration hook fails, Stash propagates the error, even when
  the hook tried to open a missing file.
- **Trusted cache roots:** Checksums detect accidental corruption and provide no
  cryptographic authentication. Always use a trusted cache root.
- **Pluto notebooks:** Pluto assigns ephemeral module names to notebook cells.
  Pass an explicit, stable `directory` (such as `directory="cache/my_notebook.sim"`)
  and keep custom result types in a stable, loaded package or module.

## Migrating from `namespace`

The `namespace` option is removed, and `directory` now names the computation.
Entries move from `<directory>/<namespace>/<version>/` to
`<directory>/<version>/`, and the digest no longer includes the namespace or
version (the key format changes from `Stash.key.v2` to `Stash.key.v3`).

```julia
# Before
@stash directory="results" namespace="simulation" version="1" function simulate(x) ... end

# After: put the old namespace at the end of the directory
@stash directory="results/simulation" version="1" function simulate(x) ... end
```

Every independent computation that used to share a root needs its own
directory. Reusing a directory and version for two computations risks incorrect
hits and shared deletion. All existing digests change, so moving the old files
does not migrate them. Expect a cold run the first time each call is made, then
delete the old entries when you no longer need them.

## Errors

All Stash-specific errors subtype `Stash.StashError`:

- `Stash.CacheMissError`: `Stash.load` found no entry. Its `path` field identifies the expected `metadata.json`.
- `Stash.ValueTypeError`: unsupported argument, `Stash.cachekey` cycle/projection,
  or forbidden top-level return value (`Function`, `Ptr`, `IO`, `Task`, `Module`).
- `Stash.StorageFormatError`: unsafe path (e.g. symlink), malformed/truncated
  file, unsupported format version, or incompatible restored type.
- `Stash.DigestMismatchError`: payload (`:checksum`), metadata
  (`:metadata_checksum`), or argument digest (`:argument_digest`) mismatch.
