struct AtomicWriteFailure
    x::Int
end

struct AtomicWriteWire
    x::Int
end

JLD2.writeas(::Type{AtomicWriteFailure}) = AtomicWriteWire
JLD2.wconvert(::Type{AtomicWriteWire}, ::AtomicWriteFailure) = error("serialization failed")

@testset "Atomic publish" begin
    digest = "a"^64

    @testset "Create parent directories and replace a complete snapshot" begin
        mktempdir() do root
            dest = joinpath(root, "ns", "1", digest, "metadata.json")
            Stash.write_snapshot(dest, digest, "first result")
            first_payload = payload_for(dest)
            @test Stash.read_snapshot(dest, digest) == "first result"
            @test Set(readdir(dirname(dest); join = true)) == Set([dest, first_payload])

            Stash.write_snapshot(dest, digest, "second result")
            second_payload = payload_for(dest)
            @test first_payload != second_payload
            @test Stash.read_snapshot(dest, digest) == "second result"
            @test Set(readdir(dirname(dest); join = true)) == Set([dest, second_payload])
        end
    end

    if !Sys.iswindows()
        @testset "Published metadata and payload honor the umask" begin
            mktempdir() do root
                dest = joinpath(root, "metadata.json")
                old = ccall(:umask, Cuint, (Cuint,), 0o022)
                try
                    Stash.write_snapshot(dest, digest, 42)
                finally
                    ccall(:umask, Cuint, (Cuint,), old)
                end
                @test filemode(dest) & 0o777 == 0o644
                @test filemode(payload_for(dest)) & 0o777 == 0o644
            end
        end
    end

    @testset "Failed serialization preserves previous entry and cleans up" begin
        mktempdir() do root
            dest = joinpath(root, "metadata.json")
            @test_throws ErrorException("serialization failed") Stash.write_snapshot(dest, digest, AtomicWriteFailure(1))
            @test isempty(readdir(root))

            Stash.write_snapshot(dest, digest, "good-entry")
            old_metadata = read(dest)
            old_payload = read(payload_for(dest))
            @test_throws ErrorException("serialization failed") Stash.write_snapshot(dest, digest, AtomicWriteFailure(2))
            @test read(dest) == old_metadata
            @test read(payload_for(dest)) == old_payload
            @test Set(readdir(root; join = true)) == Set([dest, payload_for(dest)])
        end
    end

    @testset "Failed metadata rename preserves the destination and cleans up" begin
        mktempdir() do root
            dest = joinpath(root, "metadata.json")
            mkdir(dest)
            @test_throws Base.IOError Stash.write_snapshot(dest, digest, "cannot-replace-dir")
            @test isdir(dest)
            @test readdir(root) == ["metadata.json"]
        end
    end

    @testset "Competing writers and readers only see complete snapshots" begin
        mktempdir() do root
            dest = joinpath(root, "metadata.json")
            n_writers = 4
            n_iters = 6
            values = [repeat("$w:$i ", 1024) for w in 1:n_writers, i in 1:n_iters]
            Stash.write_snapshot(dest, digest, first(values))

            done = Threads.Atomic{Bool}(false)
            reader = Threads.@spawn begin
                while !done[]
                    Stash.read_snapshot(dest, digest, String) in values || error("inconsistent snapshot")
                    yield()
                end
            end
            try
                @sync for w in 1:n_writers
                    Threads.@spawn for i in 1:n_iters
                        Stash.write_snapshot(dest, digest, values[w, i])
                    end
                end
            finally
                done[] = true
                wait(reader)
            end

            @test Stash.read_snapshot(dest, digest, String) in values
            @test Set(readdir(root; join = true)) == Set([dest, payload_for(dest)])
        end
    end
end
