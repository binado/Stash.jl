# Repository guidance

- Stash.jl persistently memoizes deterministic functions on disk. The design
  decisions live in the GitHub design issue; keep the README contract in sync.
- Keep argument hashing, storage, cache entries, and macro expansion separate.
- Hash arguments with the strict, self-delimiting SHA-256 encoder only. Never use
  `Base.hash` or `Serialization` for cache keys.
- Users extend hashing by adding `Stash.cachekey` methods, never by touching the
  hasher. Do not hash structs implicitly.
- Cached calls must infer the same return type as the uncached function.
- Publish entries atomically (temporary file in the version directory, then
  rename). Never silently recompute on corrupt entries (bad checksum, digest or format).
  A `@stash` call recomputes only on a missing entry or an intact entry whose
  result cannot be restored as the inferred return type; `load` and
  `@from_cache` stay strict and throw.
- Use Julia-style docstrings on public APIs, Runic formatting, and Conventional Commits.
- Run `Pkg.test()` for changes and add a regression test with every fix.
- Use a non-main branch and open a focused pull request when a remote is configured.

## Releasing

- Bump `version` in `Project.toml` and finalize `CHANGELOG.md` in a pull request.
  For `0.x`, breaking changes and new features bump the minor version; fixes bump the patch.
- After the bump merges to `main`, trigger Registrator with a commit comment on the
  merge commit: `@JuliaRegistrator register`. Pull request comments do not trigger it.
- For a breaking release, add `Release notes:` with a `## Breaking changes` section
  explaining the break and the upgrade path, and link the changelog. AutoMerge rejects
  breaking registrations without release notes. To fix a failed registration, retrigger
  Registrator on the same commit with notes; do not change the version.
- Do not tag manually. TagBot (`.github/workflows/TagBot.yml`) creates the git tag and
  GitHub release after the registry pull request merges. It needs the repo workflow
  permissions set to read and write.
