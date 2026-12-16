"""
    CacheInfo

Summary of cached entries in the current version directory of a `@stash`
function.

Fields:
- `entries::Int`: number of entries with a regular `metadata.json` file.
- `size_bytes::Int64`: total size in bytes of their metadata and payload files.
"""
struct CacheInfo
    entries::Int
    size_bytes::Int64
end

struct CacheConfig
    directory::String
    namespace::String
    version::String
end

function validate_directory(directory)
    (directory isa AbstractString && !isempty(directory)) ||
        throw(ArgumentError("directory must be a nonempty string"))
    occursin('\0', directory) && throw(ArgumentError("directory must not contain NUL bytes"))
    return String(directory)
end

function validate_path_component(value, name::AbstractString)
    (value isa AbstractString && !isempty(value)) ||
        throw(ArgumentError("$name must be a nonempty string"))
    (value == "." || value == "..") &&
        throw(ArgumentError("$name must not be \".\" or \"..\""))
    occursin('\0', value) && throw(ArgumentError("$name must not contain NUL bytes"))
    (occursin('/', value) || occursin('\\', value)) &&
        throw(ArgumentError("$name must not contain path separators"))
    return String(value)
end

validate_config(cfg::CacheConfig) = validate_config(cfg.directory, cfg.namespace, cfg.version)

function validate_config(directory, namespace, version)
    return CacheConfig(
        validate_directory(directory),
        validate_path_component(namespace, "namespace"),
        validate_path_component(version, "version"),
    )
end

# Internal configuration accessor emitted per cached generic function by `@stash`.
cache_config(::Any) = nothing

"""
    load(f, args...; kwargs...)

Read and validate the entry for `f(args...; kwargs...)` and return the stored
value with the same inferred return type as the call. Dispatch and default
arguments are resolved as for an ordinary call. The function body never runs
and no cache files or directories are created or changed.

Raises [`Stash.CacheMissError`](@ref) if the entry is absent or `ArgumentError`
if the selected method is uncached. Validation and restoration errors propagate
as on an ordinary cache hit.
"""
function load end

"""
    refresh(f, args...; kwargs...)

Recompute the cached method selected by `f(args...; kwargs...)`, atomically
replace the entry on success, and return the
computed value with the same inferred return type as `f(args...; kwargs...)`.

If computation or serialization fails, any existing good entry is preserved.
Raises `ArgumentError` if `f` or the selected method is not cached with `@stash`.
"""
function refresh end

"""
    exists(f, args...; kwargs...) -> Bool

Return `true` if the entry for `f(args...; kwargs...)` has a regular
`metadata.json` file, or `false` if absent. Does not read or validate
the entry contents. Raises `StorageFormatError` if the target path is unsafe.
"""
function exists end

"""
    cachepath(f, args...; kwargs...) -> String

Return the filesystem path of the cache entry's `metadata.json` for `f(args...; kwargs...)`
without touching the disk. Raises `ArgumentError` if `f` or the selected method
is not cached with `@stash`.
"""
function cachepath end

"""
    invalidate!(f, args...; kwargs...) -> Bool

Remove the cache entry for `f(args...; kwargs...)` without reading it. Returns
`true` if an entry was removed and `false` if it was absent.
"""
function invalidate! end

"""
    cache_info(f) -> Stash.CacheInfo

Count entries and sum the sizes of their metadata and payload files in the current
version directory for `@stash`-cached function `f`. Unrelated files, temporary
files, symlinks, and other versions are ignored. Returns
`CacheInfo(0, 0)` without creating directories if the directory is missing.
"""
function cache_info end

"""
    clear!(f)

Remove all entries in the current version directory for `@stash`-cached
function `f`, leaving unrelated files, symlinks, directories, and other
versions intact. Does nothing if the version directory is missing.
"""
function clear! end

function resolve_cache_config(f)
    cfg = cache_config(f)
    cfg === nothing && throw(ArgumentError("$(f) is not a @stash-cached function"))
    return validate_config(cfg)
end

# Check raw bytes so that names with multibyte characters are rejected rather
# than raising `StringIndexError` at a non-character boundary.
function is_hex_digest(bytes::AbstractVector{UInt8})
    length(bytes) == 64 || return false
    for b in bytes
        (('0' % UInt8 <= b <= '9' % UInt8) || ('a' % UInt8 <= b <= 'f' % UInt8)) ||
            return false
    end
    return true
end

is_hex_digest(s::AbstractString) = is_hex_digest(codeunits(s))

# Resolve paths against `pwd()` at operation time with no filesystem I/O.
cache_root(cfg::CacheConfig) = abspath(cfg.directory)
namespace_dir(cfg::CacheConfig) = joinpath(cache_root(cfg), cfg.namespace)
version_dir(cfg::CacheConfig) = joinpath(namespace_dir(cfg), cfg.version)

function entry_path(cfg::CacheConfig, digest::AbstractString)
    cfg = validate_config(cfg)
    is_hex_digest(digest) ||
        throw(ArgumentError("digest must be 64 lowercase hexadecimal characters"))
    return joinpath(version_dir(cfg), digest, METADATA_FILENAME)
end

function cachepath(cfg::CacheConfig, digest::AbstractString)
    return entry_path(cfg, digest)
end

# Check that a namespace or version directory is absent or a safe real directory.
function check_dir_target(path::String, label::String)
    st = lstat(path)
    st.mode == 0 && return false
    Base.Filesystem.islink(st) &&
        throw(StorageFormatError(path, "$label directory must not be a symlink"))
    Base.Filesystem.isdir(st) ||
        throw(StorageFormatError(path, "$label directory path is not a directory"))
    return true
end

function check_file_target(path::String, label::String)
    st = lstat(path)
    st.mode == 0 && return false
    Base.Filesystem.islink(st) &&
        throw(StorageFormatError(path, "$label must not be a symlink"))
    Base.Filesystem.isfile(st) ||
        throw(StorageFormatError(path, "$label is not a regular file"))
    return true
end

# Return whether the entry has published metadata, checking its path first.
function check_entry_target(cfg::CacheConfig, digest::AbstractString)
    path = entry_path(cfg, digest)
    check_dir_target(namespace_dir(cfg), "namespace") || return false
    check_dir_target(version_dir(cfg), "version") || return false
    check_dir_target(dirname(path), "entry") || return false
    return check_file_target(path, "cache metadata")
end

function exists(cfg::CacheConfig, digest::AbstractString)
    return check_entry_target(cfg, digest)
end

function invalidate!(cfg::CacheConfig, digest::AbstractString)
    check_entry_target(cfg, digest) || return false
    return remove_entry_dir(dirname(entry_path(cfg, digest)))
end

function remove_entry_dir(dir)
    # Detach the entry before deleting its files. A writer can then safely
    # recreate the digest directory while the detached files are removed.
    return mktempdir(dirname(dir); prefix = ".tmp-") do tmp
        try
            Base.Filesystem.rename(dir, joinpath(tmp, "entry"))
        catch err
            is_enoent(err) && return false
            rethrow()
        end
        return true
    end
end

function safe_version_dir(cfg::CacheConfig)
    cfg = validate_config(cfg)
    check_dir_target(namespace_dir(cfg), "namespace") || return nothing
    ver_dir = version_dir(cfg)
    check_dir_target(ver_dir, "version") || return nothing
    return ver_dir
end

function foreach_entry(fn, cfg::CacheConfig)
    ver_dir = safe_version_dir(cfg)
    ver_dir === nothing && return nothing
    for name in readdir(ver_dir)
        is_hex_digest(name) || continue
        p = joinpath(ver_dir, name)
        Base.Filesystem.isdir(lstat(p)) || continue
        st = lstat(joinpath(p, METADATA_FILENAME))
        Base.Filesystem.isfile(st) || continue
        fn(p, st)
    end
    return nothing
end

function cache_info(cfg::CacheConfig)
    entries = 0
    size_bytes = Int64(0)
    foreach_entry(cfg) do dir, st
        entries += 1
        size_bytes += Int64(st.size)
        for name in published_payloads(dir)
            payload = lstat(joinpath(dir, name))
            Base.Filesystem.isfile(payload) && (size_bytes += Int64(payload.size))
        end
    end
    return CacheInfo(entries, size_bytes)
end

function clear!(cfg::CacheConfig)
    foreach_entry(cfg) do p, _
        remove_entry_dir(p)
    end
    return nothing
end

function resolve_call_target(f, args...; kwargs...)
    bc = bind_call(f, args...; kwargs...)
    cfg = resolve_cache_config(f)
    digest = call_digest(cfg, bc.signature, retained_pairs(bc.retained))
    return bc, cfg, digest
end

@inline function infer_call_return_type(f::F, args::A, kwargs) where {F, A <: Tuple}
    if isempty(kwargs)
        return infer_return_type(f, A)
    end
    kw = NamedTuple(kwargs)
    return infer_return_type(
        Core.kwcall,
        Tuple{typeof(kw), F, A.parameters...},
    )
end

function refresh(f::F, args...; kwargs...) where {F}
    T = infer_call_return_type(f, args, kwargs)
    bc, cfg, digest = resolve_call_target(f, args...; kwargs...)
    check_entry_target(cfg, digest)
    path = entry_path(cfg, digest)
    result = bc.impl(bc.args...)
    write_snapshot(path, digest, result)
    return result::T
end

function load(f::F, args...; kwargs...) where {F}
    T = infer_call_return_type(f, args, kwargs)
    bc, cfg, digest = resolve_call_target(f, args...; kwargs...)
    path = entry_path(cfg, digest)
    # The bound arguments can narrow the return type used to validate the entry.
    expected_type = infer_return_type(bc.impl, typeof(bc.args))
    hit = try_read_entry(cfg, path, digest, expected_type)
    hit isa CacheMiss && throw(CacheMissError(path))
    return hit::T
end

function exists(f, args...; kwargs...)
    _, cfg, digest = resolve_call_target(f, args...; kwargs...)
    return exists(cfg, digest)
end

function cachepath(f, args...; kwargs...)
    _, cfg, digest = resolve_call_target(f, args...; kwargs...)
    return entry_path(cfg, digest)
end

function invalidate!(f, args...; kwargs...)
    _, cfg, digest = resolve_call_target(f, args...; kwargs...)
    return invalidate!(cfg, digest)
end

cache_info(f) = cache_info(resolve_cache_config(f))
clear!(f) = clear!(resolve_cache_config(f))
