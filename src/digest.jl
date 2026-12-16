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

# The cache key is the SHA-256 of a byte encoding of the call. The code is in
# four layers:
#
# 1. Byte sink: `feed_*` write little-endian integers and length-prefixed
#    strings straight to the SHA context.
# 2. Leaves: scalars are written as tag, byte length, bytes. Dense numeric
#    arrays are written as tag, element type, rank, dimensions, element bytes.
# 3. Composites: every other supported value, built-in or `Stash.cachekey`
#    projection, is described by `composite` as a tag, header strings and
#    `segment => child` pairs, and written by `encode_composite!` as tag,
#    headers, child count, then each child (preceded by its key when the
#    segment is a field name or dictionary key).
# 4. Policy: `encode!` is the single entry point that decides which layer
#    handles a value, rejects unsupported values and detects cycles.
#
# The encoding is self-delimiting: a leaf states its byte length, a composite
# states its child count, and the tag fixes how the rest of a node is read.
# Decoding is therefore unambiguous, so `("ab", "c")` and `("a", "bc")`, or
# `((1,), 2)` and `(1, (2,))`, cannot produce the same bytes. Every composite
# also writes its type name, so a projection never hashes like the built-in
# value it projects to.
#
# When changing the encoding, bump `KEY_FORMAT_ID` and regenerate the golden
# digests in `test/golden_digests.jl`. The format ID bump changes every key.
const KEY_FORMAT_ID = "Stash.key.v2"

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

#
# 1. Byte sink
#

struct DigestEncoder
    ctx::SHA.SHA256_CTX
    scratch::Vector{UInt8}
    # Mutable containers and projected values currently being encoded, for
    # cycle detection.
    active::Base.IdSet{Any}
end

DigestEncoder() = DigestEncoder(SHA.SHA256_CTX(), Vector{UInt8}(undef, 16), Base.IdSet{Any}())

function feed_bytes!(enc::DigestEncoder, bytes::AbstractVector{UInt8})
    SHA.update!(enc.ctx, bytes)
    return nothing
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

feed_u64!(enc::DigestEncoder, x::Integer) = feed_le!(enc, UInt64(x))

function feed_utf8!(enc::DigestEncoder, s::AbstractString)
    cu = codeunits(s isa String ? s : String(s))
    feed_u64!(enc, length(cu))
    feed_bytes!(enc, cu)
    return nothing
end

type_name(T::Type) = sprint(show, T; context = :module => nothing)
feed_type!(enc::DigestEncoder, T::Type) = feed_utf8!(enc, type_name(T))

#
# 2. Leaves
#

const SupportedIntBits = Union{
    Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128,
}
const SupportedFloat = Union{Float16, Float32, Float64}
const SupportedRealBits = Union{Bool, SupportedIntBits, SupportedFloat}
const Leaf = Union{Nothing, SupportedRealBits, BigInt, String, Symbol, Char}

function feed_leaf!(enc::DigestEncoder, tag::UInt8, len::Integer)
    feed_u8!(enc, tag)
    feed_u64!(enc, len)
    return nothing
end

function feed_leaf_bytes!(enc::DigestEncoder, tag::UInt8, bytes::AbstractVector{UInt8})
    feed_leaf!(enc, tag, length(bytes))
    feed_bytes!(enc, bytes)
    return nothing
end

encode_leaf!(enc::DigestEncoder, ::Nothing) = feed_leaf!(enc, TAG_NOTHING, 0)

function encode_leaf!(enc::DigestEncoder, x::Bool)
    feed_leaf!(enc, TAG_BOOL, 1)
    feed_u8!(enc, x ? 0x01 : 0x00)
    return nothing
end

for (T, tag) in (
        (Int8, TAG_INT8), (Int16, TAG_INT16), (Int32, TAG_INT32), (Int64, TAG_INT64),
        (Int128, TAG_INT128), (UInt8, TAG_UINT8), (UInt16, TAG_UINT16),
        (UInt32, TAG_UINT32), (UInt64, TAG_UINT64), (UInt128, TAG_UINT128),
    )
    @eval function encode_leaf!(enc::DigestEncoder, x::$T)
        feed_leaf!(enc, $tag, sizeof($T))
        feed_le!(enc, unsigned(x))
        return nothing
    end
end

# Every NaN payload hashes as the canonical NaN of its type.
for (F, U, tag) in (
        (Float16, UInt16, TAG_FLOAT16), (Float32, UInt32, TAG_FLOAT32),
        (Float64, UInt64, TAG_FLOAT64),
    )
    @eval canonical_bits(x::$F) = reinterpret($U, isnan(x) ? $F(NaN) : x)
    @eval function encode_leaf!(enc::DigestEncoder, x::$F)
        feed_leaf!(enc, $tag, sizeof($F))
        feed_le!(enc, canonical_bits(x))
        return nothing
    end
end

encode_leaf!(enc::DigestEncoder, x::BigInt) = feed_leaf_bytes!(enc, TAG_BIGINT, codeunits(string(x)))
encode_leaf!(enc::DigestEncoder, x::String) = feed_leaf_bytes!(enc, TAG_STRING, codeunits(x))
encode_leaf!(enc::DigestEncoder, x::Symbol) = feed_leaf_bytes!(enc, TAG_SYMBOL, codeunits(String(x)))

function encode_leaf!(enc::DigestEncoder, x::Char)
    feed_leaf!(enc, TAG_CHAR, 4)
    feed_le!(enc, reinterpret(UInt32, x))
    return nothing
end

# Dense arrays stream their elements without per-element tags: the element
# type and dimensions fix how many bytes follow.
function is_dense_eltype(T::Type)
    return isbitstype(T) && T <: Union{SupportedRealBits, Complex{<:SupportedRealBits}}
end

encode_element!(enc::DigestEncoder, x::Bool) = feed_u8!(enc, x ? 0x01 : 0x00)
encode_element!(enc::DigestEncoder, x::SupportedIntBits) = feed_le!(enc, unsigned(x))
encode_element!(enc::DigestEncoder, x::SupportedFloat) = feed_le!(enc, canonical_bits(x))

function encode_element!(enc::DigestEncoder, x::Complex)
    encode_element!(enc, real(x))
    encode_element!(enc, imag(x))
    return nothing
end

function encode_dense!(enc::DigestEncoder, x::Array)
    feed_u8!(enc, TAG_ARRAY)
    feed_type!(enc, eltype(x))
    feed_u64!(enc, ndims(x))
    for d in size(x)
        feed_u64!(enc, d)
    end
    for elem in x
        encode_element!(enc, elem)
    end
    return nothing
end

#
# 3. Composites
#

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

unsupported(path::ValuePath, message) = ValueTypeError(render_path(path), message)

# `composite(x, path)` returns `(tag, headers, children)`: header strings that
# identify the value's type, and `segment => child` pairs to encode in order.
type_header(x) = (type_name(typeof(x)),)

composite(x::Tuple, ::ValuePath) = (TAG_TUPLE, type_header(x), pairs(x))
composite(x::NamedTuple, ::ValuePath) = (TAG_NAMEDTUPLE, type_header(x), pairs(x))
composite(x::Complex, ::ValuePath) = (TAG_COMPLEX, type_header(x), (:re => real(x), :im => imag(x)))

function composite(x::Dict{String, V}, ::ValuePath) where {V}
    # A typed `Pair` keeps `Dict{String, Any}` children from dispatching per entry.
    children = (Pair{String, V}(k, x[k]) for k in sort!(collect(keys(x))))
    return (TAG_DICT, type_header(x), children)
end

# Dense arrays never reach here; see `encode!`.
function composite(x::Array, path::ValuePath)
    ndims(x) == 1 || throw(unsupported(path, "unsupported array type $(typeof(x))"))
    return (TAG_VECTOR, type_header(x), pairs(x))
end

function composite(x::T, path::ValuePath) where {T}
    if x isa Union{Function, AbstractRNG, AbstractArray} || !applicable(cachekey, x)
        throw(unsupported(path, "unsupported value of type $T"))
    end
    proj = cachekey(x)
    if typeof(proj) === T
        throw(
            unsupported(
                ValuePath(path, CACHEKEY_SEGMENT),
                "Stash.cachekey returned value of the same type $T",
            ),
        )
    end
    headers = (join(fullname(parentmodule(T)), "."), type_name(T))
    return (TAG_CACHEKEY, headers, (CACHEKEY_SEGMENT => proj,))
end

function encode_composite!(enc::DigestEncoder, (tag, headers, children), path::ValuePath)
    feed_u8!(enc, tag)
    for header in headers
        feed_utf8!(enc, header)
    end
    feed_u64!(enc, length(children))
    for (segment, child) in children
        segment isa Union{Symbol, String} && feed_utf8!(enc, String(segment))
        encode!(enc, child, ValuePath(path, segment))
    end
    return nothing
end

#
# 4. Policy
#

function encode!(enc::DigestEncoder, x, path::ValuePath)
    x isa Leaf && return encode_leaf!(enc, x)
    x isa Array && is_dense_eltype(eltype(x)) && return encode_dense!(enc, x)
    # Immutable built-in containers cannot contain themselves; mutable
    # containers and projections can.
    x isa Union{Tuple, NamedTuple, Complex} &&
        return encode_composite!(enc, composite(x, path), path)
    x in enc.active &&
        throw(unsupported(path, "cycle detected while encoding $(typeof(x))"))
    push!(enc.active, x)
    try
        encode_composite!(enc, composite(x, path), path)
    finally
        delete!(enc.active, x)
    end
    return nothing
end

#
# Call envelope
#

function encode_argument!(enc::DigestEncoder, name, val)
    name_str = name isa Symbol ? String(name) : String(name::AbstractString)
    feed_utf8!(enc, name_str)
    encode!(enc, val, ValuePath(Symbol(name_str)))
    return nothing
end

function encode_bound_args!(enc::DigestEncoder, bound_args::NamedTuple)
    feed_u64!(enc, length(bound_args))
    for (name, val) in pairs(bound_args)
        encode_argument!(enc, name, val)
    end
    return nothing
end

function encode_bound_args!(enc::DigestEncoder, bound_args::Union{Tuple, AbstractVector})
    feed_u64!(enc, length(bound_args))
    for item in bound_args
        item isa Pair ||
            throw(ArgumentError("bound_args elements must be name => value pairs"))
        encode_argument!(enc, item.first, item.second)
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
