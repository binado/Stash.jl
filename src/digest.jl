using Random: AbstractRNG

"""
    Stash.cachekey(x)

Extension hook for hashing user-defined types in `@stash` cache keys.

Built-in encoders take precedence over `Stash.cachekey`. To make a custom type
hashable, define a `Stash.cachekey` method returning a supported built-in value
(such as a tuple, named tuple, primitive, string, or dense array) that captures
everything `x` contributes to the computation. Functions, random number
generators, and unsupported arrays cannot be used as keys. Returning a value of
the same type or an unsupported type raises [`Stash.ValueTypeError`](@ref).

```julia
struct Grid
    lo::Float64
    hi::Float64
    n::Int
end

Stash.cachekey(g::Grid) = (g.lo, g.hi, g.n)
```
"""
function cachekey end

const KEY_FORMAT_ID = "Stash.key.v1"

const TAG_NOTHING = UInt8(0x01)
const TAG_BOOL = UInt8(0x02)
const TAG_INT8 = UInt8(0x03)
const TAG_INT16 = UInt8(0x04)
const TAG_INT32 = UInt8(0x05)
const TAG_INT64 = UInt8(0x06)
const TAG_INT128 = UInt8(0x07)
const TAG_UINT8 = UInt8(0x08)
const TAG_UINT16 = UInt8(0x09)
const TAG_UINT32 = UInt8(0x0a)
const TAG_UINT64 = UInt8(0x0b)
const TAG_UINT128 = UInt8(0x0c)
const TAG_BIGINT = UInt8(0x0d)
const TAG_FLOAT16 = UInt8(0x0e)
const TAG_FLOAT32 = UInt8(0x0f)
const TAG_FLOAT64 = UInt8(0x10)
const TAG_COMPLEX = UInt8(0x11)
const TAG_STRING = UInt8(0x12)
const TAG_SYMBOL = UInt8(0x13)
const TAG_CHAR = UInt8(0x14)
const TAG_TUPLE = UInt8(0x15)
const TAG_NAMEDTUPLE = UInt8(0x16)
const TAG_VECTOR = UInt8(0x17)
const TAG_DICT = UInt8(0x18)
const TAG_ARRAY = UInt8(0x19)
const TAG_CACHEKEY = UInt8(0x1a)

# `depth` counts the open `with_frame!` calls. At depth zero bytes go straight to
# the SHA context; at depth > 0 they are buffered in `frame` so the enclosing
# frames can patch their lengths before anything is hashed.
mutable struct DigestEncoder
    const ctx::SHA.SHA256_CTX
    const scratch::Vector{UInt8}
    const active::Base.IdSet{Any}
    const frame::IOBuffer
    depth::Int
end

function DigestEncoder()
    return DigestEncoder(SHA.SHA256_CTX(), Vector{UInt8}(undef, 16), Base.IdSet{Any}(), IOBuffer(), 0)
end

# Location of a value inside the arguments, used only in `ValueTypeError`
# messages. Nodes are linked child-to-parent so the hot path allocates one small
# node per element instead of building a string; `render_path` builds the string
# lazily when an error is thrown. The root segment is the argument name; other
# segments are an `Int` index (`[i]`), a `Symbol` field (`.name`) or a `String`
# dictionary key (`["key"]`).
struct ValuePath
    parent::Union{Nothing, ValuePath}
    segment::Union{Int, Symbol, String}
end

ValuePath(root::Symbol) = ValuePath(nothing, root)

const CACHEKEY_SEGMENT = Symbol("<cachekey>")

function render_path(path::ValuePath)
    segments = Union{Int, Symbol, String}[]
    node = path
    while node !== nothing
        push!(segments, node.segment)
        node = node.parent
    end
    io = IOBuffer()
    print(io, pop!(segments))
    for seg in Iterators.reverse(segments)
        if seg isa Int
            print(io, "[", seg, "]")
        elseif seg isa Symbol
            print(io, ".", seg)
        else
            print(io, "[", repr(seg), "]")
        end
    end
    return String(take!(io))
end

function feed_u8!(enc::DigestEncoder, b::UInt8)
    enc.scratch[1] = b
    return feed_bytes!(enc, @view enc.scratch[1:1])
end

function feed_le!(enc::DigestEncoder, x::T) where {T <: Unsigned}
    n = sizeof(T)
    @inbounds for i in 1:n
        enc.scratch[i] = (x >> (8 * (i - 1))) % UInt8
    end
    return feed_bytes!(enc, @view enc.scratch[1:n])
end

function feed_u64!(enc::DigestEncoder, x::UInt64)
    return feed_le!(enc, x)
end

function feed_bytes!(enc::DigestEncoder, bytes::AbstractVector{UInt8})
    if iszero(enc.depth)
        SHA.update!(enc.ctx, bytes)
    else
        write(enc.frame, bytes)
    end
    return nothing
end

function feed_utf8!(enc::DigestEncoder, s::AbstractString)
    str = s isa String ? s : String(s)
    cu = codeunits(str)
    feed_u64!(enc, UInt64(length(cu)))
    feed_bytes!(enc, cu)
    return nothing
end

function feed_node!(enc::DigestEncoder, tag::UInt8, len::UInt64)
    feed_u8!(enc, tag)
    feed_u64!(enc, len)
    return nothing
end

function feed_node_bytes!(enc::DigestEncoder, tag::UInt8, bytes::AbstractVector{UInt8})
    feed_node!(enc, tag, UInt64(length(bytes)))
    feed_bytes!(enc, bytes)
    return nothing
end

# Every composite node is length-framed: tag, payload length, then payload. The
# length prefix keeps concatenations unambiguous, so `("ab", "c")` and
# `("a", "bc")` (or `((1,), 2)` and `(1, (2,))`) cannot hash to the same bytes.
#
# A composite's payload length is not known until its children are encoded, so
# the children are written to the shared `enc.frame` buffer and the length is
# patched in afterwards. Nested frames share the buffer; only when the outermost
# frame closes (`depth` returns to zero) is the completed buffer fed to SHA.
# Dense arrays do not need a frame: their payload length is computed up front
# from the element type and shape, so they stream straight to the hasher.
function with_frame!(f, enc::DigestEncoder, tag::UInt8)
    frame = enc.frame
    start = position(frame)
    enc.depth += 1
    write(frame, tag, UInt64(0))
    payload_start = position(frame)
    f()
    stop = position(frame)
    seek(frame, start + sizeof(tag))
    write(frame, htol(UInt64(stop - payload_start)))
    seek(frame, stop)
    enc.depth -= 1
    if iszero(enc.depth)
        SHA.update!(enc.ctx, take!(frame))
    end
    return nothing
end

function encode_value!(enc::DigestEncoder, ::Nothing, ::ValuePath)
    feed_node!(enc, TAG_NOTHING, UInt64(0))
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Bool, ::ValuePath)
    feed_node!(enc, TAG_BOOL, UInt64(1))
    feed_u8!(enc, val ? 0x01 : 0x00)
    return nothing
end

const FIXED_INT_TAGS = (
    (Int8, TAG_INT8),
    (Int16, TAG_INT16),
    (Int32, TAG_INT32),
    (Int64, TAG_INT64),
    (Int128, TAG_INT128),
    (UInt8, TAG_UINT8),
    (UInt16, TAG_UINT16),
    (UInt32, TAG_UINT32),
    (UInt64, TAG_UINT64),
    (UInt128, TAG_UINT128),
)

for (T, tag) in FIXED_INT_TAGS
    @eval function encode_value!(enc::DigestEncoder, val::$T, ::ValuePath)
        feed_node!(enc, $tag, UInt64(sizeof($T)))
        feed_le!(enc, unsigned(val))
        return nothing
    end
end

function encode_value!(enc::DigestEncoder, val::BigInt, ::ValuePath)
    s = string(val)
    feed_node_bytes!(enc, TAG_BIGINT, codeunits(s))
    return nothing
end

# Every NaN payload hashes as the canonical NaN of its type.
const FLOAT_TAGS = (
    (Float16, UInt16, TAG_FLOAT16),
    (Float32, UInt32, TAG_FLOAT32),
    (Float64, UInt64, TAG_FLOAT64),
)

for (F, U, tag) in FLOAT_TAGS
    @eval canonical_float_bits(val::$F) = reinterpret($U, isnan(val) ? $F(NaN) : val)
    @eval function encode_value!(enc::DigestEncoder, val::$F, ::ValuePath)
        feed_node!(enc, $tag, UInt64(sizeof($F)))
        feed_le!(enc, canonical_float_bits(val))
        return nothing
    end
    @eval encode_dense_element!(enc::DigestEncoder, v::$F) = feed_le!(enc, canonical_float_bits(v))
end

function encode_value!(enc::DigestEncoder, val::Complex, path::ValuePath)
    with_frame!(enc, TAG_COMPLEX) do
        feed_type!(enc, typeof(val))
        encode_value!(enc, real(val), ValuePath(path, :re))
        encode_value!(enc, imag(val), ValuePath(path, :im))
    end
    return nothing
end

function encode_value!(enc::DigestEncoder, val::String, ::ValuePath)
    feed_node_bytes!(enc, TAG_STRING, codeunits(val))
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Symbol, ::ValuePath)
    s = String(val)
    feed_node_bytes!(enc, TAG_SYMBOL, codeunits(s))
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Char, ::ValuePath)
    feed_node!(enc, TAG_CHAR, UInt64(4))
    feed_le!(enc, reinterpret(UInt32, val))
    return nothing
end

type_name(T::Type) = sprint(show, T; context = :module => nothing)
feed_type!(enc::DigestEncoder, T::Type) = feed_utf8!(enc, type_name(T))

function with_active!(f, enc::DigestEncoder, val, path::ValuePath)
    if val in enc.active
        throw(ValueTypeError(render_path(path), "cycle detected while encoding $(typeof(val))"))
    end
    push!(enc.active, val)
    try
        return f()
    finally
        delete!(enc.active, val)
    end
end

const SupportedIntBits = Union{
    Int8,
    Int16,
    Int32,
    Int64,
    Int128,
    UInt8,
    UInt16,
    UInt32,
    UInt64,
    UInt128,
}

const SupportedRealBits = Union{
    Bool,
    SupportedIntBits,
    Float16,
    Float32,
    Float64,
}

function is_supported_dense_eltype(T::Type)
    return isbitstype(T) && T <: Union{SupportedRealBits, Complex{<:SupportedRealBits}}
end

encode_dense_element!(enc::DigestEncoder, v::Bool) = feed_u8!(enc, v ? 0x01 : 0x00)
encode_dense_element!(enc::DigestEncoder, v::SupportedIntBits) = feed_le!(enc, unsigned(v))

function encode_dense_element!(enc::DigestEncoder, v::Complex)
    encode_dense_element!(enc, real(v))
    encode_dense_element!(enc, imag(v))
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Tuple, path::ValuePath)
    with_frame!(enc, TAG_TUPLE) do
        feed_type!(enc, typeof(val))
        feed_u64!(enc, UInt64(length(val)))
        for (i, elem) in enumerate(val)
            encode_value!(enc, elem, ValuePath(path, i))
        end
    end
    return nothing
end

function encode_value!(enc::DigestEncoder, val::NamedTuple, path::ValuePath)
    with_frame!(enc, TAG_NAMEDTUPLE) do
        feed_type!(enc, typeof(val))
        feed_u64!(enc, UInt64(length(val)))
        for (name, elem) in pairs(val)
            name_str = String(name)
            feed_utf8!(enc, name_str)
            encode_value!(enc, elem, ValuePath(path, name))
        end
    end
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Array{T, N}, path::ValuePath) where {T, N}
    if is_supported_dense_eltype(T)
        name = type_name(T)
        # The type length, rank, dimensions and element count each use a UInt64.
        len = ncodeunits(name) + sizeof(UInt64) * (N + 3) + sizeof(T) * length(val)
        feed_node!(enc, TAG_ARRAY, UInt64(len))
        feed_utf8!(enc, name)
        feed_u64!(enc, UInt64(N))
        for d in size(val)
            feed_u64!(enc, UInt64(d))
        end
        feed_u64!(enc, UInt64(length(val)))
        for elem in val
            encode_dense_element!(enc, elem)
        end
        return nothing
    elseif N == 1
        with_active!(enc, val, path) do
            with_frame!(enc, TAG_VECTOR) do
                feed_type!(enc, typeof(val))
                feed_u64!(enc, UInt64(length(val)))
                for (i, elem) in pairs(val)
                    encode_value!(enc, elem, ValuePath(path, i))
                end
            end
        end
        return nothing
    else
        throw(ValueTypeError(render_path(path), "unsupported array type $(typeof(val))"))
    end
end

function encode_value!(enc::DigestEncoder, val::Dict{String, V}, path::ValuePath) where {V}
    with_active!(enc, val, path) do
        with_frame!(enc, TAG_DICT) do
            feed_type!(enc, typeof(val))
            feed_u64!(enc, UInt64(length(val)))
            for k in sort!(collect(keys(val)))
                feed_utf8!(enc, k)
                encode_value!(enc, val[k], ValuePath(path, k))
            end
        end
    end
    return nothing
end

function encode_value!(enc::DigestEncoder, val::Any, path::ValuePath)
    if val isa Union{Function, AbstractRNG, AbstractArray} || !applicable(cachekey, val)
        throw(ValueTypeError(render_path(path), "unsupported value of type $(typeof(val))"))
    end
    T = typeof(val)
    proj_path = ValuePath(path, CACHEKEY_SEGMENT)
    with_active!(enc, val, path) do
        proj = cachekey(val)
        if typeof(proj) === T
            throw(
                ValueTypeError(
                    render_path(proj_path),
                    "Stash.cachekey returned value of the same type $(typeof(proj))",
                ),
            )
        end
        with_frame!(enc, TAG_CACHEKEY) do
            feed_utf8!(enc, join(fullname(parentmodule(T)), "."))
            feed_type!(enc, T)
            encode_value!(enc, proj, proj_path)
        end
    end
    return nothing
end

function encode_bound_args!(enc::DigestEncoder, bound_args::NamedTuple)
    feed_u64!(enc, UInt64(length(bound_args)))
    for (name, val) in pairs(bound_args)
        name_str = String(name)
        feed_utf8!(enc, name_str)
        encode_value!(enc, val, ValuePath(Symbol(name_str)))
    end
    return nothing
end

function encode_bound_args!(enc::DigestEncoder, bound_args::Union{Tuple, AbstractVector})
    feed_u64!(enc, UInt64(length(bound_args)))
    for item in bound_args
        item isa Pair ||
            throw(ArgumentError("bound_args elements must be name => value pairs"))
        name, val = item
        name_str = name isa Symbol ? String(name) : String(name::AbstractString)
        feed_utf8!(enc, name_str)
        encode_value!(enc, val, ValuePath(Symbol(name_str)))
    end
    return nothing
end

function call_digest(
        config::CacheConfig,
        method_sig::AbstractString,
        bound_args,
    )
    return call_digest(config.namespace, config.version, method_sig, bound_args)
end

function call_digest(
        namespace::AbstractString,
        version::AbstractString,
        method_sig::AbstractString,
        bound_args,
    )
    enc = DigestEncoder()
    feed_utf8!(enc, KEY_FORMAT_ID)
    feed_utf8!(enc, namespace)
    feed_utf8!(enc, version)
    feed_utf8!(enc, method_sig)
    encode_bound_args!(enc, bound_args)
    return bytes2hex(SHA.digest!(enc.ctx))
end
