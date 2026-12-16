using Random
using Stash
using Test

module DigestFixturesA
    using Random: MersenneTwister
    using Stash

    const ROOT = mktempdir()
    @stash directory = ROOT namespace = "first_is_signed" first_is_signed(v) = first(v) isa Int8

    struct Point
        x::Int
        y::Int
    end

    Stash.cachekey(p::Point) = (p.x, p.y)

    struct Box{T}
        val::Int
    end

    Stash.cachekey(b::Box) = (b.val,)

    mutable struct MutableBox
        val::Int
    end

    Stash.cachekey(b::MutableBox) = (b.val,)

    mutable struct Node
        next::Any
    end

    Stash.cachekey(n::Node) = (n.next,)

    struct CycleA
        x::Int
    end

    struct CycleB
        x::Int
    end

    Stash.cachekey(a::CycleA) = CycleB(a.x)
    Stash.cachekey(b::CycleB) = CycleA(b.x)

    struct SelfProj
        x::Int
    end

    Stash.cachekey(s::SelfProj) = SelfProj(s.x)

    struct BadGrid
        lo::Float64
    end

    Stash.cachekey(g::BadGrid) = (g.lo, sin)

    struct DictWrap
        d::Dict{String, Any}
    end

    Stash.cachekey(w::DictWrap) = w.d

    struct NTWrap
        nt::NamedTuple
    end

    Stash.cachekey(w::NTWrap) = w.nt

    struct CountingProjection
        calls::Base.RefValue{Int}
    end

    function Stash.cachekey(p::CountingProjection)
        p.calls[] += 1
        return (Int8[1, 2],)
    end

    Stash.cachekey(::typeof(sin)) = "sin"
    Stash.cachekey(::MersenneTwister) = "rng"
    Stash.cachekey(r::UnitRange{Int}) = collect(r)
end

module DigestFixturesB
    using Stash

    struct Point
        x::Int
        y::Int
    end

    Stash.cachekey(p::Point) = (p.x, p.y)
end

# Built-in encoder must take precedence over this method.
Stash.cachekey(::Int128) = "pirated-int128"

@testset "Collections and cachekey projections" begin
    digest_of(v) = Stash.call_digest(Stash.CacheConfig(".stash", "ns", "1"), "f(x)", ((:x, v),))

    function catch_vte(v)
        return try
            digest_of(v)
            nothing
        catch e
            e
        end
    end

    @testset "Shape and container distinctions" begin
        v1 = Float64[1.0, 2.0]
        m21 = reshape(v1, 2, 1)
        m12 = reshape(v1, 1, 2)
        a3 = reshape(v1, 2, 1, 1)
        a0 = fill(1.0)
        shapes = Any[v1, m21, m12, a3, a0, (1.0, 2.0), (a = 1.0, b = 2.0)]
        @test length(unique(digest_of.(shapes))) == length(shapes)

        # NamedTuple field order matters
        @test digest_of((a = 1, b = 2)) != digest_of((b = 2, a = 1))

        # Concrete container element types matter
        @test digest_of(Int[1, 2]) != digest_of(Any[1, 2])
        @test digest_of(Int[1, 2]) != digest_of(Real[1, 2])
        @test digest_of(Dict{String, Int}("a" => 1)) != digest_of(Dict{String, Any}("a" => 1))
    end

    @testset "Empty values" begin
        empties = Any[
            (),
            (;),
            Int[],
            Float64[],
            Any[],
            String[],
            zeros(Float64, 0, 3),
            zeros(Float64, 3, 0),
            Dict{String, Int}(),
            Dict{String, Any}(),
        ]
        @test length(unique(digest_of.(empties))) == length(empties)
    end

    @testset "Dense numeric arrays" begin
        dense_samples = Any[
            Bool[true, false],
            Int8[1, -2],
            Int16[1, -2],
            Int32[1, -2],
            Int64[1, -2],
            Int128[1, -2],
            UInt8[1, 2],
            UInt16[1, 2],
            UInt32[1, 2],
            UInt64[1, 2],
            UInt128[1, 2],
            Float16[1.0, -2.0],
            Float32[1.0f0, -2.0f0],
            Float64[1.0, -2.0],
            Complex{Int64}[Complex(1, 2)],
            Complex{Float32}[Complex(1.0f0, 2.0f0)],
            Complex{Float64}[Complex(1.0, 2.0)],
        ]
        @test length(unique(digest_of.(dense_samples))) == length(dense_samples)

        # Column-major order sensitivity
        @test digest_of([1 2; 3 4]) != digest_of([1 3; 2 4])

        # Signed zero and canonical NaNs inside dense arrays
        @test digest_of(Float64[-0.0, 1.0]) != digest_of(Float64[0.0, 1.0])
        @test digest_of(Complex{Float64}[Complex(-0.0, 0.0)]) !=
            digest_of(Complex{Float64}[Complex(0.0, 0.0)])
        @test digest_of(Float64[NaN, 1.0]) ==
            digest_of(Float64[reinterpret(Float64, 0x7ff8000000000001), 1.0])
        @test digest_of(Complex{Float64}[Complex(NaN, 1.0)]) ==
            digest_of(Complex{Float64}[Complex(-NaN, 1.0)])
        @test digest_of(Complex{Float64}[Complex(NaN, 1.0)]) !=
            digest_of(Complex{Float64}[Complex(NaN, 2.0)])
    end

    @testset "Union element types" begin
        T = Union{Int8, UInt8}
        signed = T[Int8(1)]
        unsigned = T[UInt8(1)]

        @test digest_of(signed) != digest_of(unsigned)
        @test cachepath(DigestFixturesA.first_is_signed, signed) !=
            cachepath(DigestFixturesA.first_is_signed, unsigned)
        @test DigestFixturesA.first_is_signed(signed)
        @test !DigestFixturesA.first_is_signed(unsigned)
        @test_throws Stash.ValueTypeError digest_of(reshape(signed, 1, 1))

        C = Complex{T}
        @test digest_of(C[C(Int8(1), Int8(2))]) != digest_of(C[C(UInt8(1), UInt8(2))])
    end

    @testset "Mutation" begin
        vec = [1, 2, 3]
        d0 = digest_of(vec)
        vec[2] = 99
        @test digest_of(vec) != d0
        vec[2] = 2
        @test digest_of(vec) == d0

        dict = Dict("a" => 1, "b" => 2)
        dd0 = digest_of(dict)
        dict["c"] = 3
        @test digest_of(dict) != dd0
        delete!(dict, "c")
        @test digest_of(dict) == dd0

        mb = DigestFixturesA.MutableBox(10)
        dm0 = digest_of(mb)
        mb.val = 20
        @test digest_of(mb) != dm0
        mb.val = 10
        @test digest_of(mb) == dm0
    end

    @testset "Dictionary order" begin
        d1 = Dict{String, Int}()
        d1["a"] = 1
        d1["b"] = 2
        d1["c"] = 3

        d2 = Dict{String, Int}()
        d2["c"] = 3
        d2["a"] = 1
        d2["b"] = 2

        @test digest_of(d1) == digest_of(d2)
    end

    @testset "Projection identity and built-in precedence" begin
        # Different modules with identical projection must differ
        @test digest_of(DigestFixturesA.Point(1, 2)) !=
            digest_of(DigestFixturesB.Point(1, 2))

        # Different type parameters with identical projection must differ
        @test digest_of(DigestFixturesA.Box{Int}(1)) !=
            digest_of(DigestFixturesA.Box{Float64}(1))

        # Built-in encoder takes precedence over Stash.cachekey
        @test digest_of(Int128(5)) != digest_of("pirated-int128")
        @test digest_of(Int128(5)) != digest_of(Int64(5))
    end

    @testset "Projection evaluated once per occurrence" begin
        calls = Ref(0)
        projected = DigestFixturesA.CountingProjection(calls)
        digest_of((a = projected, b = projected))
        @test calls[] == 2
    end

    @testset "Sibling reuse" begin
        shared_vec = ["x", "y"]
        @test digest_of((shared_vec, shared_vec)) ==
            digest_of((["x", "y"], ["x", "y"]))

        shared_dict = Dict("k" => 1)
        @test digest_of([shared_dict, shared_dict]) ==
            digest_of([Dict("k" => 1), Dict("k" => 1)])

        shared_box = DigestFixturesA.MutableBox(7)
        @test digest_of((shared_box, shared_box)) ==
            digest_of((DigestFixturesA.MutableBox(7), DigestFixturesA.MutableBox(7)))
    end

    @testset "Cycles and self-projections" begin
        v_self = Any[]
        push!(v_self, v_self)
        err_v = catch_vte(v_self)
        @test err_v isa Stash.ValueTypeError
        @test err_v.path == "x[1]"

        d_self = Dict{String, Any}()
        d_self["self"] = d_self
        err_d = catch_vte(d_self)
        @test err_d isa Stash.ValueTypeError
        @test err_d.path == "x[\"self\"]"

        v_tup = Any[]
        push!(v_tup, (v_tup,))
        err_vt = catch_vte(v_tup)
        @test err_vt isa Stash.ValueTypeError
        @test err_vt.path == "x[1][1]"

        n1 = DigestFixturesA.Node(nothing)
        n2 = DigestFixturesA.Node(n1)
        n1.next = n2
        err_node = catch_vte(n1)
        @test err_node isa Stash.ValueTypeError
        @test err_node.path == "x.<cachekey>[1].<cachekey>[1]"

        err_imm = catch_vte(DigestFixturesA.CycleA(1))
        @test err_imm isa Stash.ValueTypeError
        @test err_imm.path == "x.<cachekey>.<cachekey>"

        err_same = catch_vte(DigestFixturesA.SelfProj(1))
        @test err_same isa Stash.ValueTypeError
        @test err_same.path == "x.<cachekey>"
    end

    @testset "Unsupported inputs and nested error paths" begin
        bad_inputs = Any[
            sin,
            x -> x + 1,
            Random.default_rng(),
            Random.MersenneTwister(1),
            Base,
            devnull,
            @view([1, 2, 3][1:2]),
            1:5,
            trues(2, 2),
            [1 2; 3 4]',
            transpose([1 2; 3 4]),
            fill("a", 2, 2),
            Dict(:a => 1),
            Dict(1 => "a"),
            Dict{Any, Any}("a" => 1),
        ]
        for bad in bad_inputs
            err = catch_vte(bad)
            @test err isa Stash.ValueTypeError
            @test err.path == "x"
        end

        # Nested paths
        err_grid = catch_vte((grid = DigestFixturesA.BadGrid(0.0),))
        @test err_grid isa Stash.ValueTypeError
        @test err_grid.path == "x.grid.<cachekey>[2]"

        err_dict = catch_vte(Dict{String, Any}("a" => Any[1, sin]))
        @test err_dict isa Stash.ValueTypeError
        @test err_dict.path == "x[\"a\"][2]"

        err_wrap = catch_vte(DigestFixturesA.DictWrap(Dict{String, Any}("k" => 1 // 2)))
        @test err_wrap isa Stash.ValueTypeError
        @test err_wrap.path == "x.<cachekey>[\"k\"]"

        err_tup_complex = catch_vte((Complex(BigFloat(1.0), BigFloat(2.0)),))
        @test err_tup_complex isa Stash.ValueTypeError
        @test err_tup_complex.path == "x[1].re"

        # Vector{Any} inside a NamedTuple inside a cachekey projection
        err_deep = catch_vte(DigestFixturesA.NTWrap((items = Any[1, Any["a", (z = sin,)]],)))
        @test err_deep isa Stash.ValueTypeError
        @test err_deep.path == "x.<cachekey>.items[2][2].z"
    end

    @testset "Forbidden values with projections" begin
        for bad in (sin, Random.MersenneTwister(1), 1:5)
            @test applicable(Stash.cachekey, bad)
            @test_throws Stash.ValueTypeError digest_of(bad)
        end
    end
end
