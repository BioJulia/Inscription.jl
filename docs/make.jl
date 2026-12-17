using Documenter, Inscription

# This code is executed in the environment in which doctests in the package's
# docstrings run. Use it to define global variables that docstrings can refer
# to.
meta = quote
    using Inscription, BufferIO
    using MemoryViews: MemoryView
end

DocMeta.setdocmeta!(Inscription, :DocTestSetup, meta; recursive = true)

makedocs(;
    modules = [Inscription],
    repo = Documenter.Remotes.GitHub("BioJulia", "Inscription.jl"),
    sitename = "Inscription.jl",
    # The API reference is deliberately a single page, so exempt it from the size limits
    format = Documenter.HTML(; size_threshold_ignore = ["reference.md"]),
    doctest = true,
    pages = [
        "Inscription" => "index.md",
        "Reading and writing values" => "usage.md",
        "Choosing a codec" => "custom.md",
        "Codec examples" => "examples.md",
        "Working directly with buffers" => "performance.md",
        "Reference" => "reference.md",
    ],
    authors = "Jakob Nybo Andersen",
    checkdocs = :public,
)

deploydocs(;
    repo = "github.com/BioJulia/Inscription.jl.git",
    push_preview = true,
    deps = nothing,
    make = nothing,
)
