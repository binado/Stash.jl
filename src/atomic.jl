using Random: randstring

# Create an empty, uniquely named staging file in `dir` with `O_EXCL`. Not
# `mktemp`: `mkstemp` creates files with mode 0600, and the published entry
# would then be unreadable to other users of a shared cache. Mode 0644 here is
# reduced by the process umask, matching ordinary file creation.
function create_temp_file(dir::AbstractString)
    flags = Base.Filesystem.JL_O_WRONLY | Base.Filesystem.JL_O_CREAT | Base.Filesystem.JL_O_EXCL
    while true
        path = joinpath(dir, ".tmp-" * randstring(16))
        try
            close(Base.Filesystem.open(path, flags, 0o644))
            return path
        catch err
            err isa Base.IOError && err.code == Base.UV_EEXIST && continue
            rethrow()
        end
    end
    return
end

# Rename `oldpath` to `newpath`, atomically replacing an existing file. This
# calls `jl_fs_rename` (a single `rename(2)`/`MoveFileEx` call) directly because
# `mv(src, dst; force = true)` removes the destination first and so is not an
# atomic replace. `Base.Filesystem.rename` wraps the same call but is not public
# API, so the ccall is kept for stability across the supported Julia versions.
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
