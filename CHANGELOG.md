# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-16

### Added

- Persistent disk memoization for deterministic Julia functions with `@stash`,
  configurable cache versions, and custom key projections via `Stash.cachekey`.
- Read saved results with `@from_cache` or `Stash.load`, and inspect, refresh,
  or remove entries with the cache management API.
- Atomically published JLD2 results with checksum validation.
- Support for Julia 1.12 and later.
