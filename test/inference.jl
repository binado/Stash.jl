using Stash
using Test

const _INFERENCE_ROOT = mktempdir()

module InferenceTestMod
    using Stash
    using ..Main: _INFERENCE_ROOT

    const EXEC_COUNT = Ref(0)

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_concrete") version = "1" function inf_concrete(x::Int; scale::Int = 2)
        EXEC_COUNT[] += 1
        return (val = x * scale, tag = "ok")
    end

    function unc_concrete(x::Int; scale::Int = 2)
        return (val = x * scale, tag = "ok")
    end

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_union") version = "1" function inf_union(x::Int)
        EXEC_COUNT[] += 1
        return x > 0 ? x : "nonpositive"
    end

    function unc_union(x::Int)
        return x > 0 ? x : "nonpositive"
    end

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_any") version = "1" function inf_any(x)
        EXEC_COUNT[] += 1
        return Ref{Any}(x)[]
    end

    function unc_any(x)
        return Ref{Any}(x)[]
    end

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_nothing") version = "1" function inf_nothing(x::Int)
        EXEC_COUNT[] += 1
        return nothing
    end

    function unc_nothing(x::Int)
        return nothing
    end

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_annotated") version = "1" function inf_annotated(x::T)::Float64 where {T <: Real}
        EXEC_COUNT[] += 1
        return x + 1
    end

    function unc_annotated(x::T)::Float64 where {T <: Real}
        return x + 1
    end

    @stash directory = joinpath(_INFERENCE_ROOT, "inf_parametric") version = "1" function inf_parametric(x::T, y::S) where {T, S}
        EXEC_COUNT[] += 1
        return (x, y)
    end

    function unc_parametric(x::T, y::S) where {T, S}
        return (x, y)
    end
end

try
    @testset "Return type inference" begin
        M = InferenceTestMod

        @testset "Concrete returns (miss, hit, refresh)" begin
            M.EXEC_COUNT[] = 0
            @test Base.return_types(M.inf_concrete, (Int,)) ==
                Base.return_types(M.unc_concrete, (Int,))
            @test Base.return_types(refresh, (typeof(M.inf_concrete), Int)) ==
                Base.return_types(M.unc_concrete, (Int,))

            # Miss
            r1 = @inferred M.inf_concrete(5)
            @test r1 == (val = 10, tag = "ok")
            @test M.EXEC_COUNT[] == 1

            # Hit
            r2 = @inferred M.inf_concrete(5)
            @test r2 == (val = 10, tag = "ok")
            @test M.EXEC_COUNT[] == 1

            # Refresh
            r3 = @inferred refresh(M.inf_concrete, 5)
            @test r3 == (val = 10, tag = "ok")
            @test M.EXEC_COUNT[] == 2

            # With keyword argument
            r4 = @inferred M.inf_concrete(5; scale = 3)
            @test r4 == (val = 15, tag = "ok")
            @test M.EXEC_COUNT[] == 3

            r5 = @inferred M.inf_concrete(5; scale = 3)
            @test r5 == (val = 15, tag = "ok")
            @test (@inferred load(M.inf_concrete, 5)) == r2
            @test (@inferred load(M.inf_concrete, 5; scale = 3)) == r5
            @test M.EXEC_COUNT[] == 3

            r6 = @inferred refresh(M.inf_concrete, 5; scale = 3)
            @test r6 == (val = 15, tag = "ok")
            @test M.EXEC_COUNT[] == 4
        end

        @testset "Small union returns (miss, hit, refresh)" begin
            expected = Base.return_types(M.unc_union, (Int,))
            @test expected == Any[Union{Int, String}]
            @test Base.return_types(M.inf_union, (Int,)) == expected
            @test Base.return_types(refresh, (typeof(M.inf_union), Int)) == expected
            @test Base.return_types(load, (typeof(M.inf_union), Int)) == expected

            M.EXEC_COUNT[] = 0
            @test M.inf_union(3) === 3
            @test M.inf_union(-1) == "nonpositive"
            @test load(M.inf_union, 3) === 3
            @test load(M.inf_union, -1) == "nonpositive"
            @test M.EXEC_COUNT[] == 2

            # Hits
            @test M.inf_union(3) === 3
            @test M.inf_union(-1) == "nonpositive"
            @test M.EXEC_COUNT[] == 2

            # Refresh
            @test refresh(M.inf_union, 3) === 3
            @test refresh(M.inf_union, -1) == "nonpositive"
            @test M.EXEC_COUNT[] == 4
        end

        @testset "Any returns (miss, hit, refresh)" begin
            expected = Base.return_types(M.unc_any, (Int,))
            @test expected == Any[Any]
            @test Base.return_types(M.inf_any, (Int,)) == expected
            @test Base.return_types(refresh, (typeof(M.inf_any), Int)) == expected

            M.EXEC_COUNT[] = 0
            @test M.inf_any(42) === 42
            @test M.EXEC_COUNT[] == 1
            @test M.inf_any(42) === 42
            @test M.EXEC_COUNT[] == 1
            @test refresh(M.inf_any, 42) === 42
            @test M.EXEC_COUNT[] == 2
        end

        @testset "Nothing returns (miss, hit, refresh)" begin
            expected = Base.return_types(M.unc_nothing, (Int,))
            @test expected == Any[Nothing]
            @test Base.return_types(M.inf_nothing, (Int,)) == expected
            @test Base.return_types(refresh, (typeof(M.inf_nothing), Int)) == expected

            M.EXEC_COUNT[] = 0
            @test @inferred(M.inf_nothing(1)) === nothing
            @test M.EXEC_COUNT[] == 1
            # Cached nothing is a hit (does not recompute)
            @test @inferred(M.inf_nothing(1)) === nothing
            @test @inferred(load(M.inf_nothing, 1)) === nothing
            @test M.EXEC_COUNT[] == 1
            @test @inferred(refresh(M.inf_nothing, 1)) === nothing
            @test M.EXEC_COUNT[] == 2
        end

        @testset "Return-type annotations (miss, hit, refresh)" begin
            expected = Base.return_types(M.unc_annotated, (Int,))
            @test expected == Any[Float64]
            @test Base.return_types(M.inf_annotated, (Int,)) == expected
            @test Base.return_types(refresh, (typeof(M.inf_annotated), Int)) == expected

            M.EXEC_COUNT[] = 0
            @test @inferred(M.inf_annotated(4)) === 5.0
            @test M.EXEC_COUNT[] == 1
            @test @inferred(M.inf_annotated(4)) === 5.0
            @test M.EXEC_COUNT[] == 1
            @test @inferred(refresh(M.inf_annotated, 4)) === 5.0
            @test M.EXEC_COUNT[] == 2
        end

        @testset "Parametric methods (miss, hit, refresh)" begin
            for (T1, T2, v1, v2) in ((Int, Float32, 2, 3.5f0), (String, Symbol, "a", :b))
                expected = Base.return_types(M.unc_parametric, (T1, T2))
                @test Base.return_types(M.inf_parametric, (T1, T2)) == expected
                @test Base.return_types(refresh, (typeof(M.inf_parametric), T1, T2)) == expected

                M.EXEC_COUNT[] = 0
                @test @inferred(M.inf_parametric(v1, v2)) === (v1, v2)
                @test M.EXEC_COUNT[] == 1
                @test @inferred(M.inf_parametric(v1, v2)) === (v1, v2)
                @test M.EXEC_COUNT[] == 1
                @test @inferred(refresh(M.inf_parametric, v1, v2)) === (v1, v2)
                @test M.EXEC_COUNT[] == 2
            end
        end
    end
finally
    rm(_INFERENCE_ROOT; recursive = true, force = true)
end
