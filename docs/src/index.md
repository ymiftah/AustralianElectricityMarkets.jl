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

Julia integration of the Australian National Electricty Market into the [`Sienna Platform`](https://github.com/Sienna-Platform) ecosystem. Build a `System`s of the Australian National Electricity Market (NEM), and replicate the NEMDE dispatch
with `PowerSimulations.jl`.

## Packages

| Package | Role | Install |
| --- | --- | --- |
| `AustralianElectricityMarketsCache` | `HiveConfiguration`, `AEMDB` DuckDB connection, table metadata, and partition inspection. | Installed automatically with `Data` or `AustralianElectricityMarkets`. |
| `AustralianElectricityMarketsData` | Native NEMWEB archive downloads and Hive-partitioned Parquet cache population. | `Pkg.add("AustralianElectricityMarketsData")` |
| `AustralianElectricityMarkets` | Typed DuckDB readers, domain types, `PowerSystems.jl` system builders (`RegionalNetworkConfiguration`, `NEMDEConfiguration`), and per-interval NEMDE input derivations. | `Pkg.add("AustralianElectricityMarkets")` |
| `AustralianElectricityMarketsSimulations` | NEMDE dispatch formulations (10-band bids, FCAS co-optimisation, generic constraints, interconnector losses, MNSPs, fast-start profiles, tie-breaking), open-loop and closed-loop problems, and comparison utilities. | Repository workspace (uses registered `PowerSimulations.jl` 0.38). |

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

## Data sources

Market data is sourced from the [Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/):

* **NEMWEB (MMSDM):** Historical market data downloaded on demand by `AustralianElectricityMarketsData` comes from AEMO's public [NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb) data archives and data models.
* **2025 IASR / ISP operational cost tables:** The CSV tables bundled under `AustralianElectricityMarkets/data/isp2025/` are extracted from AEMO's [2025 Inputs, Assumptions and Scenarios Report (IASR) and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios).

AEMO Material is copyright Australian Energy Market Operator Limited (`© AEMO`) and used under [AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions), subject to [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices). All AEMO data is provided as-is without warranty of accuracy or completeness. This project is an independent open-source effort and is not affiliated with, sponsored by, or endorsed by AEMO.

## License

The software in this repository is licensed per package:

* `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`, and `AustralianElectricityMarketsData` are licensed under the BSD-3-Clause License.
* `AustralianElectricityMarketsSimulations` is dual-licensed:
  * **Open-source license:** GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`; see `AustralianElectricityMarketsSimulations/LICENSE`).
  * **Commercial license:** Available for proprietary or commercial use without AGPL-3.0 copyleft obligations. Contact Youssef Miftah (`miftahyo@outlook.fr`) for commercial licensing inquiries.

Bundled datasets sourced from AEMO are not covered by these software licenses; they remain copyright AEMO (and any applicable third-party contributors) under their respective terms.
