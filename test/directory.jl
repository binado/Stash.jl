using Stash
using Test

const _DIRECTORY_ROOT = mktempdir()

# Two modules define the same computation, as if `simulate` moved between them.
for name in (:DirectoryModA, :DirectoryModB)
    @eval module $name
    using Stash
    using ..Main: _DIRECTORY_ROOT

    const EXECS = Ref(0)

    @stash directory = joinpath(_DIRECTORY_ROOT, "simulation") version = "1" function simulate(x::Int)
        EXECS[] += 1
        return 10x
    end
    end
end

# One generic function with two cached methods, plus other versions of the same directory.
module DirectoryGeneric
    using Stash
    using ..Main: _DIRECTORY_ROOT

    const DIR = joinpath(_DIRECTORY_ROOT, "generic")

    @stash directory = DIR version = "1" function g end
    @stash g(x::Int) = x + 1
    @stash g(x::String) = x * "!"

    @stash directory = DIR version = "2" h(x::Int) = x + 2
    @stash directory = DIR version = "1" h_v1(x::Int) = x + 2
end

module DirectoryDefaults
    using Stash

    @stash first_default(x) = x
    @stash second_default(x) = x
end

@testset "Directory identifies the computation" begin
    A, B = DirectoryModA, DirectoryModB

    @testset "Moving a function keeps its entries" begin
        @test A.simulate(2) == 20
        @test A.EXECS[] == 1

        @test B.EXECS[] == 0
        @test B.simulate(2) == 20
        @test B.EXECS[] == 0
        @test (@from_cache B.simulate(2)) == 20
        @test Stash.cachepath(A.simulate, 2) == Stash.cachepath(B.simulate, 2)

        # The layout is `<directory>/<version>/<digest>/metadata.json`.
        path = Stash.cachepath(A.simulate, 2)
        digest = basename(dirname(path))
        @test path == joinpath(_DIRECTORY_ROOT, "simulation", "1", digest, "metadata.json")
        @test isfile(path)
    end

    @testset "Version selects a subdirectory, not the digest" begin
        G = DirectoryGeneric
        path_v1 = Stash.cachepath(G.h_v1, 1)
        path_v2 = Stash.cachepath(G.h, 1)
        @test basename(dirname(path_v1)) == basename(dirname(path_v2))
        @test dirname(dirname(path_v1)) != dirname(dirname(path_v2))
        @test basename(dirname(dirname(path_v2))) == "2"

        @test !Stash.exists(G.h, 1)
        @test G.h(1) == 3
        @test Stash.exists(G.h, 1)
        @test !Stash.exists(G.h_v1, 1)
    end

    @testset "Default directories isolate unrelated functions" begin
        mktempdir() do dir
            cd(dir) do
                D = DirectoryDefaults
                cfg1 = Stash.cache_config(D.first_default)
                cfg2 = Stash.cache_config(D.second_default)
                @test cfg1.directory == joinpath(".stash", "$(D).first_default")
                @test cfg2.directory == joinpath(".stash", "$(D).second_default")

                @test D.first_default(1) == 1
                @test Stash.exists(D.first_default, 1)
                @test !Stash.exists(D.second_default, 1)
                @test Stash.cache_info(D.second_default) == Stash.CacheInfo(0, 0)
                @test startswith(Stash.cachepath(D.first_default, 1), joinpath(realpath(dir), ".stash"))
            end
        end
    end

    @testset "Management shares the directory across methods and spares other versions" begin
        G = DirectoryGeneric
        @test G.g(1) == 2
        @test G.g("a") == "a!"
        @test Stash.cache_info(G.g).entries == 2
        @test (@from_cache G.g(1)) == 2
        @test (@from_cache G.g("a")) == "a!"

        @test Stash.cachepath(G.g, 1) != Stash.cachepath(G.g, "a")
        @test dirname(dirname(Stash.cachepath(G.g, 1))) == dirname(dirname(Stash.cachepath(G.g, "a")))

        @test Stash.invalidate!(G.g, 1)
        @test !Stash.exists(G.g, 1)
        @test Stash.exists(G.g, "a")
        @test_throws Stash.CacheMissError Stash.load(G.g, 1)

        @test G.g(1) == 2
        @test Stash.cache_info(G.h).entries == 1
        Stash.clear!(G.g)
        @test Stash.cache_info(G.g) == Stash.CacheInfo(0, 0)
        @test Stash.cache_info(G.h).entries == 1
        @test Stash.exists(G.h, 1)
        @test Stash.refresh(G.g, 1) == 2
        @test Stash.exists(G.g, 1)
    end
end
