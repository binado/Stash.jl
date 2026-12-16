using Stash
using Test

function _run_julia_snippet(project_dir::String, load_dir::String, script_path::String, args::String...)
    cmd = Base.julia_cmd()
    full_cmd = `$(cmd) --startup-file=no --project=$(project_dir) $(script_path) $(load_dir) $(collect(args))`
    out = IOBuffer()
    err = IOBuffer()
    proc = run(pipeline(ignorestatus(full_cmd); stdout = out, stderr = err))
    err_str = String(take!(err))
    proc.exitcode == 0 || @warn "Subprocess failed" args exitcode = proc.exitcode stderr = err_str
    return (
        exitcode = proc.exitcode,
        stdout = String(take!(out)),
        stderr = err_str,
    )
end

@testset "Cross-process persistence and races" begin
    tmp = mktempdir()
    try
        pkg_parent = joinpath(tmp, "pkgs")
        pkg_dir = joinpath(pkg_parent, "ProcessFixturePkg")
        mkpath(joinpath(pkg_dir, "src"))

        write(
            joinpath(pkg_dir, "Project.toml"),
            """
            name = "ProcessFixturePkg"
            uuid = "7a1d8b5a-3c2e-4f9a-8b1d-2e3f4a5b6c7d"
            version = "0.1.0"

            [deps]
            Stash = "69cc3d5a-d94f-4176-a504-836cb46419f8"
            """,
        )
        write(
            joinpath(pkg_dir, "src", "ProcessFixturePkg.jl"),
            """
            module ProcessFixturePkg

            using Stash
            export GridSpec, SampleResult

            @stash directory = joinpath(@__DIR__, "..", "cache") function precompiled_fn end
            @stash precompiled_fn(x, y = 2; factor = 3) = x + y * factor
            @stash precompiled_fn(x::Int, y::Int; factor = 3) = (x + y) * factor

            struct GridSpec
                lo::Float64
                hi::Float64
                n::Int
            end

            struct SampleResult
                label::String
                grid::Matrix{Float64}
                counts::Vector{Int}
            end

            function Base.:(==)(a::SampleResult, b::SampleResult)
                return a.label == b.label && a.grid == b.grid && a.counts == b.counts
            end

            end
            """,
        )

        cache_root = joinpath(tmp, "cache")
        project_dir = pkgdir(Stash)
        worker_script = joinpath(tmp, "worker.jl")

        write(
            worker_script,
            """
            push!(LOAD_PATH, ARGS[1])
            using ProcessFixturePkg
            using Stash
            using Stash: refresh, exists, cachepath, invalidate!, cache_info, clear!

            const CACHE_ROOT = ARGS[2]
            const MODE = ARGS[3]
            const EXECS = Ref(0)
            const TAG = Ref("v1")
            const FAIL_MODE = Ref(:ok)

            Stash.cachekey(g::GridSpec) = (g.lo, g.hi, g.n)

            @stash directory = CACHE_ROOT namespace = "proc.roundtrip" version = "1" function compute_sample(
                    g::GridSpec,
                    weights::Vector{Float64},
                )
                EXECS[] += 1
                mat = [g.lo + (i - 1) * (g.hi - g.lo) / max(g.n - 1, 1) + w for i in 1:g.n, w in weights]
                counts = Int[i * 10 for i in 1:g.n]
                return SampleResult(TAG[], mat, counts)
            end

            @stash directory = CACHE_ROOT namespace = "proc.race" version = "1" function race_fn(x::Int)
                EXECS[] += 1
                FAIL_MODE[] === :reader_must_not_run && error("reader executed body on existing entry")
                mat = fill(Float64(x), 4, 4)
                return SampleResult(TAG[], mat, [x, x + 1])
            end

            @stash directory = CACHE_ROOT namespace = "proc.fail" version = "1" function fail_fn(x::Int)
                EXECS[] += 1
                FAIL_MODE[] === :throw && error("boom in fail_fn")
                FAIL_MODE[] === :bad_ret && return sin
                return Int[x, 2x, 3x]
            end

            g = GridSpec(0.0, 2.0, 3)
            w = Float64[0.5, 1.5]

            if MODE == "seed"
                res = compute_sample(g, w)
                @assert EXECS[] == 1
                @assert res isa SampleResult
                @assert exists(compute_sample, g, w)
                p = cachepath(compute_sample, g, w)
                @assert isfile(p)
                info = cache_info(compute_sample)
                @assert info == Stash.CacheInfo(1, Int64(sum(filesize, readdir(dirname(p); join = true))))
                println("OK:seed")
            elseif MODE == "precompiled_binding"
                f = ProcessFixturePkg.precompiled_fn
                @assert Base.isprecompiled(Base.PkgId(ProcessFixturePkg))
                @assert f(1; factor = 4) == 12
                @assert cachepath(f, 1; factor = 4) == cachepath(f, 1, 2; factor = 4)
                @assert exists(f, 1; factor = 4)
                @assert refresh(f, 1) == 9
                @assert invalidate!(f, 1; factor = 4)
                println("OK:precompiled_binding")
            elseif MODE == "reuse_and_refresh"
                @assert exists(compute_sample, g, w)
                p = cachepath(compute_sample, g, w)
                info = cache_info(compute_sample)
                @assert info == Stash.CacheInfo(1, Int64(sum(filesize, readdir(dirname(p); join = true))))

                res = compute_sample(g, w)
                @assert EXECS[] == 0
                @assert res.label == "v1"
                @assert size(res.grid) == (3, 2)
                @assert res.counts == [10, 20, 30]

                TAG[] = "v2"
                refreshed = refresh(compute_sample, g, w)
                @assert EXECS[] == 1
                @assert refreshed.label == "v2"
                println("OK:reuse_and_refresh")
            elseif MODE == "verify_refreshed_and_invalidate"
                res = compute_sample(g, w)
                @assert EXECS[] == 0
                @assert res.label == "v2"

                @assert invalidate!(compute_sample, g, w) === true
                @assert exists(compute_sample, g, w) === false
                @assert invalidate!(compute_sample, g, w) === false
                @assert cache_info(compute_sample) == Stash.CacheInfo(0, Int64(0))
                println("OK:verify_refreshed_and_invalidate")
            elseif MODE == "clear_many"
                g2 = GridSpec(1.0, 3.0, 2)
                compute_sample(g, w)
                compute_sample(g2, w)
                @assert EXECS[] == 2
                @assert cache_info(compute_sample).entries == 2
                @assert clear!(compute_sample) === nothing
                @assert cache_info(compute_sample) == Stash.CacheInfo(0, Int64(0))
                @assert !exists(compute_sample, g, w)
                @assert !exists(compute_sample, g2, w)
                println("OK:clear_many")
            elseif MODE == "race_seed"
                TAG[] = "gen0"
                r = race_fn(1)
                @assert EXECS[] == 1
                @assert r.label == "gen0"
                println("OK:race_seed")
            elseif MODE == "race_writer"
                for i in 1:25
                    TAG[] = "gen\$(i)"
                    local r = refresh(race_fn, 1)
                    @assert r.label == "gen\$(i)"
                end
                @assert EXECS[] == 25
                println("OK:race_writer")
            elseif MODE == "race_reader"
                FAIL_MODE[] = :reader_must_not_run
                for _ in 1:40
                    local r = race_fn(1)
                    @assert r isa SampleResult
                    @assert startswith(r.label, "gen")
                    @assert r.grid == fill(1.0, 4, 4)
                    @assert r.counts == [1, 2]
                end
                @assert EXECS[] == 0
                println("OK:race_reader")
            elseif MODE == "fail_seed"
                r = fail_fn(7)
                @assert EXECS[] == 1
                @assert r == [7, 14, 21]
                println("OK:fail_seed")
            elseif MODE == "fail_refresh"
                FAIL_MODE[] = :throw
                threw_err = Ref(false)
                try
                    refresh(fail_fn, 7)
                catch err
                    threw_err[] = err isa ErrorException
                end
                @assert threw_err[]

                FAIL_MODE[] = :bad_ret
                threw_vte = Ref(false)
                try
                    refresh(fail_fn, 7)
                catch err
                    threw_vte[] = err isa Stash.ValueTypeError
                end
                @assert threw_vte[]
                println("OK:fail_refresh")
            elseif MODE == "fail_verify"
                r = fail_fn(7)
                @assert EXECS[] == 0
                @assert r == [7, 14, 21]
                println("OK:fail_verify")
            else
                error("unknown mode: \$(MODE)")
            end
            """,
        )

        @testset "Round-trip struct and arrays with counters" begin
            r1 = _run_julia_snippet(project_dir, pkg_parent, worker_script, cache_root, "seed")
            @test r1.exitcode == 0
            @test occursin("OK:seed", r1.stdout)

            precompiled = _run_julia_snippet(
                project_dir, pkg_parent, worker_script, cache_root, "precompiled_binding",
            )
            @test precompiled.exitcode == 0
            @test occursin("OK:precompiled_binding", precompiled.stdout)

            r2 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "reuse_and_refresh",
            )
            @test r2.exitcode == 0
            @test occursin("OK:reuse_and_refresh", r2.stdout)

            r3 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "verify_refreshed_and_invalidate",
            )
            @test r3.exitcode == 0
            @test occursin("OK:verify_refreshed_and_invalidate", r3.stdout)

            r4 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "clear_many",
            )
            @test r4.exitcode == 0
            @test occursin("OK:clear_many", r4.stdout)
        end

        @testset "Reader replacement race across processes" begin
            seed_res = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "race_seed",
            )
            @test seed_res.exitcode == 0

            cmd = Base.julia_cmd()
            writer_out = IOBuffer()
            writer_err = IOBuffer()
            reader_out = IOBuffer()
            reader_err = IOBuffer()

            writer_cmd = `$(cmd) --startup-file=no --project=$(project_dir) $(worker_script) $(pkg_parent) $(cache_root) race_writer`
            reader_cmd = `$(cmd) --startup-file=no --project=$(project_dir) $(worker_script) $(pkg_parent) $(cache_root) race_reader`

            writer_proc = run(
                pipeline(ignorestatus(writer_cmd); stdout = writer_out, stderr = writer_err);
                wait = false,
            )
            reader_proc = run(
                pipeline(ignorestatus(reader_cmd); stdout = reader_out, stderr = reader_err);
                wait = false,
            )

            wait(writer_proc)
            wait(reader_proc)

            @test writer_proc.exitcode == 0
            @test reader_proc.exitcode == 0
            @test occursin("OK:race_writer", String(take!(writer_out)))
            @test occursin("OK:race_reader", String(take!(reader_out)))
        end

        @testset "Failed refresh preserves good entry across processes" begin
            s1 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "fail_seed",
            )
            @test s1.exitcode == 0

            s2 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "fail_refresh",
            )
            @test s2.exitcode == 0

            s3 = _run_julia_snippet(
                project_dir,
                pkg_parent,
                worker_script,
                cache_root,
                "fail_verify",
            )
            @test s3.exitcode == 0
        end
    finally
        rm(tmp; recursive = true, force = true)
    end
end
