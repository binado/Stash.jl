import JLD2
import Mmap
import SHA

const FORMAT_VERSION = 1
const TRAILER_BYTES = 32
const STASH_VERSION = string(pkgversion(@__MODULE__))
const JLD2_VERSION = string(pkgversion(JLD2))

# Reject top-level results that cannot meaningfully round-trip across sessions.
function validate_result_value(result)
    if result isa Function ||
            result isa Ptr ||
            result isa IO ||
            result isa Task ||
            result isa Module
        throw(
            ValueTypeError(
                "result",
                "cannot cache top-level result of type $(typeof(result))",
            ),
        )
    end
    return nothing
end

# Write a format-1 JLD2 snapshot followed by the 32-byte raw SHA-256 trailer
# of the complete closed JLD2 payload.
function write_snapshot(
        path::AbstractString,
        argument_digest::AbstractString,
        result,
    )
    validate_result_value(result)
    path_str = String(path)
    digest_str = String(argument_digest)
    result_type_str = string(typeof(result))
    julia_version_str = string(VERSION)

    JLD2.jldopen(path_str, "w") do f
        f["format_version"] = FORMAT_VERSION
        f["argument_digest"] = digest_str
        f["result_type"] = result_type_str
        f["result"] = result
        f["stash_version"] = STASH_VERSION
        f["jld2_version"] = JLD2_VERSION
        f["julia_version"] = julia_version_str
        return nothing
    end

    checksum = open(SHA.sha256, path_str, "r")
    open(path_str, "a") do io
        write(io, checksum)
        return nothing
    end
    return nothing
end

function _read_metadata(f::JLD2.JLDFile, key::String, path_str::String)
    if !haskey(f, key)
        throw(StorageFormatError(path_str, "missing required metadata $(repr(key))"))
    end
    try
        return f[key]
    catch err
        throw(
            StorageFormatError(
                path_str,
                "malformed metadata $(repr(key)): $(sprint(showerror, err))",
            ),
        )
    end
end

function _verify_snapshot_metadata(
        f::JLD2.JLDFile,
        path_str::String,
        expected_digest::String,
    )
    format_version = _read_metadata(f, "format_version", path_str)
    if !(format_version isa Integer) ||
            format_version isa Bool ||
            format_version != FORMAT_VERSION
        throw(
            StorageFormatError(
                path_str,
                "unsupported format_version $(repr(format_version)) (expected $FORMAT_VERSION)",
            ),
        )
    end

    stored_digest = _read_metadata(f, "argument_digest", path_str)
    if !(stored_digest isa AbstractString)
        throw(
            StorageFormatError(
                path_str,
                "malformed argument_digest metadata: expected String, got $(typeof(stored_digest))",
            ),
        )
    end
    stored_digest_str = String(stored_digest)
    if stored_digest_str != expected_digest
        throw(
            DigestMismatchError(
                :argument_digest,
                path_str,
                expected_digest,
                stored_digest_str,
            ),
        )
    end

    stored_result_type = _read_metadata(f, "result_type", path_str)
    if !(stored_result_type isa AbstractString)
        throw(
            StorageFormatError(
                path_str,
                "malformed result_type metadata: expected String, got $(typeof(stored_result_type))",
            ),
        )
    end

    if !haskey(f, "result")
        throw(StorageFormatError(path_str, "missing required dataset \"result\""))
    end

    return String(stored_result_type)
end

function _validate_restored_result(
        result,
        stored_result_type::String,
        expected_return_type::Type,
        path_str::String,
    )
    if result isa JLD2.ReconstructedMutable || result isa JLD2.ReconstructedStatic
        throw(
            StorageFormatError(
                path_str,
                "cannot restore result of type $(stored_result_type): type could not be reconstructed; load the defining module or bump the cache version",
            ),
        )
    end

    actual_result_type = string(typeof(result))
    if actual_result_type != stored_result_type
        throw(
            StorageFormatError(
                path_str,
                "restored result type $(actual_result_type) does not match stored result_type $(stored_result_type); bump the cache version if the type definition changed",
            ),
        )
    end

    if !(result isa expected_return_type)
        throw(
            StorageFormatError(
                path_str,
                "restored result of type $(typeof(result)) is incompatible with inferred return type $(expected_return_type); bump the cache version if the return type changed",
            ),
        )
    end

    return result
end

# Map a format-1 snapshot read-only, verify its SHA-256 trailer and metadata
# before restoring `result`, and validate the restored value.
function read_snapshot(
        path::AbstractString,
        expected_digest::AbstractString,
        expected_return_type::Type = Any,
    )
    path_str = String(path)
    expected_digest_str = String(expected_digest)

    return open(path_str, "r") do io
        mapped = Mmap.mmap(io)
        if length(mapped) <= TRAILER_BYTES
            throw(
                StorageFormatError(
                    path_str,
                    "truncated or empty cache entry: expected more than $TRAILER_BYTES bytes, got $(length(mapped))",
                ),
            )
        end

        payload_len = length(mapped) - TRAILER_BYTES
        payload = @view mapped[1:payload_len]
        trailer = @view mapped[(payload_len + 1):end]
        actual_checksum = SHA.sha256(payload)
        if actual_checksum != trailer
            throw(
                DigestMismatchError(
                    :checksum,
                    path_str,
                    bytes2hex(trailer),
                    bytes2hex(actual_checksum),
                ),
            )
        end

        f = try
            JLD2.jldopen(mapped, "r")
        catch err
            throw(
                StorageFormatError(
                    path_str,
                    "malformed JLD2 payload: $(sprint(showerror, err))",
                ),
            )
        end

        try
            stored_result_type = _verify_snapshot_metadata(
                f,
                path_str,
                expected_digest_str,
            )
            result = f["result"]
            return _validate_restored_result(
                result,
                stored_result_type,
                expected_return_type,
                path_str,
            )
        finally
            close(f)
        end
    end
end
