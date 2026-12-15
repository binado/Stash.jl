using Stash
using Documenter
using DocumenterVitepress

const REPOSITORY = "github.com/binado/Stash.jl"

makedocs(;
    root = @__DIR__,
    sitename = "Stash.jl",
    modules = [Stash],
    checkdocs = :all,
    format = DocumenterVitepress.MarkdownVitepress(;
        repo = REPOSITORY,
        devbranch = "main",
        devurl = "dev",
    ),
    pages = [
        "Home" => "index.md",
        "API reference" => "api/reference.md",
    ],
)

if get(ENV, "GITHUB_ACTIONS", "") == "true" && !isempty(get(ENV, "GITHUB_TOKEN", ""))
    DocumenterVitepress.deploydocs(;
        root = @__DIR__,
        repo = REPOSITORY,
        target = "build",
        branch = "gh-pages",
        devbranch = "main",
    )
end
