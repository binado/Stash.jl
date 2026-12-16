using Stash
using Test

const DIGEST_A = "a"^64
const DIGEST_B = "0123456789abcdef"^4
const DIGEST_C = "f"^64
const DIGEST_D = "b"^64
const DIGEST_E = "c"^64
const DIGEST_F = "d"^64

function _mock_cached_fn end

@testset "Entries and management" begin
    @testset "Path construction and relative roots" begin
        mktempdir() do dir1
            mktempdir() do dir2
                cfg = Stash.CacheConfig(".stash", "MyMod.sim", "2")

                p1 = cd(dir1) do
                    Stash.entry_path(cfg, DIGEST_A)
                end
                @test p1 == joinpath(realpath(dir1), ".stash", "MyMod.sim", "2", DIGEST_A, "metadata.json")
                # No I/O during path construction.
                @test !ispath(joinpath(dir1, ".stash"))

                p2 = cd(dir2) do
                    Stash.entry_path(cfg, DIGEST_A)
                end
                @test p2 == joinpath(realpath(dir2), ".stash", "MyMod.sim", "2", DIGEST_A, "metadata.json")
                @test p1 != p2
                @test !ispath(joinpath(dir2, ".stash"))

                abs_root = joinpath(dir1, "abs_cache")
                abs_cfg = Stash.CacheConfig(abs_root, "MyMod.sim", "1")
                p_abs = cd(dir2) do
                    Stash.entry_path(abs_cfg, DIGEST_B)
                end
                @test p_abs == joinpath(abs_root, "MyMod.sim", "1", DIGEST_B, "metadata.json")
                @test !ispath(abs_root)
            end
        end

        cfg = Stash.CacheConfig(".stash", "MyMod.sim", "1")
        @test_throws ArgumentError Stash.entry_path(cfg, "abc")
        @test_throws ArgumentError Stash.entry_path(cfg, "A"^64)
        @test_throws ArgumentError Stash.entry_path(cfg, "g"^64)
        @test_throws ArgumentError Stash.entry_path(cfg, "a"^65)
    end

    @testset "Missing directories stay absent" begin
        mktempdir() do root
            cfg = Stash.CacheConfig(joinpath(root, "missing_root"), "ns", "1")
            @test !Stash.exists(cfg, DIGEST_A)
            @test !Stash.invalidate!(cfg, DIGEST_A)
            @test Stash.cache_info(cfg) == Stash.CacheInfo(0, Int64(0))
            @test Stash.clear!(cfg) === nothing
            @test !ispath(joinpath(root, "missing_root"))

            mkpath(joinpath(root, "only_root"))
            cfg2 = Stash.CacheConfig(joinpath(root, "only_root"), "ns", "1")
            @test !Stash.exists(cfg2, DIGEST_A)
            @test !Stash.invalidate!(cfg2, DIGEST_A)
            @test Stash.cache_info(cfg2) == Stash.CacheInfo(0, Int64(0))
            @test Stash.clear!(cfg2) === nothing
            @test !ispath(joinpath(root, "only_root", "ns"))
        end
    end

    @testset "Presence and invalidation" begin
        mktempdir() do root
            cfg = Stash.CacheConfig(root, "ns", "1")
            p = Stash.entry_path(cfg, DIGEST_A)
            mkpath(dirname(p))
            write(p, "corrupt-or-opaque-bytes")

            @test Stash.exists(cfg, DIGEST_A)
            @test !Stash.exists(cfg, DIGEST_B)
            @test Stash.invalidate!(cfg, DIGEST_A)
            @test !ispath(dirname(p))
            @test !Stash.exists(cfg, DIGEST_A)
            @test !Stash.invalidate!(cfg, DIGEST_A)
        end
    end

    @testset "Unsafe targets throw StorageFormatError" begin
        mktempdir() do root
            # Symlink at namespace directory (valid and broken)
            real_ns = joinpath(root, "real_ns")
            mkpath(real_ns)
            sym_ns = joinpath(root, "sym_ns")
            symlink(real_ns, sym_ns)
            cfg_sym_ns = Stash.CacheConfig(root, "sym_ns", "1")
            @test_throws Stash.StorageFormatError Stash.exists(cfg_sym_ns, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.invalidate!(cfg_sym_ns, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.cache_info(cfg_sym_ns)
            @test_throws Stash.StorageFormatError Stash.clear!(cfg_sym_ns)

            broken_ns = joinpath(root, "broken_ns")
            symlink(joinpath(root, "nonexistent"), broken_ns)
            cfg_broken_ns = Stash.CacheConfig(root, "broken_ns", "1")
            @test_throws Stash.StorageFormatError Stash.exists(cfg_broken_ns, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.cache_info(cfg_broken_ns)

            # Regular file at namespace directory
            file_ns = joinpath(root, "file_ns")
            write(file_ns, "not a dir")
            cfg_file_ns = Stash.CacheConfig(root, "file_ns", "1")
            @test_throws Stash.StorageFormatError Stash.exists(cfg_file_ns, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.cache_info(cfg_file_ns)

            # Symlink at version directory
            ns_dir = joinpath(root, "ns")
            real_ver = joinpath(root, "real_ver")
            mkpath(ns_dir)
            mkpath(real_ver)
            sym_ver = joinpath(ns_dir, "sym_ver")
            symlink(real_ver, sym_ver)
            cfg_sym_ver = Stash.CacheConfig(root, "ns", "sym_ver")
            @test_throws Stash.StorageFormatError Stash.exists(cfg_sym_ver, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.invalidate!(cfg_sym_ver, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.cache_info(cfg_sym_ver)
            @test_throws Stash.StorageFormatError Stash.clear!(cfg_sym_ver)

            # Symlink, broken symlink, directory, and FIFO at entry path
            ver_dir = joinpath(ns_dir, "1")
            mkpath(ver_dir)
            cfg = Stash.CacheConfig(root, "ns", "1")

            target_file = joinpath(root, "target.jld2")
            write(target_file, "data")
            sym_entry = Stash.entry_path(cfg, DIGEST_A)
            mkpath(dirname(sym_entry))
            symlink(target_file, sym_entry)
            @test_throws Stash.StorageFormatError Stash.exists(cfg, DIGEST_A)
            @test_throws Stash.StorageFormatError Stash.invalidate!(cfg, DIGEST_A)
            @test islink(sym_entry)

            broken_entry = Stash.entry_path(cfg, DIGEST_B)
            mkpath(dirname(broken_entry))
            symlink(joinpath(root, "missing_target"), broken_entry)
            @test_throws Stash.StorageFormatError Stash.exists(cfg, DIGEST_B)
            @test_throws Stash.StorageFormatError Stash.invalidate!(cfg, DIGEST_B)
            @test islink(broken_entry)

            dir_entry = Stash.entry_path(cfg, DIGEST_C)
            mkpath(dir_entry)
            @test_throws Stash.StorageFormatError Stash.exists(cfg, DIGEST_C)
            @test_throws Stash.StorageFormatError Stash.invalidate!(cfg, DIGEST_C)
            @test isdir(dir_entry)

            if Sys.isunix()
                fifo_entry = Stash.entry_path(cfg, DIGEST_D)
                mkpath(dirname(fifo_entry))
                run(`mkfifo $fifo_entry`)
                @test_throws Stash.StorageFormatError Stash.exists(cfg, DIGEST_D)
                @test_throws Stash.StorageFormatError Stash.invalidate!(cfg, DIGEST_D)
            end
        end
    end

    @testset "Bulk cache_info and clear! preserve neighbors and other versions" begin
        mktempdir() do root
            cfg_v1 = Stash.CacheConfig(root, "ns", "1")
            cfg_v2 = Stash.CacheConfig(root, "ns", "2")
            cfg_other_ns = Stash.CacheConfig(root, "other_ns", "1")

            v1_dir = Stash.version_dir(cfg_v1)
            v2_dir = Stash.version_dir(cfg_v2)
            other_ns_dir = Stash.version_dir(cfg_other_ns)
            mkpath(v1_dir)
            mkpath(v2_dir)
            mkpath(other_ns_dir)

            # Valid entries in v1
            e1 = Stash.entry_path(cfg_v1, DIGEST_A)
            e2 = Stash.entry_path(cfg_v1, DIGEST_B)
            Stash.write_snapshot(e1, DIGEST_A, [1, 2, 3])
            Stash.write_snapshot(e2, DIGEST_B, "second result")
            orphan = joinpath(dirname(e1), "result-0123456789abcdef.jld2")
            write(orphan, "orphan")

            # Unrelated neighbors in v1
            note = joinpath(v1_dir, "notes.txt")
            write(note, "keep me")
            short_jld2 = joinpath(v1_dir, "short.jld2")
            write(short_jld2, "keep me too")
            upper_jld2 = joinpath(v1_dir, "$(uppercase("e"^64)).jld2")
            write(upper_jld2, "uppercase hex")
            tmp_file = joinpath(v1_dir, ".tmp-$(DIGEST_A).jld2")
            write(tmp_file, "temp")
            staged_io = mktemp(v1_dir; cleanup = false)
            staged_file = staged_io[1]
            close(staged_io[2])
            write(staged_file, "mktemp-style neighbor")
            # A path with the right byte length but non-hex characters.
            multibyte = joinpath(v1_dir, "\u00e9"^32)
            mkdir(multibyte)
            tmp_suffix = joinpath(v1_dir, "$(DIGEST_A).jld2.tmp")
            write(tmp_suffix, "temp suffix")

            # Symlink and subdirectory in v1 with valid entry-like names
            sym_target = joinpath(root, "external.jld2")
            write(sym_target, "external")
            sym_neighbor = dirname(Stash.entry_path(cfg_v1, DIGEST_C))
            symlink(dirname(e1), sym_neighbor)
            broken_neighbor = Stash.entry_path(cfg_v1, DIGEST_D)
            mkpath(dirname(broken_neighbor))
            symlink(joinpath(root, "missing"), broken_neighbor)
            sub_dir = dirname(Stash.entry_path(cfg_v1, DIGEST_E))
            mkpath(sub_dir)
            sub_file = joinpath(sub_dir, "inner.txt")
            write(sub_file, "inner")

            if Sys.isunix()
                fifo_neighbor = Stash.entry_path(cfg_v1, DIGEST_F)
                mkpath(dirname(fifo_neighbor))
                run(`mkfifo $fifo_neighbor`)
            end

            # Entries in other version and other namespace
            v2_entry = Stash.entry_path(cfg_v2, DIGEST_A)
            Stash.write_snapshot(v2_entry, DIGEST_A, "version 2")
            other_ns_entry = Stash.entry_path(cfg_other_ns, DIGEST_A)
            Stash.write_snapshot(other_ns_entry, DIGEST_A, "other namespace")

            info = Stash.cache_info(cfg_v1)
            @test info == Stash.CacheInfo(2, entry_size(e1) + entry_size(e2) + filesize(orphan))

            @test Stash.clear!(cfg_v1) === nothing
            @test !ispath(dirname(e1))
            @test !ispath(dirname(e2))
            @test Stash.cache_info(cfg_v1) == Stash.CacheInfo(0, Int64(0))

            # Everything else preserved
            @test isfile(note)
            @test isfile(short_jld2)
            @test isfile(upper_jld2)
            @test isfile(tmp_file)
            @test isfile(staged_file)
            @test isdir(multibyte)
            @test isfile(tmp_suffix)
            @test islink(sym_neighbor)
            @test isfile(sym_target)
            @test islink(broken_neighbor)
            @test isdir(sub_dir)
            @test isfile(sub_file)
            @test isfile(v2_entry)
            @test isfile(other_ns_entry)
        end
    end

    @testset "Function-based cache_info and clear!" begin
        @test_throws ArgumentError Stash.cache_info(_mock_cached_fn)
        @test_throws ArgumentError Stash.clear!(_mock_cached_fn)

        mktempdir() do root
            cfg = Stash.CacheConfig(root, "mock.fn", "1")
            @eval Stash.cache_config(::typeof(_mock_cached_fn)) = $cfg

            e1 = Stash.entry_path(cfg, DIGEST_A)
            mkpath(dirname(e1))
            write(e1, "payload")

            @test Base.invokelatest(cache_info, _mock_cached_fn) == Stash.CacheInfo(1, Int64(7))
            @test Base.invokelatest(clear!, _mock_cached_fn) === nothing
            @test Base.invokelatest(cache_info, _mock_cached_fn) == Stash.CacheInfo(0, Int64(0))
        end
    end
end
