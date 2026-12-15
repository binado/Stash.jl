abstract type StashError <: Exception end

struct ValueTypeError <: StashError
    path::String
    message::String
end

struct StorageFormatError <: StashError
    path::String
    message::String
end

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
