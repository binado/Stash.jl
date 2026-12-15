@testset "Atomic publish" begin
    @testset "Staged names are never entry filenames" begin
        mktempdir() do root
            dest = joinpath(root, "entry.jld2")
            Stash.publish_atomic(dest) do tmp
                @test !Stash.is_entry_filename(basename(tmp))
                return nothing
            end
        end
    end

    @testset "Create parent directories and publish" begin
        mktempdir() do root
            dest = joinpath(root, "ns", "1", "entry.jld2")
            staged_paths = String[]

            ret = Stash.publish_atomic(dest) do tmp
                push!(staged_paths, tmp)
                @test dirname(tmp) == dirname(dest)
                @test isfile(tmp)
                @test !ispath(dest)
                write(tmp, "payload-v1")
                return :ok
            end

            @test ret === :ok
            @test isfile(dest)
            @test read(dest, String) == "payload-v1"
            @test readdir(dirname(dest)) == ["entry.jld2"]
            @test !ispath(only(staged_paths))

            # Replacing an existing entry leaves no temporary files.
            Stash.publish_atomic(dest) do tmp
                write(tmp, "payload-v2")
                return nothing
            end
            @test read(dest, String) == "payload-v2"
            @test readdir(dirname(dest)) == ["entry.jld2"]
        end
    end

    if !Sys.iswindows()
        @testset "Published entries honor the umask, not mkstemp's 0600" begin
            mktempdir() do root
                dest = joinpath(root, "entry.jld2")
                old = ccall(:umask, Cuint, (Cuint,), 0o022)
                try
                    Stash.publish_atomic(tmp -> write(tmp, "x"), dest)
                finally
                    ccall(:umask, Cuint, (Cuint,), old)
                end
                @test filemode(dest) & 0o777 == 0o644
            end
        end
    end

    @testset "Failed writes preserve previous entry and clean up" begin
        mktempdir() do root
            dest = joinpath(root, "v1", "entry.jld2")

            @test_throws ErrorException Stash.publish_atomic(dest) do tmp
                write(tmp, "partial")
                error("write failed")
            end
            @test !ispath(dest)
            @test isempty(readdir(dirname(dest)))

            Stash.publish_atomic(dest) do tmp
                write(tmp, "good-entry")
                return nothing
            end

            @test_throws ErrorException Stash.publish_atomic(dest) do tmp
                write(tmp, "corrupt-entry")
                error("refresh write failed")
            end
            @test read(dest, String) == "good-entry"
            @test readdir(dirname(dest)) == ["entry.jld2"]
        end
    end

    @testset "Cleanup warns without masking the write failure" begin
        mktempdir() do root
            failure = ErrorException("write failed")
            @test_logs (:warn, r"Failed to remove temporary cache file") begin
                @test_throws failure Stash.publish_atomic(joinpath(root, "entry.jld2")) do tmp
                    rm(tmp)
                    mkdir(tmp)
                    touch(joinpath(tmp, "keep"))
                    throw(failure)
                end
            end
        end
    end

    @testset "Failed renames clean up without unlink-first or copy fallback" begin
        mktempdir() do root
            # An empty directory at `dest` would be deleted by `mv(...; force=true)`
            # before retrying, whereas a single `rename` fails with EISDIR and keeps it.
            dir_dest = joinpath(root, "v1", "entry_dir")
            mkpath(dir_dest)

            @test_throws Base.IOError Stash.publish_atomic(dir_dest) do tmp
                write(tmp, "cannot-replace-dir")
                return nothing
            end
            @test isdir(dir_dest)
            @test readdir(dirname(dir_dest)) == ["entry_dir"]

            # Missing temporary file at rename time preserves any previous entry.
            file_dest = joinpath(root, "v2", "entry.jld2")
            Stash.publish_atomic(file_dest) do tmp
                write(tmp, "existing-entry")
                return nothing
            end

            @test_throws Base.IOError Stash.publish_atomic(file_dest) do tmp
                write(tmp, "transient")
                rm(tmp)
                return nothing
            end
            @test read(file_dest, String) == "existing-entry"
            @test readdir(dirname(file_dest)) == ["entry.jld2"]
        end
    end

    @testset "Competing writes expose complete files only" begin
        mktempdir() do root
            dest = joinpath(root, "v1", "shared.jld2")
            expected = Set{String}()
            init_payload = "init:" * repeat("0", 4096)
            push!(expected, init_payload)
            Stash.publish_atomic(dest) do tmp
                write(tmp, init_payload)
                return nothing
            end

            n_writers = 8
            n_iters = 10
            for w in 1:n_writers, iter in 1:n_iters
                ch = Char('a' + mod(w + iter, 26))
                push!(expected, "writer-$w-$iter:" * repeat(ch, 4096))
            end

            done = Threads.Atomic{Bool}(false)
            bad_reads = String[]

            reader = Threads.@spawn begin
                while !done[]
                    content = read(dest, String)
                    if !(content in expected)
                        push!(bad_reads, content)
                    end
                    yield()
                end
            end

            writers = [
                Threads.@spawn begin
                    for iter in 1:n_iters
                        ch = Char('a' + mod(w + iter, 26))
                        payload = "writer-$w-$iter:" * repeat(ch, 4096)
                        Stash.publish_atomic(dest) do tmp
                            write(tmp, payload)
                            return nothing
                        end
                    end
                end for w in 1:n_writers
            ]

            foreach(wait, writers)
            done[] = true
            wait(reader)

            @test isempty(bad_reads)
            @test read(dest, String) in expected
            @test readdir(dirname(dest)) == ["shared.jld2"]
        end
    end
end
