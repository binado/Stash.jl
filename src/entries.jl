"""
    Stash.load(f, args...; kwargs...)

Read and validate the entry for `f(args...; kwargs...)` and return the stored
value with the same inferred return type as the call. Dispatch and default
arguments are resolved as for an ordinary call. The function body never runs
and no cache files or directories are created or changed.

Raises [`Stash.CacheMissError`](@ref) if the entry is absent or `ArgumentError`
if the selected method is uncached. Validation and restoration errors propagate
as on an ordinary cache hit.
"""
function load end

"""
    Stash.refresh(f, args...; kwargs...)

Recompute the cached method selected by `f(args...; kwargs...)`, atomically
replace the entry on success, and return the
computed value with the same inferred return type as `f(args...; kwargs...)`.

If computation or serialization fails, any existing good entry is preserved.
Raises `ArgumentError` if `f` or the selected method is not cached with `@stash`.
"""
function refresh end

function resolve_call_target(f, args...; kwargs...)
    bc = bind_call(f, args...; kwargs...)
    cfg = resolve_cache_config(f)
    digest = call_digest(cfg, bc.signature, bc.retained)
    return bc, cfg, digest
end

# `Core.Compiler.return_type` is not public API, but its use here is sound: the
# result may only over-approximate the true return type (e.g. `Any` when
# inference gives up), and it is only used for `isa` checks and type assertions
# on values that were actually produced, never to skip or alter computation.
@inline function infer_return_type(f::F, ::Type{A}) where {F, A <: Tuple}
    return Core.Compiler.return_type(f, A)
end

function try_read_entry(
        cfg::CacheConfig,
        path::String,
        digest::String,
        expected_type::Type;
        strict::Bool = true,
    )
    check_entry_target(cfg, digest) || return CacheMiss()
    return read_snapshot(path, digest, expected_type; strict)
end

function stash_call(
        f::F,
        impl::Impl,
        signature::String,
        retained::R,
        args::A,
    ) where {F, Impl, R <: Tuple, A <: Tuple}
    cfg = resolve_cache_config(f)
    digest = call_digest(cfg, signature, retained)
    path = entry_path(cfg, digest)
    T = infer_return_type(impl, A)
    hit = try_read_entry(cfg, path, digest, T; strict = false)
    if hit isa Union{CacheMiss, Unrestorable}
        result = impl(args...)
        write_snapshot(path, digest, result)
        return result
    end
    return hit::T
end

@inline function infer_call_return_type(f::F, args::A, kwargs) where {F, A <: Tuple}
    if isempty(kwargs)
        return infer_return_type(f, A)
    end
    kw = NamedTuple(kwargs)
    return infer_return_type(
        Core.kwcall,
        Tuple{typeof(kw), F, A.parameters...},
    )
end

function refresh(f::F, args...; kwargs...) where {F}
    T = infer_call_return_type(f, args, kwargs)
    bc, cfg, digest = resolve_call_target(f, args...; kwargs...)
    check_entry_target(cfg, digest)
    path = entry_path(cfg, digest)
    result = bc.impl(bc.args...)
    write_snapshot(path, digest, result)
    return result::T
end

function load(f::F, args...; kwargs...) where {F}
    T = infer_call_return_type(f, args, kwargs)
    bc, cfg, digest = resolve_call_target(f, args...; kwargs...)
    path = entry_path(cfg, digest)
    # The bound arguments can narrow the return type used to validate the entry.
    expected_type = infer_return_type(bc.impl, typeof(bc.args))
    hit = try_read_entry(cfg, path, digest, expected_type)
    hit isa CacheMiss && throw(CacheMissError(path))
    return hit::T
end
