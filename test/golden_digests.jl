using SHA
using Stash
using Test

function fixture_digest(signature, args::NamedTuple)
    retained = map(Tuple, Tuple(pairs(args)))
    return Stash.call_digest(signature, retained)
end

@testset "Golden digests and scalar encodings" begin
    @testset "Golden vectors" begin
        d1 = fixture_digest(
            "f(x::Int64; seed::Int64 = 42)",
            (x = 7, seed = 42),
        )
        @test d1 == "82978159848a888f150b09c4701304e04b8affc799f0c170ef8b7292fb75c424"
        @test length(d1) == 64
        @test all(c -> c in '0':'9' || c in 'a':'f', d1)

        d2 = fixture_digest("f()", (;))
        @test d2 == "50c7dff65adac7c21745e33b640145481413c201fb17b42143b133eaeec68b1c"

        d3 = fixture_digest(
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
        @test d3 == "40b0ba5cff10c0a45aacda8c12bbad1e405b4ff3e24b3adc60814e188c6d77f3"

        # Independent byte-level verification of the call envelope and format id.
        io = IOBuffer()
        write_str = (out, s) -> (write(out, htol(UInt64(ncodeunits(s)))); write(out, codeunits(s)))
        write_str(io, "Stash.key.v3")
        write_str(io, "f(x::Int64; seed::Int64 = 42)")
        write(io, htol(UInt64(2)))
        write_str(io, "x")
        write(io, UInt8(0x06), htol(UInt64(8)), htol(Int64(7)))
        write_str(io, "seed")
        write(io, UInt8(0x06), htol(UInt64(8)), htol(Int64(42)))
        @test d1 == bytes2hex(SHA.sha256(take!(io)))
    end

    @testset "Envelope sensitivity and framing" begin
        base = fixture_digest("f(a, b)", (a = 1, b = 2))
        @test fixture_digest("f(a, b)::Int", (a = 1, b = 2)) != base
        @test fixture_digest("f(a, b)", (b = 2, a = 1)) != base
        @test fixture_digest("f(a, b)", (a = 1, c = 2)) != base
        @test fixture_digest("f(a, b)", (a = 1,)) != base

        # Length prefixes prevent boundary ambiguity across adjacent strings.
        @test fixture_digest("f(ab, c)", (ab = "c", c = "ab")) !=
            fixture_digest("f(a, bc)", (a = "bc", bc = "a"))
        @test fixture_digest("sig", (ab = 1,)) != fixture_digest("sigab", (;))

        # Leaf lengths and child counts keep nested values unambiguous.
        digest_of(v) = fixture_digest("f(x)", (x = v,))
        @test digest_of(("ab", "c")) != digest_of(("a", "bc"))
        @test digest_of(Any["ab", "c"]) != digest_of(Any["a", "bc"])
        @test digest_of(Any[Any[1], 2]) != digest_of(Any[1, Any[2]])
        @test digest_of(Any[Any[], Any[1]]) != digest_of(Any[Any[1], Any[]])
        @test digest_of(Dict("a" => "bc")) != digest_of(Dict("ab" => "c"))

        # Independent byte-level construction of the v3 layout.
        write_text = (out, s) -> write(out, htol(UInt64(ncodeunits(s))), codeunits(s))
        function envelope()
            io = IOBuffer()
            for s in ("Stash.key.v3", "f(x)")
                write_text(io, s)
            end
            write(io, htol(UInt64(1)))
            write_text(io, "x")
            return io
        end

        # Composite: tag, type name, child count, then each child, preceded by
        # its key for named children.
        io = envelope()
        write(io, UInt8(0x15))
        write_text(io, "Tuple{Base.Complex{Core.Int8}, Core.UInt8}")
        write(io, htol(UInt64(2)))
        write(io, UInt8(0x11))
        write_text(io, "Base.Complex{Core.Int8}")
        write(io, htol(UInt64(2)))
        write_text(io, "re")
        write(io, UInt8(0x03), htol(UInt64(1)), Int8(1))
        write_text(io, "im")
        write(io, UInt8(0x03), htol(UInt64(1)), Int8(2))
        write(io, UInt8(0x08), htol(UInt64(1)), UInt8(3))
        z = Complex{Int8}(1, 2)
        @test digest_of((z, UInt8(3))) == bytes2hex(SHA.sha256(take!(io)))

        # Dense array: tag, element type, rank, dimensions, element bytes.
        io = envelope()
        write(io, UInt8(0x19))
        write_text(io, "Core.Int16")
        write(io, htol(UInt64(2)), htol(UInt64(2)), htol(UInt64(1)))
        write(io, htol(Int16(1)), htol(Int16(-2)))
        @test digest_of(reshape(Int16[1, -2], 2, 1)) == bytes2hex(SHA.sha256(take!(io)))
    end

    @testset "Type distinctions" begin
        digest_of(v) = fixture_digest("f(x)", (x = v,))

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
        digest_of(v) = fixture_digest("f(x)", (x = v,))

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
        digest_of(v) = fixture_digest("f(z)", (z = v,))

        @test digest_of(Complex(1.0, 2.0)) != digest_of(Complex(2.0, 1.0))
        @test digest_of(Complex(1.0, 0.0)) != digest_of(1.0)
        @test digest_of(Complex{Int64}(1, 2)) != digest_of(Complex{Float64}(1, 2))
        @test digest_of(Complex{Float32}(1, 2)) != digest_of(Complex{Float64}(1, 2))
        @test digest_of(Complex{Real}(Int8(1), Int8(2))) != digest_of(Complex{Int8}(1, 2))

        @test digest_of(Complex(-0.0, 0.0)) != digest_of(Complex(0.0, 0.0))
        @test digest_of(Complex(0.0, -0.0)) != digest_of(Complex(0.0, 0.0))
        @test digest_of(Complex(-0.0, 0.0)) != digest_of(Complex(0.0, -0.0))

        @test digest_of(Complex(NaN, 1.0)) == digest_of(Complex(0.0 / 0.0, 1.0))
        @test digest_of(Complex(1.0, NaN)) == digest_of(Complex(1.0, -NaN))
    end

    @testset "Unsupported values" begin
        for bad in (sin, SubString("abc", 1:2), BigFloat(1.0), 1 // 2, missing)
            err = try
                fixture_digest("f(arg)", (arg = bad,))
                nothing
            catch e
                e
            end
            @test err isa Stash.ValueTypeError
            @test err.path == "arg"
        end

        err_complex = try
            fixture_digest("f(z)", (z = Complex(BigFloat(1.0), BigFloat(2.0)),))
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
    d_tuple = fixture_digest(
        "h(t, nt)",
        (t = (1, "two", :three), nt = (a = 1.5, b = (true, nothing))),
    )
    @test d_tuple == "0dae582d3798c679b94255c04fc16b1dc47c2aa734fc366e29cd818e60158c43"

    d_vec_dict = fixture_digest(
        "h(v, d)",
        (v = ["alpha", "beta"], d = Dict("b" => 2, "a" => 1)),
    )
    @test d_vec_dict == "ed4af5e1682f21c1b2eaf081d8360420a18a147bf56b4b3d2af2747914c3a55c"

    d_dense = fixture_digest(
        "h(m, z)",
        (
            m = Float64[1.0 3.0; 2.0 -0.0],
            z = Complex{Float64}[Complex(NaN, 1.0), Complex(2.0, -0.0)],
        ),
    )
    @test d_dense == "a48deb40931f3a31b8e0ffda95c6fed5ef54564e29864f1eb1981b86920c7fe6"

    d_proj = fixture_digest(
        "h(g)",
        (g = GoldenFixtures.Grid(0.0, 1.0, 10),),
    )
    @test d_proj == "9581115dc5a3a954b929c00b33592edbd580633b3c0b0694bb038f1c17855276"
end
