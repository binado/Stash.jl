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
    # `mktemp` creates the file exclusively (`mkstemp`) inside `target_dir`.
    tmp_path, tmp_io = mktemp(target_dir; cleanup = false)
    close(tmp_io)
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
