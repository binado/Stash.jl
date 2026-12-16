# Macro expansion, configuration registration, and call binding for `@stash`.
#
# A definition such as `@stash f(x) = body` expands, in this order, to:
#
#   1. `mask`       validate `ignore` and compute the retained-argument mask;
#   2. checks       reject conflicts with an existing declaration or method, and
#                   compute the inline `cfg` (`nothing` if a declaration exists);
#   3. `impl`       a gensym'd function holding the original body;
#   4. `binder`     a gensym'd function (plus one per optional-argument arity)
#                   that returns a `BoundCall` without running the body;
#   5. `before`     snapshot of `f`'s existing methods;
#   6. wrapper      the user-visible `f(x)`, which calls `stash_call`;
#   7. `target`     a const alias of `f` handed to `stash_call` for config lookup;
#   8. registration add the binder to the module's `BINDER_REGISTRY`, keyed by
#                   the methods the wrapper added (the difference from `before`),
#                   then define the `cache_config` method for inline cached methods.
#
# Order matters: validation must run before any method is defined so a failed
# `@stash` leaves no partial state; `before` must be taken before the wrapper
# exists so that registration sees only the new methods; and the registry needs
# those methods, so it is populated after the wrapper is defined.

struct BoundCall{F, R <: Tuple, A <: Tuple}
    impl::F
    signature::String
    retained::R
    args::A
end

const BINDER_LOCK = ReentrantLock()
const BINDER_REGISTRY = Symbol("#stash_method_binders#")

stash_declared(::Any) = false
inline_signature(::Any) = nothing
has_stash_config(f) = cache_config(f) !== nothing

function lookup_binder(m::Method)
    isdefined(m.module, BINDER_REGISTRY) || return nothing
    return lock(BINDER_LOCK) do
        get(getfield(m.module, BINDER_REGISTRY), m, nothing)
    end
end

function wrapper_methods(f, has_keywords)
    found = Set(methods(f))
    if has_keywords
        union!(found, methods(Core.kwcall, Tuple{NamedTuple, typeof(f), Vararg{Any}}))
    end
    return found
end

function register_methods!(registry, f, before, binder, has_keywords)
    added = setdiff(wrapper_methods(f, has_keywords), before)
    return lock(BINDER_LOCK) do
        for m in added
            registry[m] = binder
        end
        nothing
    end
end

function bind_call(f::Function, args...; kwargs...)
    if isempty(kwargs)
        target, values = f, args
    else
        target, values = Core.kwcall, (NamedTuple(kwargs), f, args...)
    end
    types = Base.typesof(values...)
    hasmethod(target, types) || throw(MethodError(target, values))
    m = which(target, types)
    binder = lookup_binder(m)
    binder === nothing && throw(
        ArgumentError("call to $(f) does not target a @stash-cached method")
    )
    return binder(args...; kwargs...)::BoundCall
end

struct CacheMiss end

# `Core.Compiler.return_type` is not public API, but its use here is sound: the
# result may only over-approximate the true return type (e.g. `Any` when
# inference gives up), and it is only used for `isa` checks and type assertions
# on values that were actually produced, never to skip or alter computation.
@inline function infer_return_type(f::F, ::Type{A}) where {F, A <: Tuple}
    return Core.Compiler.return_type(f, A)
end

function is_enoent(err)
    if err isa SystemError
        return err.errnum == Base.Libc.ENOENT
    elseif err isa Base.IOError
        return err.code == Base.UV_ENOENT
    end
    return false
end

function try_read_entry(
        cfg::CacheConfig,
        path::String,
        digest::String,
        expected_type::Type;
        strict::Bool = true,
    )
    check_entry_target(cfg, digest) || return CacheMiss()
    io = try
        open(path, "r")
    catch err
        is_enoent(err) && return CacheMiss()
        rethrow()
    end
    try
        return read_snapshot(io, path, digest, expected_type; strict)
    finally
        close(io)
    end
end

@inline retained_pairs(retained::Tuple) = map(kv -> kv[1] => kv[2], retained)

function stash_call(
        f::F,
        impl::Impl,
        signature::String,
        retained::R,
        args::A,
    ) where {F, Impl, R <: Tuple, A <: Tuple}
    cfg = resolve_cache_config(f)
    digest = call_digest(cfg, signature, retained_pairs(retained))
    path = entry_path(cfg, digest)
    T = infer_return_type(impl, A)
    hit = try_read_entry(cfg, path, digest, T; strict = false)
    if hit isa Union{CacheMiss, Unrestorable}
        result = impl(args...)
        publish_atomic(tmp -> write_snapshot(tmp, digest, result), path)
        return result
    end
    return hit::T
end

struct DefaultNamespace end

function prepare_declaration(f, directory, namespace, version)
    f isa Function || throw(ArgumentError("@stash target must be a Function"))
    stash_declared(f) && throw(ArgumentError("duplicate @stash declaration for $(f)"))
    has_stash_config(f) && throw(
        ArgumentError(
            "cannot add @stash declaration for $(f) after inline @stash method definition"
        ),
    )
    ns = namespace isa DefaultNamespace ? string(parentmodule(f), ".", nameof(f)) : namespace
    return validate_config(directory, ns, version)
end

function prepare_inline_config(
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
    ns = if !(namespace isa DefaultNamespace)
        namespace
    elseif f !== nothing
        string(parentmodule(f), ".", nameof(f))
    else
        string(mod, ".", name_sym)
    end
    return validate_config(directory, ns, version)
end

function check_method_allowed(f, has_shared_opts::Bool, sig_desc::String)
    f isa Function || throw(ArgumentError("@stash target must be a Function"))
    if stash_declared(f)
        has_shared_opts && throw(
            ArgumentError(
                "shared @stash options (directory, namespace, version) cannot be set on a method when a @stash declaration already exists for $(f)"
            ),
        )
        return nothing
    end
    previous = inline_signature(f)
    if previous !== nothing && previous != sig_desc
        throw(
            ArgumentError(
                "a @stash declaration is required before adding a second cached method to $(f)"
            ),
        )
    end
    return nothing
end

function validate_ignore(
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

@inline filter_retained(::Tuple{}, ::Tuple{}) = ()
@inline function filter_retained(
        mask::Tuple{Bool, Vararg{Bool}},
        pairs::Tuple{Any, Vararg{Any}},
    )
    rest = filter_retained(Base.tail(mask), Base.tail(pairs))
    return first(mask) ? (first(pairs), rest...) : rest
end

function parse_stash_options(raw_opts)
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

function strip_linenums(ex)
    ex isa Expr || return ex
    new_args = Any[]
    for a in ex.args
        a isa LineNumberNode && continue
        push!(new_args, strip_linenums(a))
    end
    return Expr(ex.head, new_args...)
end

function is_vararg_type(tex)
    tex === :Vararg && return true
    tex isa Expr || return false
    if tex.head === :curly && !isempty(tex.args)
        return is_vararg_type(tex.args[1])
    end
    if tex.head === :. && length(tex.args) == 2 && tex.args[1] === :Base && tex.args[2] == QuoteNode(:Vararg)
        return true
    end
    return false
end

# One parsed parameter of a `@stash` method definition. `name` is `nothing` for
# anonymous parameters (`::T`); `var` is the symbol used in generated code (a
# gensym for anonymous parameters). A comment, not a docstring: Documenter
# requires every docstring to appear in the manual, and this type is internal.
struct ParamSpec
    name::Union{Symbol, Nothing}
    var::Symbol
    type::Any
    default::Any
    has_default::Bool
    variadic::Bool
end

ParamSpec(name, var, type = nothing; variadic::Bool = false) =
    ParamSpec(name, var, type, nothing, false, variadic)

with_default(p::ParamSpec, default) =
    ParamSpec(p.name, p.var, p.type, default, true, false)

function parse_pos_param(arg, anon_counter::Ref{Int})
    if arg isa Symbol
        return ParamSpec(arg, arg)
    elseif arg isa Expr && arg.head === :kw && length(arg.args) == 2
        inner = parse_pos_param(arg.args[1], anon_counter)
        inner.variadic && throw(ArgumentError("variadic parameter cannot have a default value"))
        return with_default(inner, arg.args[2])
    elseif arg isa Expr && arg.head === :(::)
        if length(arg.args) == 1
            tex = arg.args[1]
            is_vararg_type(tex) && throw(ArgumentError("typed varargs are not supported by @stash"))
            anon_counter[] += 1
            return ParamSpec(nothing, gensym(Symbol("arg#", anon_counter[])), tex)
        elseif length(arg.args) == 2
            lhs, tex = arg.args[1], arg.args[2]
            is_vararg_type(tex) && throw(ArgumentError("typed varargs are not supported by @stash"))
            lhs isa Symbol || throw(ArgumentError("argument destructuring is not supported by @stash"))
            return ParamSpec(lhs, lhs, tex)
        end
    elseif arg isa Expr && arg.head === :(...) && length(arg.args) == 1
        inner = arg.args[1]
        inner isa Symbol || throw(ArgumentError("typed varargs are not supported by @stash"))
        return ParamSpec(inner, inner; variadic = true)
    end
    throw(ArgumentError("unsupported positional parameter in @stash: $(arg)"))
end

function parse_kw_param(kw)
    if kw isa Symbol
        return ParamSpec(kw, kw)
    elseif kw isa Expr && kw.head === :kw && length(kw.args) == 2
        inner = parse_kw_param(kw.args[1])
        inner.variadic && throw(ArgumentError("variadic keyword parameter cannot have a default value"))
        return with_default(inner, kw.args[2])
    elseif kw isa Expr && kw.head === :(::) && length(kw.args) == 2
        lhs, tex = kw.args[1], kw.args[2]
        lhs isa Symbol || throw(ArgumentError("unsupported keyword parameter in @stash: $(kw)"))
        return ParamSpec(lhs, lhs, tex)
    elseif kw isa Expr && kw.head === :(...) && length(kw.args) == 1
        inner = kw.args[1]
        inner isa Symbol || throw(ArgumentError("unsupported variadic keyword parameter in @stash: $(kw)"))
        return ParamSpec(inner, inner; variadic = true)
    end
    throw(ArgumentError("unsupported keyword parameter in @stash: $(kw)"))
end

function param_wrapper_expr(p::ParamSpec)
    p.variadic && return Expr(:..., p.var)
    base = p.type === nothing ? p.var : Expr(:(::), p.var, p.type)
    return p.has_default ? Expr(:kw, base, p.default) : base
end

function param_impl_expr(p::ParamSpec)
    return p.type === nothing ? p.var : Expr(:(::), p.var, p.type)
end

# Positional parameter as it appears in the binder: variadics keep their `...`.
param_binder_expr(p::ParamSpec) = p.variadic ? Expr(:..., p.var) : param_impl_expr(p)

function collect_symbols!(symbols, ex)
    if ex isa Symbol
        push!(symbols, ex)
    elseif ex isa Expr && ex.head !== :quote
        for arg in ex.args
            collect_symbols!(symbols, arg)
        end
    end
    return symbols
end

syntax_symbols(exprs) = foldl(collect_symbols!, exprs; init = Set{Symbol}())

function forwarder_typevars(passed, whereparams)
    used = syntax_symbols(passed)
    params = []
    for (i, param) in enumerate(whereparams)
        name = param isa Symbol ? param : param.head === :comparison ? param.args[3] : param.args[1]
        if name in used || name in syntax_symbols(@view whereparams[(i + 1):end])
            push!(params, param)
        end
    end
    return params
end

function optional_binders(binder, target, pos_specs, whereparams)
    bindings = Expr[]
    optional = findall(p -> p.has_default, pos_specs)
    isempty(optional) && return bindings
    for i in optional
        passed = pos_specs[1:(i - 1)]
        absent = pos_specs[i:last(optional)]
        defaults = [p.default for p in absent]
        # Match Julia's optional-positional-defs lowering. It forwards all
        # remaining defaults unless one mentions an omitted argument's syntax.
        absent_args = param_impl_expr.(absent)
        if !isdisjoint(syntax_symbols(defaults), syntax_symbols(absent_args))
            defaults = defaults[1:1]
        end

        kwargs = gensym(:kwargs)
        args = param_impl_expr.(passed)
        sig = Expr(:call, binder, Expr(:parameters, Expr(:..., kwargs)), args...)
        typevars = forwarder_typevars(args, whereparams)
        isempty(typevars) || (sig = Expr(:where, sig, typevars...))
        body = Expr(
            :call,
            GlobalRef(Stash, :bind_call),
            Expr(:parameters, Expr(:..., kwargs)),
            target,
            (p.var for p in passed)...,
            defaults...,
        )
        push!(bindings, Expr(:function, sig, body))
    end
    return bindings
end

function canonical_signature(pos_specs, whereparams)
    pos_strs = String[]
    for p in pos_specs
        tstr = p.type === nothing ? "Any" : string(strip_linenums(p.type))
        push!(pos_strs, p.variadic ? string(tstr, "...") : tstr)
    end
    sig = string("(", join(pos_strs, ", "), ")")
    if !isempty(whereparams)
        wstrs = [string(strip_linenums(w)) for w in whereparams]
        sig = string(sig, " where {", join(wstrs, ", "), "}")
    end
    return sig
end

function is_valid_func_name(name)
    return name isa Symbol || (name isa Expr && name.head === :.)
end

function expand_declaration(opts, name, mod::Module)
    haskey(opts, :ignore) && throw(ArgumentError("@stash declaration does not accept `ignore`"))
    name isa Symbol || throw(ArgumentError("invalid @stash declaration name: $(name)"))

    dir_expr = get(opts, :directory, ".stash")
    ver_expr = get(opts, :version, "1")
    ns_expr = get(opts, :namespace, Expr(:call, GlobalRef(Stash, :DefaultNamespace)))
    cfg_sym = gensym(:stash_cfg)

    return quote
        function $(esc(name)) end
        local $(esc(cfg_sym)) = $(GlobalRef(Stash, :prepare_declaration))(
            $(esc(name)),
            $(esc(dir_expr)),
            $(esc(ns_expr)),
            $(esc(ver_expr)),
        )
        $(GlobalRef(Stash, :cache_config))(::typeof($(esc(name)))) = $(esc(cfg_sym))
        $(GlobalRef(Stash, :stash_declared))(::typeof($(esc(name)))) = true
        $(esc(name))
    end
end

# Assemble a `function` definition expression with MacroTools' `combinedef`.
function definition_expr(name, args, body, whereparams; kwargs = nothing, rtype = nothing)
    d = Dict{Symbol, Any}(:head => :function, :name => name, :args => args, :body => body)
    kwargs === nothing || (d[:kwargs] = kwargs)
    isempty(whereparams) || (d[:whereparams] = whereparams)
    rtype === nothing || (d[:rtype] = rtype)
    return combinedef(d)
end

# Tuples of `(name, value)` pairs that feed the cache key, and of the bound
# argument values, in declaration order (positionals first, then keywords).
function retained_exprs(pos_specs, kw_specs)
    pair_exprs = Any[]
    bound_exprs = Any[]
    for p in pos_specs
        nsym = p.name === nothing ? Symbol("") : p.name
        push!(pair_exprs, :(($(QuoteNode(nsym)), $(p.var))))
        push!(bound_exprs, p.var)
    end
    for p in kw_specs
        val_expr = p.variadic ? :(Base.NamedTuple($(p.var))) : p.var
        push!(pair_exprs, :(($(QuoteNode(p.name)), $(val_expr))))
        push!(bound_exprs, p.var)
    end
    return Expr(:tuple, pair_exprs...), Expr(:tuple, bound_exprs...)
end

# `local ret = filter_retained(mask, retained)`, shared by binder and wrapper bodies.
function retained_binding_expr(syms, retained_tuple_expr)
    return :(
        local $(syms.ret) = $(GlobalRef(Stash, :filter_retained))(
            $(syms.mask),
            $(retained_tuple_expr),
        )
    )
end

function impl_definition_expr(def, all_specs, whereparams, syms)
    impl_args = Any[param_impl_expr(p) for p in all_specs]
    rtype = get(def, :rtype, nothing)
    return esc(definition_expr(syms.impl, impl_args, def[:body], whereparams; rtype))
end

function binder_definition_expr(pos_specs, kw_specs, whereparams, syms, sig_desc, retained_tuple_expr, bound_tuple_expr)
    body = quote
        $(retained_binding_expr(syms, retained_tuple_expr))
        return $(GlobalRef(Stash, :BoundCall))(
            $(syms.impl),
            $(sig_desc),
            $(syms.ret),
            $(bound_tuple_expr),
        )
    end
    kwargs = Any[param_wrapper_expr(p) for p in kw_specs]
    args = Any[param_binder_expr(p) for p in pos_specs]
    return esc(definition_expr(syms.binder, args, body, whereparams; kwargs))
end

function wrapper_definition_expr(name, pos_specs, kw_specs, whereparams, syms, sig_desc, retained_tuple_expr, bound_tuple_expr)
    body = quote
        $(retained_binding_expr(syms, retained_tuple_expr))
        return $(GlobalRef(Stash, :stash_call))(
            $(syms.target),
            $(syms.impl),
            $(sig_desc),
            $(syms.ret),
            $(bound_tuple_expr),
        )
    end
    args = Any[param_wrapper_expr(p) for p in pos_specs]
    kwargs = Any[param_wrapper_expr(p) for p in kw_specs]
    return esc(definition_expr(name, args, body, whereparams; kwargs))
end

# Reject methods that conflict with an existing declaration or cached method.
function check_allowed_expr(name, mod, has_shared_opts, sig_desc)
    check = quote
        $(GlobalRef(Stash, :check_method_allowed))(
            $(esc(name)),
            $(has_shared_opts),
            $(sig_desc),
        )
    end
    name isa Symbol || return check
    return quote
        if Base.isdefined($(mod), $(QuoteNode(name)))
            $check
        end
    end
end

# Validate and compute the inline configuration, unless a `@stash` declaration
# for the function already supplies it (then the result is `nothing`).
function precheck_config_expr(name, mod, opts, syms)
    dir_expr = get(opts, :directory, ".stash")
    ver_expr = get(opts, :version, "1")
    ns_expr = get(opts, :namespace, Expr(:call, GlobalRef(Stash, :DefaultNamespace)))
    prepare(target) = :(
        $(GlobalRef(Stash, :prepare_inline_config))(
            $(mod),
            $(QuoteNode(name)),
            $target,
            $(esc(dir_expr)),
            $(esc(ns_expr)),
            $(esc(ver_expr)),
        )
    )
    if name isa Symbol
        return quote
            local $(esc(syms.cfg)) = if !Base.isdefined($(mod), $(QuoteNode(name))) || !$(GlobalRef(Stash, :stash_declared))($(esc(name)))
                $(prepare(:(Base.isdefined($(mod), $(QuoteNode(name))) ? $(esc(name)) : nothing)))
            else
                nothing
            end
        end
    end
    return quote
        local $(esc(syms.cfg)) = if !$(GlobalRef(Stash, :stash_declared))($(esc(name)))
            $(prepare(esc(name)))
        else
            nothing
        end
    end
end

# Snapshot of the function's methods before the wrapper is defined, so that
# registration can tell which methods the wrapper added.
function methods_before_expr(name, mod, has_keywords)
    snapshot = :($(GlobalRef(Stash, :wrapper_methods))($(esc(name)), $(has_keywords)))
    name isa Symbol || return snapshot
    return :(Base.isdefined($(mod), $(QuoteNode(name))) ? $(snapshot) : Set{Method}())
end

# Register the binder for the wrapper's methods in the module's registry and,
# for inline definitions, install the cache configuration.
function registration_expr(name, mod, syms, sig_desc, has_keywords)
    registry = esc(BINDER_REGISTRY)
    return quote
        if !Base.isdefined($(mod), $(QuoteNode(BINDER_REGISTRY)))
            const $(registry) = IdDict{Method, Function}()
        end
        $(GlobalRef(Stash, :register_methods!))(
            $(registry),
            $(esc(name)),
            $(esc(syms.before)),
            $(esc(syms.binder)),
            $(has_keywords),
        )
        if $(esc(syms.cfg)) !== nothing
            $(GlobalRef(Stash, :cache_config))(::typeof($(esc(name)))) = $(esc(syms.cfg))
            $(GlobalRef(Stash, :inline_signature))(::typeof($(esc(name)))) = $(sig_desc)
        end
    end
end

function expand_definition(opts, def, mod::Module)
    haskey(def, :name) || throw(ArgumentError("anonymous functions are not supported by @stash"))
    name = def[:name]
    is_valid_func_name(name) || throw(ArgumentError("unsupported function name in @stash: $(name)"))

    whereparams = get(def, :whereparams, Any[])
    anon_counter = Ref(0)
    pos_specs = [
        parse_pos_param(
            a isa Expr && a.head === :kw ? Expr(:kw, a.args[1], macroexpand(mod, a.args[2])) : a,
            anon_counter,
        ) for a in get(def, :args, Any[])
    ]
    kw_specs = [parse_kw_param(k) for k in get(def, :kwargs, Any[])]
    all_specs = vcat(pos_specs, kw_specs)

    declared_names = Tuple(p.name for p in all_specs if p.name !== nothing)
    all_names = Tuple(p.name === nothing ? Symbol("") : p.name for p in all_specs)
    sig_desc = canonical_signature(pos_specs, whereparams)
    has_keywords = !isempty(kw_specs)
    has_shared_opts =
        haskey(opts, :directory) || haskey(opts, :namespace) || haskey(opts, :version)

    syms = (
        impl = gensym(:stash_impl),
        binder = gensym(:stash_binder),
        target = gensym(:stash_target),
        mask = gensym(:stash_mask),
        before = gensym(:stash_before),
        cfg = gensym(:stash_cfg),
        ret = gensym(:stash_ret),
    )
    retained_tuple, bound_tuple = retained_exprs(pos_specs, kw_specs)

    mask_expr = :(
        local $(esc(syms.mask)) = $(GlobalRef(Stash, :validate_ignore))(
            $(esc(get(opts, :ignore, ()))),
            $(QuoteNode(declared_names)),
            $(QuoteNode(all_names)),
        )
    )
    optional = map(esc, optional_binders(syms.binder, syms.target, pos_specs, whereparams))

    # Statement order matters; see the overview at the top of this file.
    return quote
        $(mask_expr)
        $(check_allowed_expr(name, mod, has_shared_opts, sig_desc))
        $(precheck_config_expr(name, mod, opts, syms))
        $(impl_definition_expr(def, all_specs, whereparams, syms))
        $(binder_definition_expr(pos_specs, kw_specs, whereparams, syms, sig_desc, retained_tuple, bound_tuple))
        $(optional...)
        local $(esc(syms.before)) = $(methods_before_expr(name, mod, has_keywords))
        $(wrapper_definition_expr(name, pos_specs, kw_specs, whereparams, syms, sig_desc, retained_tuple, bound_tuple))
        const $(esc(syms.target)) = $(esc(name))
        $(registration_expr(name, mod, syms, sig_desc, has_keywords))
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
    opts = parse_stash_options(args[1:(end - 1)])

    def = try
        splitdef(expr)
    catch err
        throw(ArgumentError("unsupported @stash expression: $(sprint(showerror, err))"))
    end

    if !haskey(def, :args) && !haskey(def, :body)
        return expand_declaration(opts, def[:name], __module__)
    end
    return expand_definition(opts, def, __module__)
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
