import JLD2
using SHA
using Stash
using Test

struct StorageSampleStruct
    a::Int
    b::Vector{Float64}
end

Base.:(==)(x::StorageSampleStruct, y::StorageSampleStruct) = x.a == y.a && x.b == y.b

struct HookSuccessValue
    x::Int
end

struct HookSuccessWire
    x::Int
end

JLD2.writeas(::Type{HookSuccessValue}) = HookSuccessWire
JLD2.wconvert(::Type{HookSuccessWire}, v::HookSuccessValue) = HookSuccessWire(v.x)
JLD2.rconvert(::Type{HookSuccessValue}, w::HookSuccessWire) = HookSuccessValue(w.x)

struct HookFailureError <: Exception
    detail::String
end

struct HookFailValue
    x::Int
end

struct HookFailWire
    x::Int
end

JLD2.writeas(::Type{HookFailValue}) = HookFailWire
JLD2.wconvert(::Type{HookFailWire}, v::HookFailValue) = HookFailWire(v.x)
JLD2.rconvert(::Type{HookFailValue}, ::HookFailWire) =
    throw(HookFailureError("restoration hook exploded"))

const FIXTURE_DIAGNOSTICS = (
    "stash_version" => "0.0.1-old",
    "jld2_version" => "0.0.1-old",
    "julia_version" => "1.0.0-old",
)

function write_signed_fixture(f::Function, path::AbstractString; diagnostics = FIXTURE_DIAGNOSTICS)
    JLD2.jldopen(path, "w") do file
        for (key, value) in diagnostics
            file[key] = value
        end
        f(file)
        return nothing
    end
    checksum = open(SHA.sha256, path, "r")
    open(path, "a") do io
        write(io, checksum)
        return nothing
    end
    return path
end

@testset "Storage snapshots" begin
    digest_a = "0"^64
    digest_b = "1"^64

    @testset "Write, direct JLD2.load, and read_snapshot round-trip" begin
        mktempdir() do dir
            for (idx, (val, ret_type)) in enumerate(
                    [
                        (42, Int),
                        (3.5, Float64),
                        ("hello", String),
                        (nothing, Nothing),
                        ([1.0, 2.0, 3.0], Vector{Float64}),
                        ((a = 1, b = "x"), NamedTuple{(:a, :b), Tuple{Int, String}}),
                        (Dict("k" => 7), Dict{String, Int}),
                        (StorageSampleStruct(5, [1.5, 2.5]), StorageSampleStruct),
                        (HookSuccessValue(9), HookSuccessValue),
                    ]
                )
                path = joinpath(dir, "entry_$idx.jld2")
                Stash.write_snapshot(path, digest_a, val)

                loaded = JLD2.load(path)
                @test loaded["format_version"] === 1
                @test loaded["argument_digest"] == digest_a
                @test loaded["result_type"] == string(typeof(val))
                @test loaded["result"] == val
                @test loaded["stash_version"] isa String && !isempty(loaded["stash_version"])
                @test loaded["jld2_version"] isa String && !isempty(loaded["jld2_version"])
                @test loaded["julia_version"] == string(VERSION)

                restored = Stash.read_snapshot(path, digest_a, ret_type)
                @test restored == val
                @test typeof(restored) === typeof(val)
            end

            # Each hit restores a fresh result.
            vec_path = joinpath(dir, "fresh_vec.jld2")
            Stash.write_snapshot(vec_path, digest_a, [10, 20])
            r1 = Stash.read_snapshot(vec_path, digest_a, Vector{Int})
            r1[1] = 999
            r2 = Stash.read_snapshot(vec_path, digest_a, Vector{Int})
            @test r2 == [10, 20]

            # Diagnostic versions do not invalidate entries.
            diag_path = joinpath(dir, "diag_mismatch.jld2")
            write_signed_fixture(diag_path) do f
                f["format_version"] = 1
                f["argument_digest"] = digest_a
                f["result_type"] = string(Int)
                f["result"] = 123
            end
            @test Stash.read_snapshot(diag_path, digest_a, Int) === 123
        end
    end

    @testset "Forbidden top-level results" begin
        mktempdir() do dir
            forbidden = Any[
                sin,
                x -> x + 1,
                Ptr{Cvoid}(0),
                IOBuffer(),
                Task(() -> 1),
                Stash,
            ]
            for (idx, val) in enumerate(forbidden)
                path = joinpath(dir, "forbidden_$idx.jld2")
                err = try
                    Stash.write_snapshot(path, digest_a, val)
                    nothing
                catch e
                    e
                end
                @test err isa Stash.ValueTypeError
                @test !ispath(path)
            end
        end
    end

    @testset "Bit flips and truncation" begin
        mktempdir() do dir
            good_path = joinpath(dir, "good.jld2")
            Stash.write_snapshot(good_path, digest_a, [1, 2, 3])
            good_bytes = read(good_path)

            # Bit flip in JLD2 payload.
            flip_payload_path = joinpath(dir, "flip_payload.jld2")
            bad_payload = copy(good_bytes)
            bad_payload[10] ⊻= 0x01
            write(flip_payload_path, bad_payload)
            err_payload = try
                Stash.read_snapshot(flip_payload_path, digest_a, Vector{Int})
                nothing
            catch e
                e
            end
            @test err_payload isa Stash.DigestMismatchError
            @test err_payload.check === :checksum
            @test err_payload.path == flip_payload_path

            # Bit flip in 32-byte trailer.
            flip_trailer_path = joinpath(dir, "flip_trailer.jld2")
            bad_trailer = copy(good_bytes)
            bad_trailer[end] ⊻= 0x80
            write(flip_trailer_path, bad_trailer)
            err_trailer = try
                Stash.read_snapshot(flip_trailer_path, digest_a, Vector{Int})
                nothing
            catch e
                e
            end
            @test err_trailer isa Stash.DigestMismatchError
            @test err_trailer.check === :checksum
            @test err_trailer.path == flip_trailer_path

            # Empty and <= 32-byte files -> StorageFormatError.
            for len in (0, 16, 32)
                short_path = joinpath(dir, "short_$len.jld2")
                write(short_path, zeros(UInt8, len))
                err_short = try
                    Stash.read_snapshot(short_path, digest_a, Any)
                    nothing
                catch e
                    e
                end
                @test err_short isa Stash.StorageFormatError
                @test err_short.path == short_path
            end

            # Truncated valid snapshot (> 32 bytes) -> checksum mismatch.
            trunc_path = joinpath(dir, "trunc.jld2")
            write(trunc_path, good_bytes[1:(end - 10)])
            err_trunc = try
                Stash.read_snapshot(trunc_path, digest_a, Vector{Int})
                nothing
            catch e
                e
            end
            @test err_trunc isa Stash.DigestMismatchError
            @test err_trunc.check === :checksum

            # Re-signed garbage payload -> StorageFormatError.
            garbage_path = joinpath(dir, "garbage_signed.jld2")
            garbage_payload = Vector{UInt8}(b"not a valid jld2 payload at all")
            write(garbage_path, garbage_payload)
            open(garbage_path, "a") do io
                write(io, SHA.sha256(garbage_payload))
            end
            err_garbage = try
                Stash.read_snapshot(garbage_path, digest_a, Any)
                nothing
            catch e
                e
            end
            @test err_garbage isa Stash.StorageFormatError
            @test err_garbage.path == garbage_path
        end
    end

    @testset "Swapped digests and metadata order" begin
        mktempdir() do dir
            path = joinpath(dir, "swapped.jld2")
            Stash.write_snapshot(path, digest_a, 99)

            err = try
                Stash.read_snapshot(path, digest_b, Int)
                nothing
            catch e
                e
            end
            @test err isa Stash.DigestMismatchError
            @test err.check === :argument_digest
            @test err.path == path
            @test err.expected == digest_b
            @test err.actual == digest_a

            # Verify argument_digest is checked before accessing `result`.
            hook_digest_path = joinpath(dir, "hook_before_digest.jld2")
            write_signed_fixture(hook_digest_path) do f
                f["format_version"] = 1
                f["argument_digest"] = digest_a
                f["result_type"] = string(HookFailValue)
                f["result"] = HookFailValue(1)
            end
            err_hook_digest = try
                Stash.read_snapshot(hook_digest_path, digest_b, HookFailValue)
                nothing
            catch e
                e
            end
            @test err_hook_digest isa Stash.DigestMismatchError
            @test err_hook_digest.check === :argument_digest

            # Verify format_version is checked before accessing `result`.
            hook_ver_path = joinpath(dir, "hook_before_ver.jld2")
            write_signed_fixture(hook_ver_path) do f
                f["format_version"] = 2
                f["argument_digest"] = digest_a
                f["result_type"] = string(HookFailValue)
                f["result"] = HookFailValue(1)
            end
            err_hook_ver = try
                Stash.read_snapshot(hook_ver_path, digest_a, HookFailValue)
                nothing
            catch e
                e
            end
            @test err_hook_ver isa Stash.StorageFormatError
        end
    end

    @testset "Malformed metadata (re-signed inner fixtures)" begin
        mktempdir() do dir
            cases = [
                (
                    "missing_format_version", f -> begin
                        f["argument_digest"] = digest_a
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "unsupported_format_version_2", f -> begin
                        f["format_version"] = 2
                        f["argument_digest"] = digest_a
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "unsupported_format_version_bool", f -> begin
                        f["format_version"] = true
                        f["argument_digest"] = digest_a
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "unsupported_format_version_str", f -> begin
                        f["format_version"] = "1"
                        f["argument_digest"] = digest_a
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "missing_argument_digest", f -> begin
                        f["format_version"] = 1
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "nonstring_argument_digest", f -> begin
                        f["format_version"] = 1
                        f["argument_digest"] = 123
                        f["result_type"] = "Int64"
                        f["result"] = 1
                    end,
                ),
                (
                    "missing_result_type", f -> begin
                        f["format_version"] = 1
                        f["argument_digest"] = digest_a
                        f["result"] = 1
                    end,
                ),
                (
                    "nonstring_result_type", f -> begin
                        f["format_version"] = 1
                        f["argument_digest"] = digest_a
                        f["result_type"] = 123
                        f["result"] = 1
                    end,
                ),
                (
                    "missing_result", f -> begin
                        f["format_version"] = 1
                        f["argument_digest"] = digest_a
                        f["result_type"] = "Int64"
                    end,
                ),
            ]

            for (name, builder) in cases
                path = joinpath(dir, "$name.jld2")
                write_signed_fixture(builder, path)
                err = try
                    Stash.read_snapshot(path, digest_a, Any)
                    nothing
                catch e
                    e
                end
                @test err isa Stash.StorageFormatError
                @test err.path == path
            end
        end
    end

    @testset "Missing and malformed diagnostic metadata" begin
        mktempdir() do dir
            for (key, _) in FIXTURE_DIAGNOSTICS, invalid in (nothing, 123)
                diagnostics = filter(field -> first(field) != key, FIXTURE_DIAGNOSTICS)
                path = joinpath(dir, "invalid_$key.jld2")
                write_signed_fixture(path; diagnostics) do f
                    f["format_version"] = 1
                    f["argument_digest"] = digest_a
                    f["result_type"] = string(HookFailValue)
                    f["result"] = HookFailValue(1)
                    invalid === nothing || (f[key] = invalid)
                end
                problem = invalid === nothing ? "missing required metadata" : "malformed"
                err = try
                    Stash.read_snapshot(path, digest_a)
                    nothing
                catch e
                    e
                end
                @test err isa Stash.StorageFormatError
                @test err.path == path
                @test occursin(problem, err.message) && occursin(key, err.message)
            end
        end
    end

    @testset "Incompatible types (re-signed inner fixtures)" begin
        mktempdir() do dir
            # The stored result_type string is informational: JLD2 rebuilds the
            # concrete type, so a different module prefix (e.g. Pluto vs script)
            # must not invalidate the entry.
            type_str_path = joinpath(dir, "type_str_differs.jld2")
            write_signed_fixture(type_str_path) do f
                f["format_version"] = 1
                f["argument_digest"] = digest_a
                f["result_type"] = "var\"workspace#3\".Foo"
                f["result"] = 42
            end
            @test Stash.read_snapshot(type_str_path, digest_a, Int) === 42

            # Value outside inferred return type.
            inferred_path = joinpath(dir, "inferred_mismatch.jld2")
            Stash.write_snapshot(inferred_path, digest_a, 42)
            err2 = try
                Stash.read_snapshot(inferred_path, digest_a, Float64)
                nothing
            catch e
                e
            end
            @test err2 isa Stash.StorageFormatError
            @test err2.path == inferred_path
            @test occursin("version", lowercase(err2.message))

            # Non-strict readers report the same problem without throwing.
            soft = Stash.read_snapshot(inferred_path, digest_a, Float64; strict = false)
            @test soft isa Stash.Unrestorable
            @test soft.error.path == inferred_path
        end
    end

    @testset "Reconstructed stand-ins" begin
        mktempdir() do dir
            ephemeral_mod = Module(:EphemeralStorageTestMod)
            Core.eval(
                ephemeral_mod, :(
                    struct EphemeralStatic
                        x::Int
                    end
                )
            )
            Core.eval(
                ephemeral_mod, :(
                    mutable struct EphemeralMutable
                        x::Int
                    end
                )
            )

            static_val = Core.eval(ephemeral_mod, :(EphemeralStatic(11)))
            mutable_val = Core.eval(ephemeral_mod, :(EphemeralMutable(22)))

            for (name, val) in (("static", static_val), ("mutable", mutable_val))
                path = joinpath(dir, "standin_$name.jld2")
                Stash.write_snapshot(path, digest_a, val)
                err = try
                    Stash.read_snapshot(path, digest_a, Any)
                    nothing
                catch e
                    e
                end
                @test err isa Stash.StorageFormatError
                @test err.path == path
                @test occursin("version", lowercase(err.message))

                soft = Stash.read_snapshot(path, digest_a, Any; strict = false)
                @test soft isa Stash.Unrestorable
            end
        end
    end

    @testset "Restoration hook failures propagate" begin
        mktempdir() do dir
            path = joinpath(dir, "hook_fail.jld2")
            Stash.write_snapshot(path, digest_a, HookFailValue(7))
            err = try
                Stash.read_snapshot(path, digest_a, HookFailValue)
                nothing
            catch e
                e
            end
            @test err isa HookFailureError
            @test err.detail == "restoration hook exploded"
        end
    end
end
