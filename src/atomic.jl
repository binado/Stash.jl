using Random: randstring

# Returns true for temporary staging filenames created by `publish_atomic`.
is_temp_file(name::AbstractString) = startswith(name, ".tmp-")

function create_temp_file(dir::AbstractString)
    while true
        path = joinpath(dir, ".tmp-" * randstring(16))
        try
            io = Base.Filesystem.open(
                path,
                Base.Filesystem.JL_O_WRONLY |
                    Base.Filesystem.JL_O_CREAT |
                    Base.Filesystem.JL_O_EXCL,
                0o644,
            )
            close(io)
            return path
        catch err
            if err isa Base.IOError && err.code == Base.UV_EEXIST
                continue
            end
            rethrow()
        end
    end
    return
end

function rename_atomic(oldpath::AbstractString, newpath::AbstractString)
    err = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), oldpath, newpath)
    if err < 0
        Base.Filesystem.uv_error("rename($(repr(oldpath)), $(repr(newpath)))", err)
    end
    return newpath
end

# Create parent directories, stage the write in a unique temporary file in the
# destination directory, and publish via a single replacing `rename`.
# Cleans up the temporary file on any write or rename failure.
function publish_atomic(f, dest::AbstractString)
    dest_path = String(dest)
    dir = dirname(dest_path)
    target_dir = isempty(dir) ? "." : dir
    mkpath(target_dir)
    tmp_path = create_temp_file(target_dir)
    published = false
    try
        result = f(tmp_path)
        rename_atomic(tmp_path, dest_path)
        published = true
        return result
    finally
        if !published
            try
                rm(tmp_path; force = true)
            catch err
                @warn "Failed to remove temporary cache file" path = tmp_path exception = (err, catch_backtrace())
            end
        end
    end
end
