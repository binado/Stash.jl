"""
    StashError <: Exception

Abstract supertype for errors raised by `Stash` when encoding cache keys,
validating stored entries, or verifying entry integrity.
"""
abstract type StashError <: Exception end

"""
    ValueTypeError <: StashError

Raised when an input argument, [`Stash.cachekey`](@ref) projection, or
top-level return value cannot be encoded or stored safely.

Fields:
- `path::String`: dotted or indexed path to the offending value.
- `message::String`: description of the type or cycle failure.
"""
struct ValueTypeError <: StashError
    path::String
    message::String
end

"""
    StorageFormatError <: StashError

Raised when a cache path is unsafe (for example, a symlink or non-regular file)
or when a stored entry is malformed, truncated, uses an unsupported format, or
cannot be restored with the expected type.

Fields:
- `path::String`: filesystem path of the target directory or entry.
- `message::String`: description of the format or safety failure.
"""
struct StorageFormatError <: StashError
    path::String
    message::String
end

"""
    DigestMismatchError <: StashError

Raised when a stored entry fails its SHA-256 trailer (`:checksum`) or embedded
call digest (`:argument_digest`) verification.

Fields:
- `check::Symbol`: `:checksum` or `:argument_digest`.
- `path::String`: filesystem path of the entry.
- `expected::String`: expected lowercase hex digest.
- `actual::String`: observed lowercase hex digest.
"""
struct DigestMismatchError <: StashError
    check::Symbol
    path::String
    expected::String
    actual::String
end

function Base.showerror(io::IO, err::ValueTypeError)
    print(io, "ValueTypeError at ", err.path, ": ", err.message)
    return nothing
end

function Base.showerror(io::IO, err::StorageFormatError)
    print(io, "StorageFormatError for ", err.path, ": ", err.message)
    return nothing
end

function Base.showerror(io::IO, err::DigestMismatchError)
    print(
        io,
        "DigestMismatchError (",
        repr(err.check),
        ") for ",
        err.path,
        ": expected ",
        err.expected,
        ", got ",
        err.actual,
    )
    return nothing
end
