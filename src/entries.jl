struct CacheInfo
    entries::Int
    size_bytes::Int64
end

struct CacheConfig
    directory::String
    namespace::String
    version::String
end

function validate_directory(directory::AbstractString)
    isempty(directory) && throw(ArgumentError("directory must be a nonempty string"))
    occursin('\0', directory) && throw(ArgumentError("directory must not contain NUL bytes"))
    return String(directory)
end

function validate_path_component(value::AbstractString, name::AbstractString)
    isempty(value) && throw(ArgumentError("$name must be a nonempty string"))
    (value == "." || value == "..") &&
        throw(ArgumentError("$name must not be \".\" or \"..\""))
    occursin('\0', value) && throw(ArgumentError("$name must not contain NUL bytes"))
    (occursin('/', value) || occursin('\\', value)) &&
        throw(ArgumentError("$name must not contain path separators"))
    return String(value)
end

function validate_config(cfg::CacheConfig)
    return CacheConfig(
        validate_directory(cfg.directory),
        validate_path_component(cfg.namespace, "namespace"),
        validate_path_component(cfg.version, "version"),
    )
end

function validate_config(
        directory::AbstractString,
        namespace::AbstractString,
        version::AbstractString,
    )
    return CacheConfig(
        validate_directory(directory),
        validate_path_component(namespace, "namespace"),
        validate_path_component(version, "version"),
    )
end

# Internal configuration accessor emitted per cached generic function by `@stash`.
function cache_config end

# Public cache operations (implemented in T06 and T08).
function refresh end
function exists end
function cachepath end
function invalidate! end
function cache_info end
function clear! end
