# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Package scaffold.
- `load(f, args...; kwargs...)` reads a cached result without computing it and
  throws `Stash.CacheMissError` if the entry is absent.
- `@from_cache f(x)` is shorthand for `load(f, x)`.

### Changed

- Require Julia 1.12. On 1.11, `Base.Filesystem.rename` falls back to copy and
  remove, which is not atomic. Entries are now published with the public
  `Base.Filesystem.rename` instead of a direct `jl_fs_rename` ccall.
- Store each entry in a digest directory with a result-only JLD2 payload and
  a checksummed `metadata.json` sidecar. `cachepath` returns the sidecar
  path.
- Cache keys use a self-delimiting encoding (`Stash.key.v2`) instead of
  length-framed composites. Every key changes: existing entries are no longer
  found, so each call recomputes once, and old entry directories stay on disk
  until the cache is cleared.

### Fixed

- Stop comparing the stored `result_type` string with `typeof(result)` on restore.
  It differed between Pluto and scripts for the same type, and JLD2 already
  rejects types it cannot rebuild.
- A `@stash` call recomputes and replaces an intact entry whose result cannot be
  restored (unrebuildable type or failed return-type check) instead of raising;
  `load` and `@from_cache` still throw `Stash.StorageFormatError`.
- Preserve Julia dispatch for cache operations, including calls with defaults
  and keywords and methods defined in precompiled packages.
- Keep a failed restoration from triggering recomputation when a hook opens a
  missing file. Check the presence and types of diagnostic version strings.
- Distinguish element types in mixed numeric vectors and length-frame composite
  keys. Calls with complex numbers, collections or custom projections will
  compute new entries on first use. Existing files remain on disk.
