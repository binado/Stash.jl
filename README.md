# Stash.jl

[![CI](https://github.com/binado/Stash.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/binado/Stash.jl/actions/workflows/CI.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

Persistent disk memoization for deterministic Julia functions.

> [!WARNING]
> Stash.jl is under construction. The API below is the planned design and is
> not implemented yet.

## Usage

```julia
using Stash

@stash version="2" ignore=(:workers,) function simulate(x; seed=42, workers=4)
    # expensive, deterministic computation
end

simulate(x)                # load from disk, or compute and store
refresh(simulate, x)       # always recompute and replace this entry
cachepath(simulate, x)     # path of the entry, without touching the disk
invalidate!(simulate, x)   # delete this entry
cache_info(simulate)       # entry count and size for the current version
clear!(simulate)           # delete all entries for the current version
```

Entries are stored as single JLD2 files under
`<directory>/<module>.<function>/<version>/<sha256>.jld2`. You own invalidation:
bump `version` whenever the code, its dependencies, or the definitions of
stored result types change.

## License

MIT. See [LICENSE](LICENSE).
