import JLD2
import JSON
import Mmap
using Random: randstring

const FORMAT_VERSION = Int64(2)
const METADATA_FILENAME = "metadata.json"
const JLD2_VERSION = string(pkgversion(JLD2))
const PAYLOAD_FILENAME_PATTERN = r"\Aresult-[a-zA-Z0-9]{16}\.jld2\z"

struct SnapshotMetadata
    # Keep the JSON numeric type so a float or Boolean cannot stand in for an integer.
    format_version::Union{Int64, Float64, Bool}
    argument_digest::String
    result_type::String
    stash_version::String
    jld2_version::String
    julia_version::String
    payload::String
    payload_checksum::String
    metadata_checksum::String
end

function metadata_checksum(format_version, fields::String...)
    enc = DigestEncoder()
    feed_u64!(enc, UInt64(format_version))
    for field in fields
        feed_utf8!(enc, field)
    end
    return bytes2hex(SHA.digest!(enc.ctx))
end

function metadata_checksum(meta::SnapshotMetadata)
    return metadata_checksum(
        meta.format_version, meta.argument_digest, meta.result_type, meta.stash_version,
        meta.jld2_version, meta.julia_version, meta.payload, meta.payload_checksum,
    )
end

function snapshot_metadata(argument_digest, result, payload)
    fields = (
        # The package version is read here, not stored in a precompile-time constant,
        # so a version-only release is not frozen as the previous version.
        String(argument_digest), string(typeof(result)), string(pkgversion(@__MODULE__)), JLD2_VERSION,
        string(VERSION), basename(payload), bytes2hex(open(SHA.sha256, payload, "r")),
    )
    return SnapshotMetadata(FORMAT_VERSION, fields..., metadata_checksum(FORMAT_VERSION, fields...))
end

function is_enoent(err)
    if err isa SystemError
        return err.errnum == Base.Libc.ENOENT
    elseif err isa Base.IOError
        return err.code == Base.UV_ENOENT
    end
    return false
end

# Create an empty, uniquely named staging file in `dir` with `O_EXCL`. Not
# `mktemp`: `mkstemp` creates files with mode 0600, and the published entry
# would then be unreadable to other users of a shared cache. Mode 0644 here is
# reduced by the process umask, matching ordinary file creation.
function create_temp_file(dir::AbstractString)
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
    while true
        path = joinpath(dir, ".tmp-" * randstring(16))
        try
            close(Base.Filesystem.open(path, flags, 0o644))
            return path
        catch err
            err isa Base.IOError && err.code == Base.UV_EEXIST && continue
            rethrow()
        end
    end
    return
end

function write_snapshot(path::String, digest::AbstractString, result)
    if result isa Union{Function, Ptr, IO, Task, Module}
        throw(ValueTypeError("result", "cannot cache top-level result of type $(typeof(result))"))
    end
    dir = dirname(path)

    while true
        mkpath(dir)
        tmp = try
            create_temp_file(dir)
        catch err
            is_enoent(err) && continue
            rethrow()
        end
        # The metadata staging name reserves this generation. If invalidation
        # moves the directory during this write, its staging file moves too
        # and the rename cannot publish it into a newly created directory.
        payload = joinpath(dir, "result-" * chop(basename(tmp); head = 5, tail = 0) * ".jld2")
        published = false
        try
            JLD2.jldopen(payload, "w") do f
                f["result"] = result
                return nothing
            end
            meta = snapshot_metadata(digest, result, payload)
            open(tmp, "r+") do io
                JSON.json(io, meta; pretty = 2)
                println(io)
            end
            # A single rename(2)/MoveFileEx call that atomically replaces `path`.
            # Not `mv(...; force = true)`: its fallback removes the destination
            # and copies, which is not atomic.
            Base.Filesystem.rename(tmp, path)
            published = true
        catch err
            is_enoent(err) && !ispath(tmp) && continue
            rethrow()
        finally
            if !published
                remove_cache_file(tmp)
                remove_cache_file(payload)
            end
        end
        prune_payloads(path, digest)
        return nothing
    end
    return
end

function published_payloads(dir)
    names = try
        readdir(dir; sort = false)
    catch err
        is_enoent(err) && return String[]
        rethrow()
    end
    return filter(names) do name
        occursin(PAYLOAD_FILENAME_PATTERN, name) || return false
        staging_name = ".tmp-" * chop(name; head = 7, tail = 5)
        return !ispath(joinpath(dir, staging_name))
    end
end

function prune_payloads(path, digest)
    dir = dirname(path)
    try
        candidates = published_payloads(dir)
        length(candidates) <= 1 && return nothing
        # Once the staging file is gone this generation cannot be published
        # again. Read the current metadata after collecting candidates.
        io = open_snapshot_file(path)
        io === nothing && return nothing
        current = try
            read_metadata(io, path, digest).payload
        finally
            close(io)
        end
        for name in candidates
            name == current && continue
            remove_cache_file(joinpath(dir, name))
        end
    catch err
        @warn "Failed to identify superseded cache payloads" path exception = (err, catch_backtrace())
    end
    return nothing
end

function remove_cache_file(path)
    try
        Base.Filesystem.isfile(lstat(path)) && rm(path; force = true)
    catch err
        @warn "Failed to remove cache staging file or superseded payload" path exception = (err, catch_backtrace())
    end
    return nothing
end

function read_metadata(io, path, expected_digest)
    meta = try
        JSON.parse(read(io), SnapshotMetadata; unknown_fields = :error)
    catch err
        throw(StorageFormatError(path, "malformed metadata.json: $(sprint(showerror, err))"))
    end
    if meta.format_version !== FORMAT_VERSION
        throw(StorageFormatError(path, "unsupported format_version $(repr(meta.format_version)) (expected $FORMAT_VERSION)"))
    end
    check_digest(:argument_digest, path, String(expected_digest), meta.argument_digest)
    check_digest(:metadata_checksum, path, meta.metadata_checksum, metadata_checksum(meta))
    if !occursin(PAYLOAD_FILENAME_PATTERN, meta.payload)
        throw(StorageFormatError(path, "invalid payload filename"))
    end
    return meta
end

function check_digest(check, path, expected, actual)
    actual == expected || throw(DigestMismatchError(check, path, expected, actual))
    return nothing
end

function open_snapshot_file(path)
    try
        return open(path, "r")
    catch err
        is_enoent(err) && return nothing
        rethrow()
    end
end

struct CacheMiss end

function read_snapshot(path::String, digest::AbstractString, expected_type::Type = Any; strict::Bool = true)
    missing_payload = nothing
    while true
        io = open_snapshot_file(path)
        io === nothing && return CacheMiss()
        meta = try
            read_metadata(io, path, digest)
        finally
            close(io)
        end

        payload = joinpath(dirname(path), meta.payload)
        if payload == missing_payload
            throw(StorageFormatError(payload, "cache payload is missing"))
        end
        if check_file_target(payload, "cache payload")
            io = open_snapshot_file(payload)
            if io !== nothing
                try
                    return read_payload(io, payload, meta, expected_type; strict)
                finally
                    close(io)
                end
            end
        end
        # A reader can pick up metadata just before refresh or invalidate!
        # retires its payload. Retry against the current metadata.
        missing_payload = payload
    end
    return
end

# An entry that is intact but whose result cannot be used as the call's return
# type. `strict` readers throw `error`; `@stash` calls recompute instead.
struct Unrestorable
    error::StorageFormatError
end

function validate_restored_result(
        result,
        stored_result_type::String,
        expected_return_type::Type,
        path_str::String,
        strict::Bool,
    )
    problem = if result isa JLD2.ReconstructedMutable || result isa JLD2.ReconstructedStatic
        "cannot restore result of type $(stored_result_type): type could not be reconstructed; load the defining module or bump the cache version"
    elseif !(result isa expected_return_type)
        "restored result of type $(typeof(result)) is incompatible with inferred return type $(expected_return_type); bump the cache version if the return type changed"
    else
        return result
    end
    err = StorageFormatError(path_str, problem)
    strict && throw(err)
    return Unrestorable(err)
end

# Read and verify the payload through one open file so a concurrent refresh
# cannot change the bytes between verification and restoration.
function read_payload(io, path, meta, expected_type; strict)
    mapped = Mmap.mmap(io)
    check_digest(:checksum, path, meta.payload_checksum, bytes2hex(SHA.sha256(mapped)))
    f = try
        JLD2.jldopen(mapped, "r")
    catch err
        throw(StorageFormatError(path, "malformed JLD2 payload: $(sprint(showerror, err))"))
    end

    try
        haskey(f, "result") ||
            throw(StorageFormatError(path, "missing required dataset \"result\""))
        result = f["result"]
        return validate_restored_result(result, meta.result_type, expected_type, path, strict)
    finally
        close(f)
    end
end
