# Stash.jl

[![CI](https://github.com/binado/Stash.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/binado/Stash.jl/actions/workflows/CI.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

Stash saves the results of Julia functions to disk so you can reuse them after
restarting Julia or rerunning a notebook.

```julia
using Stash

@stash sum_squares(x) = sum(abs2, x)

sum_squares([1, 2, 3])  # computes 14 and saves it
sum_squares([1, 2, 3])  # reads 14 from disk
```

By default, Stash stores results in `.stash/<Module>.<name>` under the current
working directory. Use the same working directory to reuse results in another session,
or give `@stash` an absolute `directory`. Use a directory you trust, since Stash
loads Julia objects from it.

## Install

Stash requires Julia 1.12 or later. To install it from GitHub, run

```julia
import Pkg
Pkg.add(url="https://github.com/binado/Stash.jl")
```

## Read a saved result

Use `@from_cache` or `Stash.load` when a notebook should consume results from
an earlier run:

```julia
@from_cache sum_squares([1, 2, 3])
Stash.load(sum_squares, [1, 2, 3])
```

Both throw `Stash.CacheMissError` if the entry is missing. A saved `nothing`
is a successful read. With a normal call, Stash computes on a miss or when an
intact entry cannot be restored as the inferred return type. Damaged entries
raise an error.

## Manage saved results

```julia
x = [1, 2, 3]

Stash.exists(sum_squares, x)       # check whether an entry is present
Stash.cachepath(sum_squares, x)    # get the path to the entry's metadata
Stash.refresh(sum_squares, x)      # recompute and replace after success
Stash.invalidate!(sum_squares, x)  # remove this entry
Stash.cache_info(sum_squares)      # report entry count and size
Stash.clear!(sum_squares)          # remove all entries for the current version
```

The default version is `"1"`. Give the function a new version when you change
its implementation, dependencies, external inputs, key projections or result
types. For example, annotate its definition with `@stash version="2"` to start
using a fresh set of entries.

## When to use Stash

Use Stash for expensive computations that give the same answer for the same
input values. For example, a simulation can take a seed and build its own
random number generator. Passing a different seed gives you a separate entry.

Stash treats a vector and its copy as the same input. That's fine for
`sum_squares`, but it matters if your function checks object identity.

```julia
x = [1, 2, 3]
x == copy(x)   # true, the contents match
x === copy(x)  # false, these are two different vectors
```

Leave functions that depend on identity or shared storage uncached. A result
loaded from disk may also be a fresh copy. If a function writes a report or
mutates an input, remember that a cache hit skips that work too.

Use string-keyed dictionaries only when their iteration order cannot affect the
result. Stash sorts their keys before hashing. It also treats all NaNs of a given
type alike, so the result must be independent of NaN signs and payloads. Custom
argument types need an explicit `Stash.cachekey` projection.

See the [documentation](https://binado.github.io/Stash.jl/dev/) for supported
types, custom key projections, configuration, and the full API.

## License

MIT. See [LICENSE](LICENSE).
