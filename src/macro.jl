# Macro expansion, configuration registration, and call binding for `@stash`.

struct BoundCall{F, R <: Tuple, A <: Tuple}
    impl::F
    signature::String
    retained::R
    args::A
end

const _BINDER_LOCK = ReentrantLock()
const _BINDER_REGISTRY = Symbol("#stash_method_binders#")

_stash_declared(::Any) = false
_inline_signature(::Any) = nothing
_has_stash_config(f) = cache_config(f) !== nothing

function _lookup_binder(m::Method)
    isdefined(m.module, _BINDER_REGISTRY) || return nothing
    return lock(_BINDER_LOCK) do
        get(getfield(m.module, _BINDER_REGISTRY), m, nothing)
    end
end

function _wrapper_methods(f, has_keywords)
    found = Set(methods(f))
    if has_keywords
        union!(found, methods(Core.kwcall, Tuple{NamedTuple, typeof(f), Vararg{Any}}))
    end
    return found
end

function _register_methods!(registry, f, before, binder, has_keywords)
    added = setdiff(_wrapper_methods(f, has_keywords), before)
    return lock(_BINDER_LOCK) do
        for m in added
            registry[m] = binder
        end
        nothing
    end
end

function _bind_call(f::Function, args...; kwargs...)
    if isempty(kwargs)
        target, values = f, args
    else
        target, values = Core.kwcall, (NamedTuple(kwargs), f, args...)
    end
    types = Base.typesof(values...)
    hasmethod(target, types) || throw(MethodError(target, values))
    m = which(target, types)
    binder = _lookup_binder(m)
    binder === nothing && throw(
        ArgumentError("call to $(f) does not target a @stash-cached method")
    )
    return binder(args...; kwargs...)::BoundCall
end

struct _CacheMiss end

@inline function _infer_return_type(f::F, ::Type{A}) where {F, A <: Tuple}
    return Core.Compiler.return_type(f, A)
end

function _is_enoent(err)
    if err isa SystemError
        return err.errnum == Base.Libc.ENOENT
    elseif err isa Base.IOError
        return err.code == Base.UV_ENOENT
    end
    return false
end

function _try_read_entry(
        cfg::CacheConfig,
        path::String,
        digest::String,
        expected_type::Type,
    )
    check_entry_target(cfg, digest) || return _CacheMiss()
    io = try
        open(path, "r")
    catch err
        _is_enoent(err) && return _CacheMiss()
        rethrow()
    end
    try
        return read_snapshot(io, path, digest, expected_type)
    finally
        close(io)
    end
end

@inline _retained_pairs(retained::Tuple) = map(kv -> kv[1] => kv[2], retained)

function _stash_call(
        f::F,
        impl::Impl,
        signature::String,
        retained::R,
        args::A,
    ) where {F, Impl, R <: Tuple, A <: Tuple}
    cfg = resolve_cache_config(f)
    digest = call_digest(cfg, signature, _retained_pairs(retained))
    path = entry_path(cfg, digest)
    T = _infer_return_type(impl, A)
    hit = _try_read_entry(cfg, path, digest, T)
    if hit isa _CacheMiss
        result = impl(args...)
        publish_atomic(tmp -> write_snapshot(tmp, digest, result), path)
        return result
    end
    return hit::T
end

struct _DefaultNamespace end

function _prepare_declaration(f, directory, namespace, version)
    f isa Function || throw(ArgumentError("@stash target must be a Function"))
    _stash_declared(f) && throw(ArgumentError("duplicate @stash declaration for $(f)"))
    _has_stash_config(f) && throw(
        ArgumentError(
            "cannot add @stash declaration for $(f) after inline @stash method definition"
        ),
    )
    ns = namespace isa _DefaultNamespace ? string(parentmodule(f), ".", nameof(f)) : namespace
    return validate_config(directory, ns, version)
end

function _prepare_inline_config(
        mod::Module,
        name_sym,
        f,
        directory,
        namespace,
        version,
    )
    if f !== nothing && !(f isa Function)
        throw(ArgumentError("@stash target must be a Function"))
    end
    ns = if !(namespace isa _DefaultNamespace)
        namespace
    elseif f !== nothing
        string(parentmodule(f), ".", nameof(f))
    else
        string(mod, ".", name_sym)
    end
    return validate_config(directory, ns, version)
end

function _check_method_allowed(f, has_shared_opts::Bool, sig_desc::String)
    f isa Function || throw(ArgumentError("@stash target must be a Function"))
    if _stash_declared(f)
        has_shared_opts && throw(
            ArgumentError(
                "shared @stash options (directory, namespace, version) cannot be set on a method when a @stash declaration already exists for $(f)"
            ),
        )
        return nothing
    end
    previous = _inline_signature(f)
    if previous !== nothing && previous != sig_desc
        throw(
            ArgumentError(
                "a @stash declaration is required before adding a second cached method to $(f)"
            ),
        )
    end
    return nothing
end

function _validate_ignore(
        ignore,
        declared_names::Tuple{Vararg{Symbol}},
        all_names::Tuple{Vararg{Symbol}},
    )
    if !(ignore isa Tuple) || !all(x -> x isa Symbol, ignore)
        throw(ArgumentError("@stash `ignore` must be a Tuple of Symbols"))
    end
    for sym in ignore
        sym in declared_names || throw(
            ArgumentError("unknown parameter name :$(sym) in @stash `ignore`")
        )
    end
    return map(name -> name === Symbol("") || !(name in ignore), all_names)
end

@inline _filter_retained(::Tuple{}, ::Tuple{}) = ()
@inline function _filter_retained(
        mask::Tuple{Bool, Vararg{Bool}},
        pairs::Tuple{Any, Vararg{Any}},
    )
    rest = _filter_retained(Base.tail(mask), Base.tail(pairs))
    return first(mask) ? (first(pairs), rest...) : rest
end

function _parse_stash_options(raw_opts)
    opts = Dict{Symbol, Any}()
    allowed = (:directory, :namespace, :version, :ignore)
    for item in raw_opts
        if !(item isa Expr && (item.head === :(=) || item.head === :kw) && length(item.args) == 2 && item.args[1] isa Symbol)
            throw(ArgumentError("invalid @stash option: $(item)"))
        end
        key = item.args[1]::Symbol
        key in allowed || throw(ArgumentError("unknown @stash option: :$(key)"))
        haskey(opts, key) && throw(ArgumentError("duplicate @stash option: :$(key)"))
        opts[key] = item.args[2]
    end
    return opts
end

function _strip_linenums(ex)
    ex isa Expr || return ex
    new_args = Any[]
    for a in ex.args
        a isa LineNumberNode && continue
        push!(new_args, _strip_linenums(a))
    end
    return Expr(ex.head, new_args...)
end

function _is_vararg_type(tex)
    tex === :Vararg && return true
    tex isa Expr || return false
    if tex.head === :curly && !isempty(tex.args)
        return _is_vararg_type(tex.args[1])
    end
    if tex.head === :. && length(tex.args) == 2 && tex.args[1] === :Base && tex.args[2] == QuoteNode(:Vararg)
        return true
    end
    return false
end

function _parse_pos_param(arg, anon_counter::Ref{Int})
    if arg isa Symbol
        return (name = arg, var = arg, type = nothing, default = nothing, has_default = false, variadic = false)
    elseif arg isa Expr && arg.head === :kw && length(arg.args) == 2
        inner = _parse_pos_param(arg.args[1], anon_counter)
        inner.variadic && throw(ArgumentError("variadic parameter cannot have a default value"))
        return (
            name = inner.name,
            var = inner.var,
            type = inner.type,
            default = arg.args[2],
            has_default = true,
            variadic = false,
        )
    elseif arg isa Expr && arg.head === :(::)
        if length(arg.args) == 1
            tex = arg.args[1]
            _is_vararg_type(tex) && throw(ArgumentError("typed varargs are not supported by @stash"))
            anon_counter[] += 1
            var = gensym(Symbol("arg#", anon_counter[]))
            return (name = nothing, var = var, type = tex, default = nothing, has_default = false, variadic = false)
        elseif length(arg.args) == 2
            lhs, tex = arg.args[1], arg.args[2]
            _is_vararg_type(tex) && throw(ArgumentError("typed varargs are not supported by @stash"))
            lhs isa Symbol || throw(ArgumentError("argument destructuring is not supported by @stash"))
            return (name = lhs, var = lhs, type = tex, default = nothing, has_default = false, variadic = false)
        end
    elseif arg isa Expr && arg.head === :(...) && length(arg.args) == 1
        inner = arg.args[1]
        inner isa Symbol || throw(ArgumentError("typed varargs are not supported by @stash"))
        return (name = inner, var = inner, type = nothing, default = nothing, has_default = false, variadic = true)
    end
    throw(ArgumentError("unsupported positional parameter in @stash: $(arg)"))
end

function _parse_kw_param(kw)
    if kw isa Symbol
        return (name = kw, var = kw, type = nothing, default = nothing, has_default = false, variadic = false)
    elseif kw isa Expr && kw.head === :kw && length(kw.args) == 2
        inner = _parse_kw_param(kw.args[1])
        inner.variadic && throw(ArgumentError("variadic keyword parameter cannot have a default value"))
        return (
            name = inner.name,
            var = inner.var,
            type = inner.type,
            default = kw.args[2],
            has_default = true,
            variadic = false,
        )
    elseif kw isa Expr && kw.head === :(::) && length(kw.args) == 2
        lhs, tex = kw.args[1], kw.args[2]
        lhs isa Symbol || throw(ArgumentError("unsupported keyword parameter in @stash: $(kw)"))
        return (name = lhs, var = lhs, type = tex, default = nothing, has_default = false, variadic = false)
    elseif kw isa Expr && kw.head === :(...) && length(kw.args) == 1
        inner = kw.args[1]
        inner isa Symbol || throw(ArgumentError("unsupported variadic keyword parameter in @stash: $(kw)"))
        return (name = inner, var = inner, type = nothing, default = nothing, has_default = false, variadic = true)
    end
    throw(ArgumentError("unsupported keyword parameter in @stash: $(kw)"))
end

function _param_wrapper_expr(p)
    p.variadic && return Expr(:..., p.var)
    base = p.type === nothing ? p.var : Expr(:(::), p.var, p.type)
    return p.has_default ? Expr(:kw, base, p.default) : base
end

function _param_impl_expr(p)
    return p.type === nothing ? p.var : Expr(:(::), p.var, p.type)
end

function _collect_symbols!(symbols, ex)
    if ex isa Symbol
        push!(symbols, ex)
    elseif ex isa Expr && ex.head !== :quote
        for arg in ex.args
            _collect_symbols!(symbols, arg)
        end
    end
    return symbols
end

_syntax_symbols(exprs) = foldl(_collect_symbols!, exprs; init = Set{Symbol}())

function _forwarder_typevars(passed, whereparams)
    used = _syntax_symbols(passed)
    params = []
    for (i, param) in enumerate(whereparams)
        name = param isa Symbol ? param : param.head === :comparison ? param.args[3] : param.args[1]
        if name in used || name in _syntax_symbols(@view whereparams[(i + 1):end])
            push!(params, param)
        end
    end
    return params
end

function _optional_binders(binder, target, pos_specs, whereparams)
    bindings = Expr[]
    optional = findall(p -> p.has_default, pos_specs)
    isempty(optional) && return bindings
    for i in optional
        passed = pos_specs[1:(i - 1)]
        absent = pos_specs[i:last(optional)]
        defaults = [p.default for p in absent]
        # Match Julia's optional-positional-defs lowering. It forwards all
        # remaining defaults unless one mentions an omitted argument's syntax.
        absent_args = _param_impl_expr.(absent)
        if !isdisjoint(_syntax_symbols(defaults), _syntax_symbols(absent_args))
            defaults = defaults[1:1]
        end

        kwargs = gensym(:kwargs)
        args = _param_impl_expr.(passed)
        sig = Expr(:call, binder, Expr(:parameters, Expr(:..., kwargs)), args...)
        typevars = _forwarder_typevars(args, whereparams)
        isempty(typevars) || (sig = Expr(:where, sig, typevars...))
        body = Expr(
            :call,
            GlobalRef(Stash, :_bind_call),
            Expr(:parameters, Expr(:..., kwargs)),
            target,
            (p.var for p in passed)...,
            defaults...,
        )
        push!(bindings, Expr(:function, sig, body))
    end
    return bindings
end

function _canonical_signature(pos_specs, whereparams)
    pos_strs = String[]
    for p in pos_specs
        tstr = p.type === nothing ? "Any" : string(_strip_linenums(p.type))
        push!(pos_strs, p.variadic ? string(tstr, "...") : tstr)
    end
    sig = string("(", join(pos_strs, ", "), ")")
    if !isempty(whereparams)
        wstrs = [string(_strip_linenums(w)) for w in whereparams]
        sig = string(sig, " where {", join(wstrs, ", "), "}")
    end
    return sig
end

function _is_valid_func_name(name)
    return name isa Symbol || (name isa Expr && name.head === :.)
end

function _expand_declaration(opts, name, mod::Module)
    haskey(opts, :ignore) && throw(ArgumentError("@stash declaration does not accept `ignore`"))
    name isa Symbol || throw(ArgumentError("invalid @stash declaration name: $(name)"))

    dir_expr = get(opts, :directory, ".stash")
    ver_expr = get(opts, :version, "1")
    ns_expr = get(opts, :namespace, Expr(:call, GlobalRef(Stash, :_DefaultNamespace)))
    cfg_sym = gensym(:stash_cfg)

    return quote
        function $(esc(name)) end
        local $(esc(cfg_sym)) = $(GlobalRef(Stash, :_prepare_declaration))(
            $(esc(name)),
            $(esc(dir_expr)),
            $(esc(ns_expr)),
            $(esc(ver_expr)),
        )
        $(GlobalRef(Stash, :cache_config))(::typeof($(esc(name)))) = $(esc(cfg_sym))
        $(GlobalRef(Stash, :_stash_declared))(::typeof($(esc(name)))) = true
        $(esc(name))
    end
end

function _expand_definition(opts, def, mod::Module)
    haskey(def, :name) || throw(ArgumentError("anonymous functions are not supported by @stash"))
    name = def[:name]
    _is_valid_func_name(name) || throw(ArgumentError("unsupported function name in @stash: $(name)"))

    raw_args = get(def, :args, Any[])
    raw_kwargs = get(def, :kwargs, Any[])
    whereparams = get(def, :whereparams, Any[])
    has_rtype = haskey(def, :rtype)

    anon_counter = Ref(0)
    pos_specs = [
        _parse_pos_param(
            a isa Expr && a.head === :kw ? Expr(:kw, a.args[1], macroexpand(mod, a.args[2])) : a,
            anon_counter,
        ) for a in raw_args
    ]
    kw_specs = [_parse_kw_param(k) for k in raw_kwargs]
    all_specs = vcat(pos_specs, kw_specs)

    declared_names = Tuple(p.name for p in all_specs if p.name !== nothing)
    all_names = Tuple(p.name === nothing ? Symbol("") : p.name for p in all_specs)
    sig_desc = _canonical_signature(pos_specs, whereparams)

    wrapper_args = Any[_param_wrapper_expr(p) for p in pos_specs]
    wrapper_kwargs = Any[_param_wrapper_expr(p) for p in kw_specs]
    impl_args = Any[_param_impl_expr(p) for p in all_specs]

    retained_pair_exprs = Any[]
    bound_arg_exprs = Any[]
    for p in pos_specs
        nsym = p.name === nothing ? Symbol("") : p.name
        push!(retained_pair_exprs, :(($(QuoteNode(nsym)), $(p.var))))
        push!(bound_arg_exprs, p.var)
    end
    for p in kw_specs
        val_expr = p.variadic ? :(Base.NamedTuple($(p.var))) : p.var
        push!(retained_pair_exprs, :(($(QuoteNode(p.name)), $(val_expr))))
        push!(bound_arg_exprs, p.var)
    end
    retained_tuple_expr = Expr(:tuple, retained_pair_exprs...)
    bound_tuple_expr = Expr(:tuple, bound_arg_exprs...)

    impl_sym = gensym(:stash_impl)
    binder_sym = gensym(:stash_binder)
    target_sym = gensym(:stash_target)
    mask_sym = gensym(:stash_mask)
    before_sym = gensym(:stash_before)
    cfg_sym = gensym(:stash_cfg)
    ret_sym = gensym(:stash_ret)

    impl_def = Dict{Symbol, Any}(
        :head => :function,
        :name => impl_sym,
        :args => impl_args,
        :body => def[:body],
    )
    !isempty(whereparams) && (impl_def[:whereparams] = whereparams)
    has_rtype && (impl_def[:rtype] = def[:rtype])
    impl_expr = esc(combinedef(impl_def))

    binder_body = quote
        local $(ret_sym) = $(GlobalRef(Stash, :_filter_retained))(
            $(mask_sym),
            $(retained_tuple_expr),
        )
        return $(GlobalRef(Stash, :BoundCall))(
            $(impl_sym),
            $(sig_desc),
            $(ret_sym),
            $(bound_tuple_expr),
        )
    end
    binder_def = Dict{Symbol, Any}(
        :head => :function,
        :name => binder_sym,
        :args => Any[p.variadic ? Expr(:..., p.var) : _param_impl_expr(p) for p in pos_specs],
        :kwargs => wrapper_kwargs,
        :body => binder_body,
    )
    !isempty(whereparams) && (binder_def[:whereparams] = whereparams)
    binder_expr = esc(combinedef(binder_def))
    optional_binders = map(esc, _optional_binders(binder_sym, target_sym, pos_specs, whereparams))

    wrapper_body = quote
        local $(ret_sym) = $(GlobalRef(Stash, :_filter_retained))(
            $(mask_sym),
            $(retained_tuple_expr),
        )
        return $(GlobalRef(Stash, :_stash_call))(
            $(target_sym),
            $(impl_sym),
            $(sig_desc),
            $(ret_sym),
            $(bound_tuple_expr),
        )
    end
    wrapper_def = Dict{Symbol, Any}(
        :head => :function,
        :name => name,
        :args => wrapper_args,
        :kwargs => wrapper_kwargs,
        :body => wrapper_body,
    )
    !isempty(whereparams) && (wrapper_def[:whereparams] = whereparams)
    wrapper_expr = esc(combinedef(wrapper_def))

    has_shared_opts =
        haskey(opts, :directory) || haskey(opts, :namespace) || haskey(opts, :version)
    dir_expr = get(opts, :directory, ".stash")
    ver_expr = get(opts, :version, "1")
    ns_expr = get(opts, :namespace, Expr(:call, GlobalRef(Stash, :_DefaultNamespace)))
    ignore_expr = get(opts, :ignore, ())

    is_sym_name = name isa Symbol
    check_allowed_expr = if is_sym_name
        quote
            if Base.isdefined($(mod), $(QuoteNode(name)))
                $(GlobalRef(Stash, :_check_method_allowed))(
                    $(esc(name)),
                    $(has_shared_opts),
                    $(sig_desc),
                )
            end
        end
    else
        quote
            $(GlobalRef(Stash, :_check_method_allowed))(
                $(esc(name)),
                $(has_shared_opts),
                $(sig_desc),
            )
        end
    end

    precheck_config_expr = if is_sym_name
        quote
            local $(esc(cfg_sym)) = if !Base.isdefined($(mod), $(QuoteNode(name))) || !$(GlobalRef(Stash, :_stash_declared))($(esc(name)))
                $(GlobalRef(Stash, :_prepare_inline_config))(
                    $(mod),
                    $(QuoteNode(name)),
                    Base.isdefined($(mod), $(QuoteNode(name))) ? $(esc(name)) : nothing,
                    $(esc(dir_expr)),
                    $(esc(ns_expr)),
                    $(esc(ver_expr)),
                )
            else
                nothing
            end
        end
    else
        quote
            local $(esc(cfg_sym)) = if !$(GlobalRef(Stash, :_stash_declared))($(esc(name)))
                $(GlobalRef(Stash, :_prepare_inline_config))(
                    $(mod),
                    $(QuoteNode(name)),
                    $(esc(name)),
                    $(esc(dir_expr)),
                    $(esc(ns_expr)),
                    $(esc(ver_expr)),
                )
            else
                nothing
            end
        end
    end

    has_keywords = !isempty(kw_specs)
    snapshot = :($(GlobalRef(Stash, :_wrapper_methods))($(esc(name)), $(has_keywords)))
    before_expr = if is_sym_name
        :(Base.isdefined($(mod), $(QuoteNode(name))) ? $(snapshot) : Set{Method}())
    else
        snapshot
    end
    registry = esc(_BINDER_REGISTRY)

    return quote
        local $(esc(mask_sym)) = $(GlobalRef(Stash, :_validate_ignore))(
            $(esc(ignore_expr)),
            $(QuoteNode(declared_names)),
            $(QuoteNode(all_names)),
        )
        $(check_allowed_expr)
        $(precheck_config_expr)
        $(impl_expr)
        $(binder_expr)
        $(optional_binders...)
        local $(esc(before_sym)) = $(before_expr)
        $(wrapper_expr)
        const $(esc(target_sym)) = $(esc(name))
        if !Base.isdefined($(mod), $(QuoteNode(_BINDER_REGISTRY)))
            const $(registry) = IdDict{Method, Function}()
        end
        $(GlobalRef(Stash, :_register_methods!))(
            $(registry),
            $(esc(name)),
            $(esc(before_sym)),
            $(esc(binder_sym)),
            $(has_keywords),
        )
        if $(esc(cfg_sym)) !== nothing
            $(GlobalRef(Stash, :cache_config))(::typeof($(esc(name)))) = $(esc(cfg_sym))
            $(GlobalRef(Stash, :_inline_signature))(::typeof($(esc(name)))) = $(sig_desc)
        end
        $(esc(name))
    end
end

"""
    @stash [options...] function f end
    @stash [options...] function f(args...; kwargs...) ... end
    @stash [options...] f(args...; kwargs...) = ...

Persistently memoize a deterministic Julia method (or configure a generic
function for multiple cached methods) on disk using SHA-256 argument keys and
atomic JLD2 snapshots.

## Options
- `directory::AbstractString = ".stash"`: generic-function option; nonempty
  root directory where entries are stored.
- `namespace::AbstractString = "<Module>.<name>"`: generic-function option;
  subdirectory identifying the function. Use a stable explicit `namespace` in
  notebooks such as Pluto where module names are ephemeral.
- `version::AbstractString = "1"`: generic-function option; manual cache
  version. Bump `version` whenever the implementation, dependencies, key
  projections, or stored result types change.
- `ignore::Tuple{Vararg{Symbol}} = ()`: method-level option; tuple of declared
  parameter names excluded from the cache key. Ignored parameters must not
  affect the return value.

## Forms
- **Inline (single cached method):** pass `directory`, `namespace`, `version`,
  and/or `ignore` directly on the method definition.
- **Declaration (multiple cached methods):** declare shared options once with
  `@stash [directory=...] [namespace=...] [version=...] function f end`, then
  attach `@stash [ignore=(...)]` to each cached method. Uncached overloads can
  be defined normally without `@stash`.
"""
macro stash(args...)
    isempty(args) && throw(ArgumentError("@stash requires a function declaration or definition"))
    expr = args[end]
    opts = _parse_stash_options(args[1:(end - 1)])

    def = try
        splitdef(expr)
    catch err
        throw(ArgumentError("unsupported @stash expression: $(sprint(showerror, err))"))
    end

    if !haskey(def, :args) && !haskey(def, :body)
        return _expand_declaration(opts, def[:name], __module__)
    end
    return _expand_definition(opts, def, __module__)
end

"""
    @from_cache f(args...; kwargs...)

Read a cached result without running the function body. Equivalent to
[`Stash.load(f, args...; kwargs...)`](@ref Stash.load). A missing entry raises
[`Stash.CacheMissError`](@ref).

```julia
result = @from_cache simulate(x; seed = 42)
```
"""
macro from_cache(call)
    Meta.isexpr(call, :call) || throw(ArgumentError("@from_cache expects a function call"))
    args = copy(call.args)
    # Julia stores semicolon keywords immediately after the callee.
    if length(args) > 1 && Meta.isexpr(args[2], :parameters)
        args[1], args[2] = args[2], args[1]
    end
    return esc(Expr(:call, GlobalRef(Stash, :load), args...))
end
