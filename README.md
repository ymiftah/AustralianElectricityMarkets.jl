<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/src/assets/banner-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/src/assets/banner-light.svg">
    <img width="420" alt="AEM.jl" src="docs/src/assets/banner-light.svg">
  </picture>
</p>

<div align="center">

[![Stable Documentation](https://img.shields.io/badge/docs-stable-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/stable)
[![Development documentation](https://img.shields.io/badge/docs-dev-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev)
[![Test workflow status](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml/badge.svg?branch=main)](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/ymiftah/AustralianElectricityMarkets.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/ymiftah/AustralianElectricityMarkets.jl)
[![Docs workflow Status](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Documentation.yml/badge.svg?branch=main)](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Documentation.yml?query=branch%3Amain)
[![BestieTemplate](https://img.shields.io/endpoint?url=https://raw.githubusercontent.com/JuliaBesties/BestieTemplate.jl/main/docs/src/assets/badge.json)](https://github.com/JuliaBesties/BestieTemplate.jl)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

</div>

<div align="center">
  <h2>Australian Electricity Markets in Julia</h2>
  <p>Julia integration of the Australian National Electricity Market (NEM) into the <a href="https://github.com/Sienna-Platform">Sienna Platform</a> ecosystem. Build <code>PowerSystems.jl</code> Systems of the NEM and replicate NEMDE dispatch with <code>PowerSimulations.jl</code>.</p>
</div>

## Packages

| Package | Role |
| --- | --- |
| `AustralianElectricityMarketsCache` | Shared utilities to interact with cached data from NEMWEB. |
| `AustralianElectricityMarketsData` | Write data from NEMWEB to the cache. |
| `AustralianElectricityMarkets` | Data readers from the cache and `PowerSystems.jl` system builders. |
| `AustralianElectricityMarketsSimulations` | Formulations based on `PowerSimulations.jl`, allowing partial or full replication of the NEMDE dispatch. |

## Installation

Install the registered packages from the Julia REPL:

```julia
using Pkg
Pkg.add(["AustralianElectricityMarkets", "AustralianElectricityMarketsData"])
```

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
alongside the `benchmarks/` and `docs/` workspace subprojects and each package's nested
`test/` workspace.

## Data sources

Market data is sourced from the [Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/):

* **NEMWEB (MMSDM):** Historical market data downloaded on demand by `AustralianElectricityMarketsData` comes from AEMO's public [NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb) data archives and data models.
* **2025 IASR / ISP operational cost tables:** The CSV tables bundled under `AustralianElectricityMarkets/data/isp2025/` are extracted from AEMO's [2025 Inputs, Assumptions and Scenarios Report (IASR) and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios). See `AustralianElectricityMarkets/data/isp2025/README.md` for table-level attribution and third-party source notes.

AEMO Material is copyright Australian Energy Market Operator Limited (`© AEMO`) and used under [AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions), subject to [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices). All AEMO data is provided as-is without warranty of accuracy or completeness. This project is an independent open-source effort and is not affiliated with, sponsored by, or endorsed by AEMO.

## License

The software in this repository is licensed per package:

* `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`, and `AustralianElectricityMarketsData` (as well as repository-level scripts and tooling) are licensed under the BSD-3-Clause License (see `LICENSE` and each package's `LICENSE`).
* `AustralianElectricityMarketsSimulations` is dual-licensed:
  * **Open-source license:** GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`; see `AustralianElectricityMarketsSimulations/LICENSE`).
  * **Commercial license:** Available for proprietary or commercial use without AGPL-3.0 copyleft obligations. Contact [Youssef Miftah](https://github.com/ymiftah) for commercial licensing inquiries.

Bundled datasets sourced from AEMO are not covered by these software licenses; they remain copyright AEMO (and any applicable third-party contributors) under their respective terms.
