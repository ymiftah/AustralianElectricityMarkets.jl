# AustralianElectricityMarkets.jl

[![Stable Documentation](https://img.shields.io/badge/docs-stable-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/stable)
[![Development documentation](https://img.shields.io/badge/docs-dev-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev)
[![Test workflow status](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml/badge.svg?branch=main)](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/ymiftah/AustralianElectricityMarkets.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/ymiftah/AustralianElectricityMarkets.jl)
[![Docs workflow Status](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Documentation.yml/badge.svg?branch=main)](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Documentation.yml?query=branch%3Amain)
[![BestieTemplate](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/JuliaBesties/BestieTemplate.jl/main/docs/src/assets/badge.json)](https://github.com/JuliaBesties/BestieTemplate.jl)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

Julia monorepo for fetching AEMO NEMWEB (MMSDM) market data, constructing `PowerSystems.jl`
`System`s of the Australian National Electricity Market (NEM), and solving NEMDE dispatch
replicas with `PowerSimulations.jl`.

## Packages

| Package | Role |
| --- | --- |
| `AustralianElectricityMarketsCache` | Shared `HiveConfiguration`, `AEMDB` DuckDB wrapper, table specs, and partition inspection. |
| `AustralianElectricityMarketsData` | Native NEMWEB downloads and Hive-partitioned Parquet cache population (`populate`, `populate_legacy_archive`). |
| `AustralianElectricityMarkets` | Typed DuckDB readers (`Readers`), domain types, `PowerSystems.jl` system builders (`RegionalNetworkConfiguration`, `NEMDEConfiguration`), and per-interval NEMDE input derivations. |
| `AustralianElectricityMarketsSimulations` | NEMDE dispatch formulations (energy bids, FCAS trapeziums and co-optimisation, generic constraints, interconnector losses, MNSPs, fast-start profiles, tie-breaking), open-loop and closed-loop problems, and comparison utilities. |

## Installation

Install the registered packages from the Julia REPL:

```julia
using Pkg
Pkg.add(["AustralianElectricityMarkets", "AustralianElectricityMarketsData"])
```

`AustralianElectricityMarketsSimulations` currently depends on a pinned `PowerSimulations.jl`
fork and is installed from this repository workspace rather than General.

## Quick start

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using Dates

db = aem_connect()
populate(
    db, Date(2025, 1, 1), Date(2025, 1, 2);
    tables = table_requirements(RegionalNetworkConfiguration()),
)

date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
demand_df = read_demand(db, date_range)
sys = nem_system(db, RegionalNetworkConfiguration(); date_range)
close(db)
```

For full NEMDE dispatch with `NEMDEConfiguration` and `AustralianElectricityMarketsSimulations`,
see the [documentation](https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev).

## Repository layout

Each of the four packages lives in its own top-level subdirectory (`AustralianElectricityMarkets/`,
`AustralianElectricityMarketsCache/`, `AustralianElectricityMarketsData/`,
`AustralianElectricityMarketsSimulations/`), coordinated by the root workspace `Project.toml`
and each package's nested `test/` workspace. Top-level `scripts/` coordinate batch runs and
NEMDE validation.

Under `AustralianElectricityMarkets/src/`, code is separated into domain types (`types/`),
scalar input kernels (`derivations/`), external-data readers (`readers/`), system
construction (`system/`), network configurations (`network_configurations/`), and attached
component accessors (`accessors/`).

## Continuous integration

Each package has its own GitHub Actions workflow (`Test.yml`, `TestCache.yml`, `TestData.yml`,
`TestSimulations.yml`) with path filters covering its source dependencies and shared fixtures.
Workspace dependency, coverage, and CI changes trigger all four suites. Coverage is reported
per package on Julia 1.13 via Codecov with carryforward enabled.

## Data sources

Market data comes from the [Australian Energy Market Operator (AEMO)](https://aemo.com.au/)
[NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb)
archives.

## License

BSD-3-Clause. See `LICENSE`.
