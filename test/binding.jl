using Stash
using Test

function _macro_arg_error(mod::Module, ex)
    try
        macroexpand(mod, ex)
        return nothing
    catch err
        return err isa LoadError ? err.error : err
    end
end

@testset "Binding and macro expansion" begin
    root = mktempdir()

    @testset "Macro syntax and unsupported definitions" begin
        mod = Module(:StashSyntaxErrors)
        Core.eval(mod, :(using Stash))

        @test _macro_arg_error(mod, :(@stash)) isa ArgumentError
        @test _macro_arg_error(mod, :(@from_cache x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash foo = "bar" f(x) = x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash version = "1" version = "2" f(x) = x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash "bad" f(x) = x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash ignore = (:x,) function f end)) isa ArgumentError

        @test _macro_arg_error(mod, :(@stash x -> x + 1)) isa ArgumentError
        @test _macro_arg_error(
            mod, :(
                @stash function (x)
                    return x + 1
                end
            )
        ) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash (obj::Int)(x) = x)) isa ArgumentError
        @test _macro_arg_error(
            mod, :(
                @stash map(1:3) do x
                    x + 1
                end
            )
        ) isa ArgumentError
        @test _macro_arg_error(
            mod, :(
                @stash @generated function g(x)
                    return :(x)
                end
            )
        ) isa ArgumentError

        @test _macro_arg_error(mod, :(@stash f((a, b)) = a + b)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash f(x::Int...) = x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash f(::Int...) = 1)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash f(x::Vararg{Int}) = x)) isa ArgumentError
        @test _macro_arg_error(mod, :(@stash f(x::Base.Vararg{Int}) = x)) isa ArgumentError
    end

    @testset "Declaration and configuration rules" begin
        mod = Module(:StashDeclRules)
        Core.eval(mod, :(using Stash))

        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash directory = "" f_bad_dir(x) = x),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash namespace = "a/b" f_bad_ns(x) = x),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash version = ".." f_bad_ver(x) = x),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash ignore = :x f_bad_ign1(x) = x),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash ignore = (1,) f_bad_ign2(x) = x),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash ignore = (:missing,) f_bad_ign3(x) = x),
        )

        # Inline single method with default config and runtime-evaluated options
        Core.eval(mod, :(custom_dir = "custom_cache"))
        Core.eval(mod, :(@stash single_default(x) = x + 1))
        cfg_default = Stash.cache_config(mod.single_default)
        @test cfg_default.directory == ".stash"
        @test cfg_default.namespace == string(mod, ".single_default")
        @test cfg_default.version == "1"

        Core.eval(
            mod,
            :(@stash directory = custom_dir namespace = "custom.ns" version = "7" single_custom(x) = x),
        )
        @test Stash.cache_config(mod.single_custom) ==
            Stash.CacheConfig("custom_cache", "custom.ns", "7")

        # Second cached method without declaration is rejected; uncached overload is allowed
        Core.eval(mod, :(@stash directory = $root inline_only(x::Vector) = sum(x)))
        Core.eval(mod, :(inline_only(x::Number) = x * 2))
        @test mod.inline_only(3) == 6
        @test mod.inline_only([1, 2]) == 3
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash inline_only(x::Matrix) = sum(x)),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash function inline_only end),
        )

        # Declaration followed by multiple cached methods and an uncached overload
        Core.eval(
            mod,
            :(@stash directory = $root namespace = "analysis.fit" version = "2" function fit end),
        )
        @test Stash.cache_config(mod.fit) ==
            Stash.CacheConfig(root, "analysis.fit", "2")
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash function fit end),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash version = "3" fit(x::Vector) = sum(x)),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash directory = "other" fit(x::Vector) = sum(x)),
        )
        @test_throws ArgumentError Core.eval(
            mod,
            :(@stash namespace = "other" fit(x::Vector) = sum(x)),
        )

        Core.eval(mod, :(@stash ignore = (:verbose,) fit(x::Vector; verbose = false) = sum(x)))
        Core.eval(mod, :(@stash fit(x::Matrix) = sum(x; dims = 1)))
        Core.eval(mod, :(fit(x::Number) = x))
        @test mod.fit([1, 2, 3]; verbose = true) == 6
        @test mod.fit([1 2; 3 4]) == [4 6]
        @test mod.fit(5) == 5
    end

    @testset "Canonical signature descriptors" begin
        mod = Module(:StashSignatures)
        Core.eval(mod, :(using Stash))

        Core.eval(mod, :(@stash function sigfn end))
        Core.eval(mod, :(@stash sigfn(x) = x))
        Core.eval(mod, :(@stash sigfn(x::Int, y = 2) = x + y))
        Core.eval(mod, :(@stash sigfn(x::Float64, y::Int) = x + y))
        Core.eval(mod, :(@stash sigfn(x::String, args...) = (x, args)))
        Core.eval(mod, :(@stash sigfn(x::T) where {T <: Integer} = x))
        Core.eval(mod, :(@stash sigfn(x::T) where {T <: AbstractFloat} = x))
        Core.eval(mod, :(@stash sigfn(::Symbol, y) = y))

        b_any = Stash._bind_call(mod.sigfn, :a)
        b_int_default = Stash._bind_call(mod.sigfn, 1)
        b_int_explicit = Stash._bind_call(mod.sigfn, 1, 2)
        b_vararg = Stash._bind_call(mod.sigfn, "hi", 1, 2)
        b_where_int = Stash._bind_call(mod.sigfn, Int8(3))
        b_where_flt = Stash._bind_call(mod.sigfn, Float32(3))
        b_anon = Stash._bind_call(mod.sigfn, :sym, 10)

        @test b_any.signature == "(Any)"
        @test b_int_default.signature == "(Int, Any)"
        @test b_int_explicit.signature == b_int_default.signature
        @test b_vararg.signature == "(String, Any...)"
        @test b_where_int.signature == "(T) where {T <: Integer}"
        @test b_where_flt.signature == "(T) where {T <: AbstractFloat}"
        @test b_where_int.signature != b_where_flt.signature
        @test b_anon.signature == "(Symbol, Any)"
        @test !occursin("#", b_anon.signature)
    end

    @testset "Defaults, keyword order, ignore, and variadic bundles" begin
        mod = Module(:StashBinding)
        Core.eval(mod, :(using Stash))

        Core.eval(mod, :(const default_hits = Ref(0)))
        Core.eval(
            mod,
            quote
                function next_default()
                    default_hits[] += 1
                    return default_hits[]
                end
                @stash directory = $root ignore = (:workers,) function sim(x, y = next_default(); seed = 42, workers = 4)
                    return (x, y, seed, workers)
                end
            end,
        )

        mod.default_hits[] = 0
        @test mod.sim(10) == (10, 1, 42, 4)
        @test mod.default_hits[] == 1

        b1 = Stash._bind_call(mod.sim, 10)
        @test mod.default_hits[] == 2
        @test b1.retained == ((:x, 10), (:y, 2), (:seed, 42))
        @test b1.args == (10, 2, 42, 4)

        # Keyword order normalizes to declaration order
        Core.eval(mod, :(@stash kwfn(x; a = 1, b = 2) = (x, a, b)))
        bk1 = Stash._bind_call(mod.kwfn, 5)
        bk2 = Stash._bind_call(mod.kwfn, 5; b = 2, a = 1)
        @test bk1.retained == ((:x, 5), (:a, 1), (:b, 2))
        @test bk1.retained == bk2.retained

        # Required keywords and Julia call errors
        Core.eval(mod, :(@stash reqkw(x; a::Int) = x + a))
        @test_throws UndefKeywordError mod.reqkw(1)
        @test_throws UndefKeywordError Stash._bind_call(mod.reqkw, 1)
        @test_throws TypeError mod.reqkw(1; a = "bad")
        @test_throws TypeError Stash._bind_call(mod.reqkw, 1; a = "bad")
        @test_throws MethodError Stash._bind_call(mod.reqkw, 1; a = 2, extra = 3)
        @test_throws MethodError Stash._bind_call(mod.reqkw, 1, 2)

        # Variadic bundles: args... as Tuple, kwargs... as ordered NamedTuple in key and Pairs in body
        Core.eval(
            mod,
            quote
                @stash directory = $root function varfn(x, args...; k = 1, kwargs...)
                    return (x, args, k, kwargs)
                end
                @stash ignore = (:args, :kwargs) function varign(x, args...; k = 1, kwargs...)
                    return (x, args, k, kwargs)
                end
            end,
        )

        bv_empty = Stash._bind_call(mod.varfn, 1)
        bv_pop1 = Stash._bind_call(mod.varfn, 1, 2, 3; a = 10, b = 20)
        bv_pop2 = Stash._bind_call(mod.varfn, 1, 2, 3; b = 20, a = 10)
        @test bv_empty.retained == ((:x, 1), (:args, ()), (:k, 1), (:kwargs, NamedTuple()))
        @test bv_pop1.retained == ((:x, 1), (:args, (2, 3)), (:k, 1), (:kwargs, (a = 10, b = 20)))
        @test bv_pop1.retained != bv_pop2.retained
        @test bv_pop1.args[4] isa Base.Pairs
        res_var = mod.varfn(1, 2, 3; b = 20, a = 10)
        @test res_var[4] isa Base.Pairs
        @test collect(pairs(res_var[4])) == [:b => 20, :a => 10]

        bi1 = Stash._bind_call(mod.varign, 1, 2, 3; a = 10, b = 20)
        bi2 = Stash._bind_call(mod.varign, 1; c = 30)
        @test bi1.retained == ((:x, 1), (:k, 1))
        @test bi1.retained == bi2.retained
        @test bi1.args[2] == (2, 3)
        @test bi1.args[4] isa Base.Pairs
    end

    @testset "Return annotations, where clauses, and uncached winners" begin
        mod = Module(:StashDispatch)
        Core.eval(mod, :(using Stash))

        Core.eval(
            mod,
            quote
                @stash directory = $root function typed_fn(x::T)::Float64 where {T <: Real}
                    return x + 1
                end

                @stash directory = $root function poly end
                @stash poly(x::Any, y::Int = 1) = (:broad, x, y)
                @stash poly(x::Int, y::Int) = (:specific_cached, x, y)
                poly(x::Number) = (:uncached_number, x)
            end,
        )

        @test @inferred(mod.typed_fn(2)) === 3.0
        @test mod.poly(3) === (:uncached_number, 3)
        @test mod.poly("hi") === (:broad, "hi", 1)
        @test mod.poly(3, 4) === (:specific_cached, 3, 4)
        @test mod.poly(3.0, 4) === (:broad, 3.0, 4)

        # Uncached winner must raise ArgumentError and never fall back to broader cached method
        @test_throws ArgumentError Stash._bind_call(mod.poly, 3)
        @test_throws ArgumentError Stash._bind_call(mod.poly, 3.5)

        # Broad cached optional-argument forwarder still binds when it is the winner
        b_broad = Stash._bind_call(mod.poly, "hi")
        @test b_broad.retained == ((:x, "hi"), (:y, 1))
        @test b_broad.signature == "(Any, Int)"

        # More-specific cached method wins over broader cached method
        b_spec = Stash._bind_call(mod.poly, 3, 4)
        @test b_spec.retained == ((:x, 3), (:y, 4))
        @test b_spec.signature == "(Int, Int)"
    end

    @testset "Optional and keyword dispatch winners" begin
        mod = Module(:StashForwarding)
        Core.eval(mod, :(using Stash))
        Core.eval(
            mod,
            quote
                const pos_hits = Ref(0)
                const kw_hits = Ref(0)
                next_pos() = (pos_hits[] += 1; 2)
                next_kw() = (kw_hits[] += 1; 7)

                @stash directory = $root function cached end
                @stash cached(x, y = next_pos()) = (:broad, x, y)
                @stash cached(x, y::Int) = (:specific, x, y)

                @stash directory = $root uncached(x, y = next_pos(), z = y + 1) = (:broad, x, y, z)
                uncached(x, y::Int) = (:uncached, x, y)

                @stash directory = $root function keyword end
                @stash keyword(x, y = next_pos(); seed = 0, tag = :none) = (:broad, x, y, seed, tag)
                @stash keyword(x::Int, y::Int; seed = next_kw(), tag = :none) = (:specific, x, y, seed, tag)
                keyword(x::Int) = :positional
            end,
        )

        @test mod.cached(3) === (:specific, 3, 2)
        @test mod.pos_hits[] == 1
        @test cachepath(mod.cached, 3) == cachepath(mod.cached, 3, 2)
        @test mod.pos_hits[] == 2
        @test refresh(mod.cached, 3) === (:specific, 3, 2)
        @test mod.pos_hits[] == 3

        @test mod.uncached(3) === (:uncached, 3, 2)
        @test mod.pos_hits[] == 4
        @test_throws ArgumentError refresh(mod.uncached, 3)
        @test mod.pos_hits[] == 5

        @test mod.keyword(3) === :positional
        @test_throws ArgumentError cachepath(mod.keyword, 3)
        @test mod.pos_hits[] == 5
        @test mod.keyword(3; tag = :test) === (:specific, 3, 2, 7, :test)
        @test (mod.pos_hits[], mod.kw_hits[]) == (6, 1)
        @test cachepath(mod.keyword, 3; tag = :test) ==
            cachepath(mod.keyword, 3, 2; tag = :test, seed = 7)
        @test (mod.pos_hits[], mod.kw_hits[]) == (7, 2)
        @test exists(mod.keyword, 3; tag = :test)
        @test (mod.pos_hits[], mod.kw_hits[]) == (8, 3)
        @test refresh(mod.keyword, 3; tag = :test) === (:specific, 3, 2, 7, :test)
        @test (mod.pos_hits[], mod.kw_hits[]) == (9, 4)
    end

    @testset "Parameters can share the function name" begin
        mod = Module(:StashShadowedName)
        Core.eval(mod, :(using Stash))
        Core.eval(mod, :(@stash directory = $root shadow(shadow = 1) = shadow))
        Core.eval(mod, :(@stash directory = $root kwshadow(; kwshadow = 2) = kwshadow))
        @test @inferred(mod.shadow()) == 1
        @test @inferred(mod.kwshadow(; kwshadow = 3)) == 3
        @test exists(mod.shadow, 1)
        @test exists(mod.kwshadow; kwshadow = 3)
    end
end
