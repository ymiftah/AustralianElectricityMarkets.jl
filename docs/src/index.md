```@meta
CurrentModule = AustralianElectricityMarkets
```

```@raw html
---
layout: home

hero:
  name: "AEM.jl"
  text: "Australian Electricity Markets"
  tagline: "Digital Twin of the Australian electricity network in the Sienna platform."
  image:
    src: /logo.svg
    alt: AustralianElectricityMarkets.jl
  actions:
    - theme: brand
      text: Get Started
      link: /examples/intro_jump
    - theme: alt
      text: Run NEMDE
      link: /examples/run_nemde
    - theme: alt
      text: API Reference
      link: /reference/system_and_types
    - theme: alt
      text: View on GitHub
      link: https://github.com/ymiftah/AustralianElectricityMarkets.jl

features:
  - icon: 📦
    title: Collect NEMWEB data archive
    details: Download AEMO MMSDM archives into Hive-partitioned Parquet and query them locally or on S3/GCS with DuckDB.
    link: /examples/gather_data
  - icon: ⚡
    title: PowerSystems.jl Systems
    details: Build systems representative of the real Australian electricity market.
    link: /examples/build_system
  - icon: 🔧
    title: NEMDE Dispatch Replication
    details: Solve 5-minute NEMDE dispatch intervals in PowerSimulations.jl with co-optimised FCAS, losses, generic constraints, and fast-start profiles.
    link: /examples/run_nemde
  - icon: 🧱
    title: Modular Sienna Architecture
    details: Four focused Julia packages (Cache, Data, AEM, AEMSim) separating data ingestion, system building, and optimisation formulations.
    link: /explanation/architecture
---
```

```@raw html
<div style="display: flex; flex-wrap: wrap; justify-content: center; gap: 6px; margin: 24px 0 12px;">
  <a href="https://ymiftah.github.io/AustralianElectricityMarkets.jl/stable"><img src="https://img.shields.io/badge/docs-stable-blue.svg" alt="Stable"></a>
  <a href="https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev"><img src="https://img.shields.io/badge/docs-dev-blue.svg" alt="Dev"></a>
  <a href="https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml?query=branch%3Amain"><img src="https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml/badge.svg?branch=main" alt="Build Status"></a>
  <a href="https://github.com/fredrikekre/Runic.jl"><img src="https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black" alt="code style: runic"></a>
</div>
```

## Installation

The packages require Julia 1.13 and are installed from the GitHub repository, each from its own
subdirectory. List every package you need in one call, together with the packages it depends on:

```julia
using Pkg
url = "https://github.com/ymiftah/AustralianElectricityMarkets.jl"
Pkg.add([
    PackageSpec(; url, subdir = "AustralianElectricityMarketsCache"),
    PackageSpec(; url, subdir = "AustralianElectricityMarketsData"),
    PackageSpec(; url, subdir = "AustralianElectricityMarkets"),
    PackageSpec(; url, subdir = "AustralianElectricityMarketsSimulations"),  # optional: NEMDE dispatch
])
```

This installs the current `main` branch; add `rev = "<tag or commit>"` to each `PackageSpec` to pin
a version. `Pkg.add("AustralianElectricityMarkets")` installs version 0.1.3 from the General
registry, not the version documented here.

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

## Packages

| Package | Role |
| --- | --- |
| `AustralianElectricityMarketsCache` | Shared utilities to interact with cached data from NEMWEB. |
| `AustralianElectricityMarketsData` | Write data from NEMWEB to the cache. |
| `AustralianElectricityMarkets` | Data readers from the cache and `PowerSystems.jl` system builders. |
| `AustralianElectricityMarketsSimulations` | Formulations based on `PowerSimulations.jl`, allowing partial or full replication of the NEMDE market dispatch. |

## Documentation map

This documentation follows the [Diataxis](https://diataxis.fr/) framework:

- **Tutorials** (learning-oriented):
  - Intro to `PowerSimulations.jl`: build a simple two-region dispatch model step by step from
    [JuMP](@ref intro-jump) to [PowerSystems.jl](@ref intro-psy) to
    [PowerSimulations.jl](@ref intro-psi).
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
  - [The National Electricity Market](@ref), [Data sources](@ref data-sources), and
    [Package architecture](@ref package-architecture).
  - The six [NEMDE formulation](@ref nemde-model) chapters covering energy, FCAS,
    interconnectors, fast-start profiles, and violations/prices.
- **Reference** (lookup):
  - [Cache and data population](@ref ref-cache-data),
    [Market and ISP readers](@ref ref-readers),
    [System construction and types](@ref ref-system-types),
    [NEMDE simulation and results](@ref ref-simulations),
    [PSI formulation and container types](@ref ref-formulation-types), and
    [Public internals and market constants](@ref ref-public-internals).

## Data sources

Market data is sourced from the [Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/) (see [Data sources](@ref data-sources) for details on the MMSDM archive, update frequency, schema evolution, and data quality):

- **NEMWEB (MMSDM):** Historical market data downloaded on demand by `AustralianElectricityMarketsData` comes from AEMO's public [NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb) data archives and data models.
- **2025 IASR / ISP operational cost tables:** The CSV tables bundled under `AustralianElectricityMarkets/data/isp2025/` are extracted from AEMO's [2025 Inputs, Assumptions and Scenarios Report (IASR) and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios).

AEMO Material is copyright Australian Energy Market Operator Limited (`© AEMO`) and used under [AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions), subject to [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices). All AEMO data is provided as-is without warranty of accuracy or completeness. This project is an independent open-source effort and is not affiliated with, sponsored by, or endorsed by AEMO.

## License

The software in this repository is licensed per package:

- `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`,
  `AustralianElectricityMarketsData`, `docs/`, and repository-level scripts and tooling are
  licensed under the BSD-3-Clause License.
- `AustralianElectricityMarketsSimulations` and `benchmarks/` (which imports
  `AustralianElectricityMarketsSimulations`) are dual-licensed:
  - **Open-source license:** GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`; see `AustralianElectricityMarketsSimulations/LICENSE`).
  - **Commercial license:** Available for proprietary or commercial use without AGPL-3.0 copyleft obligations. Contact [Youssef Miftah](https://github.com/ymiftah) for commercial licensing inquiries.

Bundled datasets sourced from AEMO are not covered by these software licenses; they remain copyright AEMO under their respective terms.
