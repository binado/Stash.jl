# Repository guidance

- Stash.jl persistently memoizes deterministic functions on disk. The design
  decisions live in the GitHub design issue. The README is an example-led
  overview that links to the docs; `docs/src/index.md` is the contract and
  must be kept in sync.
- Keep argument hashing, storage, cache entries, and macro expansion separate.
- For functions that satisfy the docs contract, calls that could return
  different results must have distinct keys. In particular, results must be
  independent of dictionary iteration order and NaN signs and payloads,
  since Stash sorts dictionary keys and canonicalizes NaNs by type. The design
  meets this with a strict, self-delimiting SHA-256 encoder that rejects unknown
  types; users extend it with `Stash.cachekey`, and structs are not hashed
  implicitly. `Base.hash` (64-bit, not stable across Julia versions) and
  `Serialization` (version-dependent bytes) do not meet it.
- These hashing choices are design decisions, not fixed rules. Propose changes,
  such as another hashing library or implicit struct hashing, in the design
  issue with their trade-offs, and update the docs, golden digests and this
  file together.
- Cached calls must infer the same return type as the uncached function.
- Readers must never see a partially written entry, and a damaged entry must be
  reported rather than hidden. The current design writes a generation-specific
  payload in the digest directory, then atomically renames staged metadata
  over `metadata.json` to publish it. A bad checksum, digest or format throws
  instead of recomputing, because silent
  recomputation would mask disk faults, races and hashing bugs. A `@stash` call
  recomputes only on a missing entry or an intact entry whose result cannot be
  restored as the inferred return type (for example after a type changed);
  `load` and `@from_cache` never compute, so they throw in both cases. Change
  this behavior through the design issue, as for hashing.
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
