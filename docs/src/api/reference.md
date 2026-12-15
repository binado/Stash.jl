# API reference

```@meta
CurrentModule = Stash
```

## Module

```@docs
Stash
```

## Macro and operations

```@docs
@stash
@from_cache
refresh
load
exists
cachepath
invalidate!
cache_info
clear!
```

## Extension hook and types

```@docs
Stash.cachekey
Stash.CacheInfo
```

## Errors

```@docs
Stash.StashError
Stash.CacheMissError
Stash.ValueTypeError
Stash.StorageFormatError
Stash.DigestMismatchError
```
