using Stash
using Test

const _CALLS_ROOT = mktempdir()

module CallsTestMod
    using JLD2: JLD2
    using Stash
    using ..Main: _CALLS_ROOT

    const ROOT = _CALLS_ROOT
    const EXECS = Ref(0)
    const POS_DEFAULTS = Ref(0)
    const KW_DEFAULTS = Ref(0)
    const MODE = Ref(:ok)

    function next_pos()
        POS_DEFAULTS[] += 1
        return 10
    end

    function next_kw()
        KW_DEFAULTS[] += 1
        return 100
    end

    @stash directory = ROOT version = "1" ignore = (:workers,) function sim(
            x::Int,
            y::Int = next_pos();
            seed::Int = next_kw(),
            workers::Int = 1,
        )
        EXECS[] += 1
        return x + y + seed
    end

    @stash directory = ROOT version = "1" function over end
    @stash ignore = (:x,) over(x::Int) = (EXECS[] += 1; (:int, x))
    @stash ignore = (:x,) over(x::Float64) = (EXECS[] += 1; (:float, x))

    @stash directory = ROOT version = "1" ignore = (:args, :kwargs) function ign_bundles(
            x::Int,
            args...;
            k::Int = 1,
            kwargs...,
        )
        EXECS[] += 1
        return (x, k, length(args), length(kwargs))
    end

    @stash directory = ROOT version = "1" function kept_bundles(
            x::Int,
            args...;
            k::Int = 1,
            kwargs...,
        )
        EXECS[] += 1
        return (x, args, k, Tuple(pairs(kwargs)))
    end

    @stash directory = ROOT version = "1" function mixed end
    @stash mixed(x::Any) = (EXECS[] += 1; (:cached_any, x))
    mixed(x::Int) = (EXECS[] += 1; (:uncached_int, x))

    @stash directory = ROOT version = "1" reqkw(x; a::Int) = x + a
    uncached_fn(x) = x

    @stash directory = joinpath(ROOT, "no_io_root") version = "1" f_any(x) = 1

    @stash directory = ROOT version = "1" function f_race(x::Int)
        EXECS[] += 1
        return x * 2
    end

    @stash directory = ROOT version = "1" function compute(x::Int)::Int
        EXECS[] += 1
        MODE[] === :throw && error("boom in compute")
        return x + 100
    end

    @stash directory = ROOT version = "1" function flex(x::Int)
        EXECS[] += 1
        MODE[] === :bad_ret && return sin
        return x + 1
    end

    struct FileBackedValue
        path::String
        contents::String
    end

    struct FileBackedWire
        path::String
    end

    JLD2.writeas(::Type{FileBackedValue}) = FileBackedWire
    JLD2.wconvert(::Type{FileBackedWire}, value::FileBackedValue) = FileBackedWire(value.path)
    JLD2.rconvert(::Type{FileBackedValue}, wire::FileBackedWire) =
        FileBackedValue(wire.path, read(wire.path, String))

    @stash directory = ROOT function file_backed(path::String)
        EXECS[] += 1
        return FileBackedValue(path, "computed")
    end
end

try
    @testset "Cached calls, operations, and failure semantics" begin
        M = CallsTestMod

        @testset "Execution and default evaluation counters" begin
            M.EXECS[] = 0
            M.POS_DEFAULTS[] = 0
            M.KW_DEFAULTS[] = 0

            # Initial miss: pos default once, kw default once, body once
            @test M.sim(5) == 115
            @test M.POS_DEFAULTS[] == 1
            @test M.KW_DEFAULTS[] == 1
            @test M.EXECS[] == 1

            # Hit with same defaults and different ignored `workers`: defaults evaluated once, body 0
            @test M.sim(5; workers = 8) == 115
            @test M.POS_DEFAULTS[] == 2
            @test M.KW_DEFAULTS[] == 2
            @test M.EXECS[] == 1

            # Equivalent call with explicit arguments hits same entry without evaluating defaults
            @test M.sim(5, 10; seed = 100, workers = 99) == 115
            @test M.POS_DEFAULTS[] == 2
            @test M.KW_DEFAULTS[] == 2
            @test M.EXECS[] == 1

            # Operations on the call
            p = cachepath(M.sim, 5)
            @test M.POS_DEFAULTS[] == 3
            @test M.KW_DEFAULTS[] == 3
            @test isfile(p)
            @test exists(M.sim, 5)
            @test cache_info(M.sim) == Stash.CacheInfo(1, entry_size(p))

            # Refresh re-evaluates defaults once and body once
            @test refresh(M.sim, 5) == 115
            @test M.POS_DEFAULTS[] == 5
            @test M.KW_DEFAULTS[] == 5
            @test M.EXECS[] == 2

            # Invalidate removes entry; next call recomputes
            @test invalidate!(M.sim, 5, 10; seed = 100)
            @test !exists(M.sim, 5, 10; seed = 100)
            @test !invalidate!(M.sim, 5, 10; seed = 100)
            @test M.sim(5) == 115
            @test M.EXECS[] == 3
        end

        @testset "Overload separation and ignored bundles" begin
            # Distinct overloads stay separate even when the selecting argument is ignored
            M.EXECS[] = 0
            @test M.over(1) == (:int, 1)
            @test M.over(1.0) == (:float, 1.0)
            @test M.EXECS[] == 2
            @test M.over(2) == (:int, 1) # hits (:int, 1) because x is ignored
            @test M.over(2.0) == (:float, 1.0) # hits (:float, 1.0)
            @test load(M.over, 2) == (:int, 1)
            @test load(M.over, 2.0) == (:float, 1.0)
            @test M.EXECS[] == 2
            @test cachepath(M.over, 1) != cachepath(M.over, 1.0)

            # Ignored variadic bundles share the same entry
            M.EXECS[] = 0
            @test M.ign_bundles(10) == (10, 1, 0, 0)
            @test M.EXECS[] == 1
            @test M.ign_bundles(10, "extra1", "extra2"; a = 20, b = 30) == (10, 1, 0, 0)
            @test M.EXECS[] == 1
            @test exists(M.ign_bundles, 10, 99; z = 0)
            @test cachepath(M.ign_bundles, 10) == cachepath(M.ign_bundles, 10, 99; z = 0)

            # Non-ignored variadic bundles distinguish extra args and keyword order
            M.EXECS[] = 0
            @test M.kept_bundles(1; a = 1, b = 2) == (1, (), 1, (:a => 1, :b => 2))
            @test M.kept_bundles(1; b = 2, a = 1) == (1, (), 1, (:b => 2, :a => 1))
            @test M.kept_bundles(1, 2; a = 1, b = 2) == (1, (2,), 1, (:a => 1, :b => 2))
            @test M.EXECS[] == 3
            @test M.kept_bundles(1; b = 2, a = 1) == (1, (), 1, (:b => 2, :a => 1))
            @test M.EXECS[] == 3
        end

        @testset "Uncached winners, call errors, and early input validation" begin
            M.EXECS[] = 0

            # Uncached winner runs normally without creating cache entries
            @test M.mixed(7) == (:uncached_int, 7)
            @test M.mixed(7) == (:uncached_int, 7)
            @test M.EXECS[] == 2
            @test cache_info(M.mixed) == Stash.CacheInfo(0, Int64(0))

            # Operations targeting uncached winner raise ArgumentError (never fall back)
            for op in (load, refresh, exists, cachepath, invalidate!)
                @test_throws ArgumentError op(M.mixed, 7)
                @test_throws ArgumentError op(M.uncached_fn, 1)
            end

            # Cached winner still works
            @test M.mixed("hi") == (:cached_any, "hi")
            @test exists(M.mixed, "hi")
            @test M.EXECS[] == 3

            # Julia call errors are preserved on operations
            for op in (load, refresh, exists, cachepath, invalidate!)
                @test_throws UndefKeywordError op(M.reqkw, 1)
                @test_throws TypeError op(M.reqkw, 1; a = "bad")
                @test_throws MethodError op(M.reqkw, 1, 2)
                @test_throws MethodError op(M.reqkw, 1; a = 2, extra = 3)
            end

            # Unsupported inputs raise ValueTypeError before any filesystem I/O
            for op in (M.f_any, load, refresh, exists, cachepath, invalidate!)
                args = op === M.f_any ? (sin,) : (M.f_any, sin)
                @test_throws Stash.ValueTypeError op(args...)
            end
            @test !ispath(joinpath(_CALLS_ROOT, "no_io_root"))
        end

        @testset "Read-only loads" begin
            M.EXECS[] = 0
            M.POS_DEFAULTS[] = 0
            M.KW_DEFAULTS[] = 0

            missing_root = joinpath(_CALLS_ROOT, "no_io_root")
            @test_throws Stash.CacheMissError(cachepath(M.f_any, 1)) load(M.f_any, 1)
            @test_throws Stash.CacheMissError @from_cache M.f_any(1)
            @test !ispath(missing_root)

            x = 6
            p = cachepath(M.sim, x, 10; seed = 100)
            @test_throws Stash.CacheMissError(p) load(M.sim, x)
            @test !ispath(p)
            @test M.POS_DEFAULTS[] == 1
            @test M.KW_DEFAULTS[] == 1
            @test M.EXECS[] == 0

            @test M.sim(x, 10; seed = 100) == 116
            @test load(M.sim, x; workers = 8) == 116
            @test M.KW_DEFAULTS[] == 2
            @test (@from_cache M.sim(x, 10)) == 116
            @test M.KW_DEFAULTS[] == 3
            @test (@from_cache M.sim(x, 10; seed = 100)) == 116
            let load = nothing, args = (x, 10), kwargs = (seed = 100,), calls = Ref(0)
                @test (@from_cache (calls[] += 1; M.sim)(args...; kwargs...)) == 116
                @test calls[] == 1
            end
            @test M.POS_DEFAULTS[] == 2
            @test M.KW_DEFAULTS[] == 3
            @test M.EXECS[] == 1
        end

        @testset "Open-time absence and concurrent invalidation" begin
            cfg = Stash.resolve_cache_config(M.f_race)
            p = cachepath(M.f_race, 10)
            digest = entry_digest(p)

            # Absent entry -> CacheMiss()
            @test Stash.try_read_entry(cfg, p, digest, Int) isa Stash.CacheMiss
            @test Stash.is_enoent(SystemError("open", Base.Libc.ENOENT))
            @test !Stash.is_enoent(SystemError("open", Base.Libc.EACCES))
            @test !Stash.is_enoent(ArgumentError("other"))

            # Concurrent invalidation while reading never throws ENOENT
            M.f_race(10)
            stop = Threads.Atomic{Bool}(false)
            reader_err = Ref{Any}(nothing)
            invalidator = Threads.@spawn begin
                while !stop[]
                    invalidate!(M.f_race, 10)
                    yield()
                end
            end
            try
                for _ in 1:40
                    val = M.f_race(10)
                    val == 20 || error("unexpected value $val")
                end
            catch err
                reader_err[] = err
            finally
                stop[] = true
                wait(invalidator)
            end
            @test reader_err[] === nothing
        end

        @testset "Missing dependency during restoration propagates" begin
            M.EXECS[] = 0
            dependency = joinpath(_CALLS_ROOT, "dependency.txt")
            @test M.file_backed(dependency).contents == "computed"
            @test_throws SystemError M.file_backed(dependency)
            @test_throws SystemError load(M.file_backed, dependency)
            @test M.EXECS[] == 1

            write(dependency, "restored")
            @test M.file_backed(dependency).contents == "restored"
            @test load(M.file_backed, dependency).contents == "restored"
            @test M.EXECS[] == 1
        end

        @testset "Legacy single-file entries are misses" begin
            path = cachepath(M.compute, 99)
            legacy = dirname(path) * ".jld2"
            mkpath(dirname(legacy))
            write(legacy, "format-1 cache file")

            @test !exists(M.compute, 99)
            @test_throws Stash.CacheMissError(path) load(M.compute, 99)
            @test M.compute(99) == 199
            @test load(M.compute, 99) == 199
            @test invalidate!(M.compute, 99)
            @test read(legacy, String) == "format-1 cache file"
        end

        @testset "Broken hits never execute body, and refresh repairs or preserves" begin
            M.EXECS[] = 0
            M.MODE[] = :ok

            # 1. Payload corruption -> DigestMismatchError(:checksum), body never runs
            @test M.compute(1) == 101
            @test M.EXECS[] == 1
            p1 = cachepath(M.compute, 1)
            payload = payload_for(p1)
            bytes1 = read(payload)
            bytes1[10] ⊻= 0x01
            write(payload, bytes1)
            err_chk = try
                M.compute(1)
                nothing
            catch e
                e
            end
            @test err_chk isa Stash.DigestMismatchError
            @test err_chk.check === :checksum
            @test_throws Stash.DigestMismatchError load(M.compute, 1)
            @test read(payload) == bytes1
            @test M.EXECS[] == 1

            # Refresh repairs damaged regular file without reading it
            @test refresh(M.compute, 1) == 101
            @test M.EXECS[] == 2
            @test !ispath(payload)
            @test M.compute(1) == 101
            @test M.EXECS[] == 2

            # 2. Truncated sidecar -> StorageFormatError, body never runs
            write(p1, "{truncated")
            @test_throws Stash.StorageFormatError M.compute(1)
            @test M.EXECS[] == 2
            @test refresh(M.compute, 1) == 101
            @test M.EXECS[] == 3

            # 3. Swapped valid entry -> DigestMismatchError(:argument_digest), body never runs
            @test M.compute(2) == 102
            @test M.EXECS[] == 4
            p2 = cachepath(M.compute, 2)
            cp(p2, p1; force = true)
            err_dig = try
                M.compute(1)
                nothing
            catch e
                e
            end
            @test err_dig isa Stash.DigestMismatchError
            @test err_dig.check === :argument_digest
            @test M.EXECS[] == 4
            @test refresh(M.compute, 1) == 101
            @test M.EXECS[] == 5

            # 4. Incompatible result type: @stash recomputes and replaces the entry,
            # while load stays strict and leaves it untouched.
            digest1 = entry_digest(p1)
            Stash.write_snapshot(p1, digest1, "wrong-type")
            wrong_bytes = read(p1)
            err_type = try
                load(M.compute, 1)
                nothing
            catch e
                e
            end
            @test err_type isa Stash.StorageFormatError
            @test occursin("version", lowercase(err_type.message))
            @test read(p1) == wrong_bytes
            @test M.EXECS[] == 5
            @test M.compute(1) == 101
            @test M.EXECS[] == 6
            @test load(M.compute, 1) == 101
            @test M.compute(1) == 101
            @test M.EXECS[] == 6

            # 5. Failed refresh preserves previous good entry (user exception)
            M.MODE[] = :throw
            @test_throws ErrorException refresh(M.compute, 1)
            M.MODE[] = :ok
            @test M.compute(1) == 101 # still hits previous good entry!
            @test M.EXECS[] == 7 # 6 + 1 from failed refresh attempt, 0 on hit

            # 6. Failed refresh preserves previous good entry (ValueTypeError on write)
            @test M.flex(5) == 6
            pf = cachepath(M.flex, 5)
            old_files = readdir(dirname(pf))
            M.MODE[] = :bad_ret
            @test_throws Stash.ValueTypeError refresh(M.flex, 5)
            M.MODE[] = :ok
            @test M.flex(5) == 6 # still hits previous good entry
            @test readdir(dirname(pf)) == old_files == sort([basename(pf), basename(payload_for(pf))])

            # 7. Symlink or directory at entry path -> StorageFormatError on call and refresh
            @test M.compute(3) == 103
            p3 = cachepath(M.compute, 3)
            rm(p3)
            mkdir(p3)
            @test_throws Stash.StorageFormatError M.compute(3)
            @test_throws Stash.StorageFormatError refresh(M.compute, 3)
            @test_throws Stash.StorageFormatError exists(M.compute, 3)
            @test_throws Stash.StorageFormatError invalidate!(M.compute, 3)
            rm(p3)

            target_file = joinpath(_CALLS_ROOT, "outside.jld2")
            write(target_file, "x")
            symlink(target_file, p3)
            @test_throws Stash.StorageFormatError M.compute(3)
            @test_throws Stash.StorageFormatError load(M.compute, 3)
            @test_throws Stash.StorageFormatError refresh(M.compute, 3)
            @test_throws Stash.StorageFormatError exists(M.compute, 3)
            @test_throws Stash.StorageFormatError invalidate!(M.compute, 3)

            # Published metadata with a missing payload is an error, not a miss.
            @test M.compute(4) == 104
            saved_execs = M.EXECS[]
            p4 = cachepath(M.compute, 4)
            rm(payload_for(p4))
            @test exists(M.compute, 4)
            @test_throws Stash.StorageFormatError M.compute(4)
            @test_throws Stash.StorageFormatError load(M.compute, 4)
            @test M.EXECS[] == saved_execs
        end
    end
finally
    rm(_CALLS_ROOT; recursive = true, force = true)
end
