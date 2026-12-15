using SHA
using Stash
using Test

@testset "Golden digests and scalar encodings" begin
    @testset "Golden vectors" begin
        d1 = Stash.call_digest(
            "MyMod.f",
            "1",
            "f(x::Int64; seed::Int64 = 42)",
            (x = 7, seed = 42),
        )
        @test d1 == "03822749c7da695de431177e154b6790d4cc700a81e2eba734f02aea7adc2b1e"
        @test length(d1) == 64
        @test all(c -> c in '0':'9' || c in 'a':'f', d1)

        cfg = Stash.CacheConfig(".stash", "MyMod.f", "1")
        @test Stash.call_digest(cfg, "f(x::Int64; seed::Int64 = 42)", (x = 7, seed = 42)) == d1
        @test Stash.call_digest(cfg, "f(x::Int64; seed::Int64 = 42)", (:x => 7, :seed => 42)) == d1
        @test Stash.call_digest(cfg, "f(x::Int64; seed::Int64 = 42)", ["x" => 7, "seed" => 42]) == d1

        d2 = Stash.call_digest("MyMod.f", "1", "f()", (;))
        @test d2 == "69df21ae8dae1e76ff7e6e84ca4f2d1ea8d85578ab6442fec875dd0efc3425ff"
        @test Stash.call_digest("MyMod.f", "1", "f()", ()) == d2

        d3 = Stash.call_digest(
            "MyMod.scalars",
            "2",
            "g(a, b, c, d, e, f, g, h, i, j)",
            (
                a = nothing,
                b = true,
                c = Int8(-5),
                d = UInt16(513),
                e = BigInt(123456789012345678901234567890),
                f = -0.0,
                g = Complex(1.5f0, -2.5f0),
                h = "héllo",
                i = :sym,
                j = 'λ',
            ),
        )
        @test d3 == "688e017c9a1a34c46f5fcbec44b77c5e9f8629fbdf2a4f606c5f3f7df12abd7a"

        # Independent byte-level verification of the call envelope and format id.
        io = IOBuffer()
        write_str = (out, s) -> (write(out, htol(UInt64(ncodeunits(s)))); write(out, codeunits(s)))
        write_str(io, "Stash.key.v1")
        write_str(io, "MyMod.f")
        write_str(io, "1")
        write_str(io, "f(x::Int64; seed::Int64 = 42)")
        write(io, htol(UInt64(2)))
        write_str(io, "x")
        write(io, UInt8(0x06), htol(UInt64(8)), htol(Int64(7)))
        write_str(io, "seed")
        write(io, UInt8(0x06), htol(UInt64(8)), htol(Int64(42)))
        @test d1 == bytes2hex(SHA.sha256(take!(io)))
    end

    @testset "Envelope sensitivity and framing" begin
        base = Stash.call_digest("ns", "1", "f(a, b)", (a = 1, b = 2))
        @test Stash.call_digest("ns2", "1", "f(a, b)", (a = 1, b = 2)) != base
        @test Stash.call_digest("ns", "2", "f(a, b)", (a = 1, b = 2)) != base
        @test Stash.call_digest("ns", "1", "f(a, b)::Int", (a = 1, b = 2)) != base
        @test Stash.call_digest("ns", "1", "f(a, b)", (b = 2, a = 1)) != base
        @test Stash.call_digest("ns", "1", "f(a, b)", (a = 1, c = 2)) != base
        @test Stash.call_digest("ns", "1", "f(a, b)", (a = 1,)) != base

        # Length-framing prevents boundary ambiguity across adjacent strings.
        @test Stash.call_digest("ab", "c", "sig", (;)) !=
            Stash.call_digest("a", "bc", "sig", (;))
        @test Stash.call_digest("ns", "ab", "c", (;)) !=
            Stash.call_digest("ns", "a", "bc", (;))
    end

    @testset "Type distinctions" begin
        digest_of(v) = Stash.call_digest("ns", "1", "f(x)", (x = v,))

        numeric_ones = Any[
            true,
            Int8(1),
            Int16(1),
            Int32(1),
            Int64(1),
            Int128(1),
            UInt8(1),
            UInt16(1),
            UInt32(1),
            UInt64(1),
            UInt128(1),
            BigInt(1),
            Float16(1),
            Float32(1),
            Float64(1),
        ]
        @test length(unique(digest_of.(numeric_ones))) == length(numeric_ones)

        zeros_and_empty = Any[nothing, false, 0, 0.0, ""]
        @test length(unique(digest_of.(zeros_and_empty))) == length(zeros_and_empty)

        text_like = Any["a", :a, 'a']
        @test length(unique(digest_of.(text_like))) == length(text_like)

        # BigInt canonical decimal across construction paths.
        @test digest_of(big(10)^30) == digest_of(parse(BigInt, "1" * "0"^30))
        @test digest_of(big(-42)) != digest_of(big(42))
    end

    @testset "Signed zero and canonical NaNs" begin
        digest_of(v) = Stash.call_digest("ns", "1", "f(x)", (x = v,))

        @test digest_of(Float16(-0.0)) != digest_of(Float16(0.0))
        @test digest_of(Float32(-0.0)) != digest_of(Float32(0.0))
        @test digest_of(Float64(-0.0)) != digest_of(Float64(0.0))

        # Canonical NaNs within each float width, distinct across widths.
        f64_nans = [
            Float64(NaN),
            0.0 / 0.0,
            -NaN,
            reinterpret(Float64, 0x7ff8000000000001),
            reinterpret(Float64, 0xfff8000000000000),
        ]
        @test length(unique(digest_of.(f64_nans))) == 1

        f32_nans = [
            Float32(NaN),
            0.0f0 / 0.0f0,
            -NaN32,
            reinterpret(Float32, 0x7fc00001),
        ]
        @test length(unique(digest_of.(f32_nans))) == 1

        f16_nans = [
            Float16(NaN),
            Float16(0.0) / Float16(0.0),
            -NaN16,
            reinterpret(Float16, 0x7e01),
        ]
        @test length(unique(digest_of.(f16_nans))) == 1

        @test length(unique([digest_of(NaN16), digest_of(NaN32), digest_of(NaN)])) == 3
    end

    @testset "Complex components" begin
        digest_of(v) = Stash.call_digest("ns", "1", "f(z)", (z = v,))

        @test digest_of(Complex(1.0, 2.0)) != digest_of(Complex(2.0, 1.0))
        @test digest_of(Complex(1.0, 0.0)) != digest_of(1.0)
        @test digest_of(Complex{Int64}(1, 2)) != digest_of(Complex{Float64}(1, 2))
        @test digest_of(Complex{Float32}(1, 2)) != digest_of(Complex{Float64}(1, 2))

        @test digest_of(Complex(-0.0, 0.0)) != digest_of(Complex(0.0, 0.0))
        @test digest_of(Complex(0.0, -0.0)) != digest_of(Complex(0.0, 0.0))
        @test digest_of(Complex(-0.0, 0.0)) != digest_of(Complex(0.0, -0.0))

        @test digest_of(Complex(NaN, 1.0)) == digest_of(Complex(0.0 / 0.0, 1.0))
        @test digest_of(Complex(1.0, NaN)) == digest_of(Complex(1.0, -NaN))
    end

    @testset "Unsupported values" begin
        for bad in (sin, SubString("abc", 1:2), BigFloat(1.0), 1 // 2, missing)
            err = try
                Stash.call_digest("ns", "1", "f(arg)", (arg = bad,))
                nothing
            catch e
                e
            end
            @test err isa Stash.ValueTypeError
            @test err.path == "arg"
        end

        err_complex = try
            Stash.call_digest("ns", "1", "f(z)", (z = Complex(BigFloat(1.0), BigFloat(2.0)),))
            nothing
        catch e
            e
        end
        @test err_complex isa Stash.ValueTypeError
        @test err_complex.path == "z.re"
    end
end

module GoldenFixtures
    using Stash

    struct Grid
        lo::Float64
        hi::Float64
        n::Int64
    end

    Stash.cachekey(g::Grid) = (g.lo, g.hi, g.n)
end

@testset "Collection and projection golden vectors" begin
    d_tuple = Stash.call_digest(
        "MyMod.col",
        "1",
        "h(t, nt)",
        (t = (1, "two", :three), nt = (a = 1.5, b = (true, nothing))),
    )
    @test d_tuple == "0821a2b00064080ac4172a494a84bd886188e1a2d4240f4e50fa0a6b5d21350a"

    d_vec_dict = Stash.call_digest(
        "MyMod.col",
        "1",
        "h(v, d)",
        (v = ["alpha", "beta"], d = Dict("b" => 2, "a" => 1)),
    )
    @test d_vec_dict == "b9d9755c384080d62a12485fed88532b11e6e94f33c412d5a36bbe5214e93d59"

    d_dense = Stash.call_digest(
        "MyMod.col",
        "1",
        "h(m, z)",
        (
            m = Float64[1.0 3.0; 2.0 -0.0],
            z = Complex{Float64}[Complex(NaN, 1.0), Complex(2.0, -0.0)],
        ),
    )
    @test d_dense == "2402be3980d4306fc02c37699ea42024d9edff698a0731b493cf7dce31899abc"

    d_proj = Stash.call_digest(
        "MyMod.col",
        "1",
        "h(g)",
        (g = GoldenFixtures.Grid(0.0, 1.0, 10),),
    )
    @test d_proj == "62cc64b503aff04454b8aa5deade3a8d5b46ca2019d6789035f5008d9957cbb0"
end
