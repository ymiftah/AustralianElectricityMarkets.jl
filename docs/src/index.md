```@meta
CurrentModule = AustralianElectricityMarkets
```

# AustralianElectricityMarkets.jl

```@raw html
<div style="display: flex; flex-wrap: wrap; gap: 6px; margin: 12px 0;">
  <a href="https://ymiftah.github.io/AustralianElectricityMarkets.jl/stable"><img src="https://img.shields.io/badge/docs-stable-blue.svg" alt="Stable"></a>
  <a href="https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev"><img src="https://img.shields.io/badge/docs-dev-blue.svg" alt="Dev"></a>
  <a href="https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml?query=branch%3Amain"><img src="https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml/badge.svg?branch=main" alt="Build Status"></a>
  <a href="https://github.com/fredrikekre/Runic.jl"><img src="https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black" alt="code style: runic"></a>
</div>
```

Julia packages for fetching AEMO NEMWEB (MMSDM) market data, constructing
`PowerSystems.jl` `System`s of the Australian National Electricity Market (NEM), and solving
NEMDE dispatch replicas with `PowerSimulations.jl`.

## Packages

| Package | Role | Install |
| --- | --- | --- |
| `AustralianElectricityMarketsCache` | `HiveConfiguration`, `AEMDB` DuckDB connection, table metadata, and partition inspection. | Installed automatically with `Data` or `AustralianElectricityMarkets`. |
| `AustralianElectricityMarketsData` | Native NEMWEB archive downloads and Hive-partitioned Parquet cache population. | `Pkg.add("AustralianElectricityMarketsData")` |
| `AustralianElectricityMarkets` | Typed DuckDB readers, domain types, `PowerSystems.jl` system builders (`RegionalNetworkConfiguration`, `NEMDEConfiguration`), and per-interval NEMDE input derivations. | `Pkg.add("AustralianElectricityMarkets")` |
| `AustralianElectricityMarketsSimulations` | NEMDE dispatch formulations (10-band bids, FCAS co-optimisation, generic constraints, interconnector losses, MNSPs, fast-start profiles, tie-breaking), open-loop and closed-loop problems, and comparison utilities. | Repository workspace (depends on a pinned `PowerSimulations.jl` fork). |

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

`date_range` is half-open on interval-ending `SETTLEMENTDATE` stamps: `read_demand` reads
from `first(date_range)` up to, and excluding, `last(date_range)`. With a coarser
`resolution`, it aggregates complete bins before averaging.

## Documentation map

This documentation follows the [Diataxis](https://diataxis.fr/) framework:

- **Tutorials** (learning-oriented):
  - Build a toy NEMDE dispatch model step by step from [JuMP](@ref nemde-jump) to
    [PowerSimulations.jl](@ref nemde-psi) to [AEM and AEMSim](@ref nemde-aem).
  - Step through regional dispatch with stock `PowerSimulations.jl`:
    [Economic dispatch](@ref regional-economic-dispatch),
    [Market bids](@ref regional-market-bids),
    [Interchanges](@ref regional-interchanges), and
    [Clearing with batteries](@ref regional-batteries).
- **How-to guides** (task-oriented):
  - [Gather and manage market data](@ref gather-data) (local and `s3`/`gs` caches, legacy archives).
  - [Build a regional system](@ref build-regional-system) and [Running NEMDE dispatch](@ref run-nemde).
  - [Closed-loop and multi-day runs](@ref closed-loop-multiday),
    [Inspect FCAS and generic constraints](@ref inspect-fcas-constraints),
    [Validate inputs and diagnose discrepancies](@ref diagnostics-validation), and
    [Batch runs and benchmark](@ref run-batch).
- **Explanation** (understanding-oriented):
  - [The National Electricity Market](@ref) and [Package architecture](@ref package-architecture).
  - The six [NEMDE formulation](@ref nemde-model) chapters covering energy, FCAS,
    interconnectors, fast-start profiles, and violations/prices.
- **Reference** (lookup):
  - [Cache and data population](@ref ref-cache-data),
    [Market and ISP readers](@ref ref-readers),
    [System construction and types](@ref ref-system-types),
    [NEMDE simulation and results](@ref ref-simulations),
    [PSI formulation and container types](@ref ref-formulation-types), and
    [Public internals and market constants](@ref ref-public-internals).

## Data sources and license

Market data comes from the [Australian Energy Market Operator (AEMO)](https://aemo.com.au/)
[NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb)
archives. Licensed under BSD-3-Clause.
