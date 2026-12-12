using AustralianElectricityMarkets
using AustralianElectricityMarketsData
using AustralianElectricityMarketsCache
using AustralianElectricityMarketsSimulations
using Documenter
using DocumenterVitepress
using JuMP
using PowerSimulations
using PowerSystems
using TOML

include(joinpath(@__DIR__, "frozen_pages.jl"))

DocMeta.setdocmeta!(
    AustralianElectricityMarkets,
    :DocTestSetup,
    :(using AustralianElectricityMarkets);
    recursive = true,
)

foreach(name -> copy_frozen_page(name, joinpath(@__DIR__, "src", "examples")), FROZEN_PAGES)

makedocs(;
    modules = [
        AustralianElectricityMarkets,
        AustralianElectricityMarkets.Readers,
        AustralianElectricityMarketsData,
        AustralianElectricityMarketsCache,
        AustralianElectricityMarketsSimulations,
        AustralianElectricityMarkets.BidTypeModule,
    ],
    authors = "Youssef Miftah <miftahyo@outlook.fr> and contributors",
    repo = "https://github.com/ymiftah/AustralianElectricityMarkets.jl/blob/{commit}{path}#{line}",
    sitename = "AEM.jl",
    source = "src",
    build = "build",
    format = DocumenterVitepress.MarkdownVitepress(
        repo = "https://github.com/ymiftah/AustralianElectricityMarkets.jl",
        devbranch = "main",
        devurl = "dev",
        inventory_version = TOML.parsefile(joinpath(@__DIR__, "..", "AustralianElectricityMarkets", "Project.toml"))["version"],
        # md_output_path = ".",  # for local test
        # build_vitepress = false  # for local test
    ),
    pages = [
        "Home" => "index.md",
        "Tutorials" => [
            "Intro to PowerSimulations.jl" => [
                "Economic dispatch in JuMP" => "examples/intro_jump.md",
                "Building a PowerSystems.jl System" => "examples/intro_psy.md",
                "Solving with PowerSimulations.jl" => "examples/intro_psi.md",
            ],
            "Regional dispatch with PowerSimulations.jl" => [
                "Economic dispatch" => "examples/economic_dispatch.md",
                "Market bids" => "examples/market_bids.md",
                "Interchanges" => "examples/interchanges.md",
                "Clearing with batteries" => "examples/clearing-with-batteries.md",
            ],
        ],
        "How-to guides" => [
            "Gather and manage market data" => "examples/gather_data.md",
            "Build a regional system" => "examples/build_system.md",
            "Run NEMDE dispatch" => "examples/run_nemde.md",
            "Closed-loop and multi-day runs" => "howto/closed_loop_and_multiday.md",
            "Inspect FCAS and generic constraints" => "howto/inspect_fcas_constraints.md",
            "Validate inputs and diagnose discrepancies" => "howto/diagnostics_and_validation.md",
            "NEMDE template presets" => [
                "Energy-only template" => "examples/template_energy_only.md",
                "Lossless interconnectors" => "examples/template_interconnected.md",
                "Interconnector losses" => "examples/template_losses.md",
                "FCAS markets" => "examples/template_fcas.md",
                "Generic constraints" => "examples/template_constraints.md",
            ],
            "Batch runs and benchmark" => "batch_run.md",
        ],
        "Explanation" => [
            "The National Electricity Market" => "examples/nem.md",
            "Data sources" => "explanation/data_sources.md",
            "Package architecture" => "explanation/architecture.md",
            "NEMDE formulation" => [
                "Overview" => "examples/nemde_model.md",
                "Energy bids and participants" => "examples/nemde_energy.md",
                "FCAS capability and co-optimisation" => "examples/nemde_fcas.md",
                "Interconnectors and losses" => "examples/nemde_interconnectors.md",
                "Fast-start dispatch" => "examples/nemde_fast_start.md",
                "Violations, tie-breaking and prices" => "examples/nemde_prices.md",
            ],
        ],
        "Reference" => [
            "Cache and data population" => "reference/cache_and_data.md",
            "Market and ISP readers" => "reference/readers.md",
            "System construction and types" => "reference/system_and_types.md",
            "NEMDE simulation and results" => "reference/simulations.md",
            "PSI formulation and container types" => "reference/formulation_types.md",
            "Public internals and market constants" => "reference/public_internals.md",
        ],
        "About" => [
            "Roadmap" => "roadmap.md",
            "Benchmark" => "benchmark.md",
            "Disclaimer" => "disclaimer.md",
        ],
    ],
    checkdocs = :exports,
    # clean = false, # for local test
)

DocumenterVitepress.deploydocs(;
    repo = "github.com/ymiftah/AustralianElectricityMarkets.jl",
    target = "build",
    push_preview = true,
    devbranch = "main",
    branch = "gh-pages",
)
