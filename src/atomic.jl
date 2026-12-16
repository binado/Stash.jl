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
