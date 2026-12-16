using Aqua
using JET
using Stash
using Test

@testset "Stash" begin
    @test isdefined(Stash, :Stash)

    @testset "Exports and qualified symbols" begin
        public_names = Set(
            [
                :cachekey,
                :CacheInfo,
                :StashError,
                :CacheMissError,
                :ValueTypeError,
                :StorageFormatError,
                :DigestMismatchError,
            ]
        )
        expected_exports = Set(
            [
                :Stash,
                Symbol("@stash"),
                Symbol("@from_cache"),
                :load,
                :refresh,
                :exists,
                :cachepath,
                :invalidate!,
                :cache_info,
                :clear!,
            ]
        )
        @test Set(names(Stash)) ==
            union(expected_exports, public_names)
        @test Set(filter(n -> Base.isexported(Stash, n), names(Stash))) == expected_exports
        @test all(n -> Base.ispublic(Stash, n), public_names)

        @test isdefined(Stash, :CacheInfo)
        @test fieldnames(Stash.CacheInfo) == (:entries, :size_bytes)
        @test fieldtypes(Stash.CacheInfo) == (Int, Int64)

        @test isdefined(Stash, :cachekey)
        @test !Base.isexported(Stash, :CacheInfo)
        @test !Base.isexported(Stash, :cachekey)
        @test !Base.isexported(Stash, :StashError)
    end

    @testset "Exceptions" begin
        @test Stash.StashError <: Exception
        @test isabstracttype(Stash.StashError)

        @test Stash.CacheMissError <: Stash.StashError
        @test fieldnames(Stash.CacheMissError) == (:path,)
        @test fieldtypes(Stash.CacheMissError) == (String,)
        @test occursin("/tmp/entry.jld2", sprint(showerror, Stash.CacheMissError("/tmp/entry.jld2")))

        @test Stash.ValueTypeError <: Stash.StashError
        @test fieldnames(Stash.ValueTypeError) == (:path, :message)
        @test fieldtypes(Stash.ValueTypeError) == (String, String)

        @test Stash.StorageFormatError <: Stash.StashError
        @test fieldnames(Stash.StorageFormatError) == (:path, :message)
        @test fieldtypes(Stash.StorageFormatError) == (String, String)

        @test Stash.DigestMismatchError <: Stash.StashError
        @test fieldnames(Stash.DigestMismatchError) ==
            (:check, :path, :expected, :actual)
        @test fieldtypes(Stash.DigestMismatchError) ==
            (Symbol, String, String, String)

        vte = Stash.ValueTypeError("x.grid", "unsupported type")
        vte_msg = sprint(showerror, vte)
        @test occursin("x.grid", vte_msg)
        @test occursin("unsupported type", vte_msg)

        sfe = Stash.StorageFormatError("/tmp/entry.jld2", "truncated file")
        sfe_msg = sprint(showerror, sfe)
        @test occursin("/tmp/entry.jld2", sfe_msg)
        @test occursin("truncated file", sfe_msg)

        for check in (:checksum, :metadata_checksum, :argument_digest)
            dme = Stash.DigestMismatchError(check, "/tmp/entry.jld2", "aaaa", "bbbb")
            dme_msg = sprint(showerror, dme)
            @test occursin(string(check), dme_msg)
            @test occursin("/tmp/entry.jld2", dme_msg)
            @test occursin("aaaa", dme_msg)
            @test occursin("bbbb", dme_msg)
        end
    end

    @testset "Configuration validation" begin
        cfg = Stash.validate_config(".stash", "MyMod.fit", "1")
        @test cfg == Stash.CacheConfig(".stash", "MyMod.fit", "1")

        @test_throws ArgumentError Stash.validate_config("", "ns", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", ".", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "..", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "a/b", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "a\\b", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "a\0b", "1")
        @test_throws ArgumentError Stash.validate_config(".stash", "ns", "")
        @test_throws ArgumentError Stash.validate_config(".stash", "ns", "..")
        @test_throws ArgumentError Stash.validate_config(".stash", "ns", "1/2")

        mod = Module(:InvalidConfigTests)
        Core.eval(mod, :(using Stash))
        for option in (
                :(@stash directory = 1 invalid_directory(x) = x),
                :(@stash namespace = 1 invalid_namespace(x) = x),
                :(@stash namespace = nothing invalid_null_namespace(x) = x),
                :(@stash version = 1 invalid_version(x) = x),
                :(@stash namespace = nothing function invalid_declaration_namespace end),
                :(@stash version = 1 function invalid_declaration_version end),
            )
            @test_throws ArgumentError Core.eval(mod, option)
        end
    end

    include("golden_digests.jl")
    include("binding.jl")
    include("storage.jl")
    include("atomic.jl")
    include("digest.jl")
    include("management.jl")
    include("calls.jl")
    include("inference.jl")
    include("processes.jl")

    @testset "Package hygiene (Aqua)" begin
        Aqua.test_all(Stash)
    end

    @testset "Static analysis (JET)" begin
        JET.test_package(Stash; target_modules = (Stash,))
    end
end
