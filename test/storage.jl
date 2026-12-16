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

import JSON

read_sidecar(path) = JSON.parsefile(path)
payload_for(path) = joinpath(dirname(path), read_sidecar(path)["payload"])
entry_size(path) = Int64(filesize(path) + filesize(payload_for(path)))
entry_digest(path) = basename(dirname(path))

function sign_sidecar!(meta)
    fields = fieldnames(Stash.SnapshotMetadata)[1:(end - 1)]
    meta["metadata_checksum"] = Stash.metadata_checksum((meta[String(key)] for key in fields)...)
    return meta
end

@testset "Storage snapshots" begin
    digest_a = "0"^64
    digest_b = "1"^64

    @testset "Plain JLD2 and typed JSON round-trip" begin
        mktempdir() do dir
            for (i, val) in enumerate(
                    (
                        42, 3.5, "hello", nothing, [1.0, 2.0, 3.0], (a = 1, b = "x"),
                        Dict("k" => 7), StorageSampleStruct(5, [1.5, 2.5]), HookSuccessValue(9),
                    )
                )
                path = joinpath(dir, "entry_$i", "metadata.json")
                Stash.write_snapshot(path, digest_a, val)

                payload = payload_for(path)
                @test isfile(payload)
                @test JLD2.load(payload) == Dict("result" => val)
                plain_jld2 = joinpath(dir, "plain.jld2")
                JLD2.jldsave(plain_jld2; result = val)
                # The payload has the same size as ordinary JLD2, with no trailer.
                @test filesize(payload) == filesize(plain_jld2)

                meta = JSON.parse(read(path), Stash.SnapshotMetadata)
                @test meta.format_version === 2
                @test meta.argument_digest == digest_a
                @test meta.result_type == string(typeof(val))
                @test meta.stash_version == string(pkgversion(Stash))
                @test meta.jld2_version == string(pkgversion(JLD2))
                @test meta.julia_version == string(VERSION)
                @test meta.payload_checksum == bytes2hex(open(SHA.sha256, payload))
                @test !isempty(meta.metadata_checksum)

                restored = Stash.read_snapshot(path, digest_a, typeof(val))
                @test restored == val
                @test typeof(restored) === typeof(val)
            end

            path = joinpath(dir, "fresh_vec", "metadata.json")
            Stash.write_snapshot(path, digest_a, [10, 20])
            r1 = Stash.read_snapshot(path, digest_a, Vector{Int})
            r1[1] = 999
            @test Stash.read_snapshot(path, digest_a, Vector{Int}) == [10, 20]
        end
    end

    @testset "Forbidden top-level results" begin
        mktempdir() do dir
            path = joinpath(dir, "invalid", "metadata.json")
            for val in (sin, x -> x + 1, Ptr{Cvoid}(0), IOBuffer(), Task(() -> 1), Stash)
                @test_throws Stash.ValueTypeError Stash.write_snapshot(path, digest_a, val)
                @test !ispath(dirname(path))
            end
        end
    end

    @testset "Payload corruption and truncation" begin
        mktempdir() do dir
            path = joinpath(dir, "metadata.json")
            Stash.write_snapshot(path, digest_a, [1, 2, 3])
            payload = payload_for(path)
            good_bytes = read(payload)
            flipped = copy(good_bytes)
            flipped[10] ⊻= 0x01
            for bad_bytes in (flipped, UInt8[], good_bytes[1:(end - 10)])
                write(payload, bad_bytes)
                err = try
                    Stash.read_snapshot(path, digest_a, Vector{Int})
                catch e
                    e
                end
                @test err isa Stash.DigestMismatchError
                @test err.check === :checksum
                @test err.path == payload
            end

            # A correct checksum cannot make a malformed JLD2 payload usable.
            write(payload, "not a valid JLD2 payload")
            meta = read_sidecar(path)
            meta["payload_checksum"] = bytes2hex(open(SHA.sha256, payload))
            JSON.json(path, sign_sidecar!(meta))
            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)

            JLD2.jldsave(payload; other_dataset = 1)
            meta["payload_checksum"] = bytes2hex(open(SHA.sha256, payload))
            JSON.json(path, sign_sidecar!(meta))
            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)

            rm(payload)
            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)
        end
    end

    @testset "Metadata checks precede restoration hooks" begin
        mktempdir() do dir
            path = joinpath(dir, "metadata.json")
            Stash.write_snapshot(path, digest_a, HookFailValue(1))
            good = read_sidecar(path)

            err = try
                Stash.read_snapshot(path, digest_b, HookFailValue)
            catch e
                e
            end
            @test err == Stash.DigestMismatchError(:argument_digest, path, digest_b, digest_a)

            for version in (1, 3, true, 2.0, "2")
                meta = copy(good)
                meta["format_version"] = version
                JSON.json(path, meta)
                @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)
            end

            for key in keys(good)
                meta = copy(good)
                delete!(meta, key)
                JSON.json(path, meta)
                @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)
            end

            for key in setdiff(keys(good), ["format_version"])
                meta = copy(good)
                meta[key] = 123
                JSON.json(path, meta)
                @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)
            end

            write(path, "{truncated")
            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)

            meta = copy(good)
            meta["julia_version"] = "1.0.0-old"
            JSON.json(path, meta)
            err = try
                Stash.read_snapshot(path, digest_a)
            catch e
                e
            end
            @test err isa Stash.DigestMismatchError
            @test err.check === :metadata_checksum

            meta = copy(good)
            meta["payload"] = "../outside.jld2"
            JSON.json(path, sign_sidecar!(meta))
            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a)
        end
    end

    @testset "Diagnostic fields and incompatible types" begin
        mktempdir() do dir
            path = joinpath(dir, "metadata.json")
            Stash.write_snapshot(path, digest_a, 42)
            meta = read_sidecar(path)
            for key in ("stash_version", "jld2_version", "julia_version")
                meta[key] = "0.0.1-old"
            end
            meta["result_type"] = "var\"workspace#3\".Foo"
            JSON.json(path, sign_sidecar!(meta))
            @test Stash.read_snapshot(path, digest_a, Int) === 42

            @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a, Float64)
            soft = Stash.read_snapshot(path, digest_a, Float64; strict = false)
            @test soft isa Stash.Unrestorable
            @test soft.error.path == payload_for(path)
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
                path = joinpath(dir, "standin_$name", "metadata.json")
                Stash.write_snapshot(path, digest_a, val)
                @test_throws Stash.StorageFormatError Stash.read_snapshot(path, digest_a, Any)
                @test Stash.read_snapshot(path, digest_a, Any; strict = false) isa Stash.Unrestorable
            end
        end
    end

    @testset "Restoration hook failures propagate" begin
        mktempdir() do dir
            path = joinpath(dir, "metadata.json")
            Stash.write_snapshot(path, digest_a, HookFailValue(7))
            @test_throws HookFailureError Stash.read_snapshot(path, digest_a, HookFailValue)
        end
    end
end
