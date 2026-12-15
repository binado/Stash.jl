julia := env_var_or_default("JULIA", "julia")

default:
    just --list

instantiate:
    {{julia}} --project=. -e 'using Pkg; Pkg.instantiate()'

test:
    {{julia}} --project=. -e 'using Pkg; Pkg.test()'

docs:
    {{julia}} --project=docs -e 'using Pkg; Pkg.instantiate()'
    {{julia}} --project=docs docs/make.jl

fmt:
    {{julia}} --project=@runic -e 'using Runic; exit(Runic.main(ARGS))' -- -i src test docs

check-format:
    {{julia}} --project=@runic -e 'using Runic; exit(Runic.main(ARGS))' -- --check src test docs
