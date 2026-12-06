```@meta
CurrentModule = AustralianElectricityMarkets
```

# AustralianElectricityMarkets.jl

[![Stable](https://img.shields.io/badge/docs-stable-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/stable)
[![Dev](https://img.shields.io/badge/docs-dev-blue.svg)](https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev)
[![Build Status](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml/badge.svg?branch=main)](https://github.com/ymiftah/AustralianElectricityMarkets.jl/actions/workflows/Test.yml?query=branch%3Amain)
[![code style: runic](https://img.shields.io/badge/code_style-%E1%9A%B1%E1%9A%A2%E1%9A%BE%E1%9B%81%E1%9A%B2-black)](https://github.com/fredrikekre/Runic.jl)

A Julia package for interfacing with the Australian Energy Market Operator (AEMO) data archive.

## Description

This package provides a set of tools to fetch, cache, and process data from AEMO's public data sources, particularly through the NEMWEB data archive. It allows users to read various datasets, and integrates with `PowerSystems.jl` for power system modeling and simulation.

## Installation

To install the packages, open the Julia REPL and run the following. `AustralianElectricityMarketsSimulations`
is needed only to run NEMDE dispatch with PowerSimulations.jl.

```julia
using Pkg
Pkg.add([
    "AustralianElectricityMarkets",
    "AustralianElectricityMarketsData",
    "AustralianElectricityMarketsSimulations",
])
```

## Usage

Here is a basic example of how to use the package to read demand data:

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using Dates

# Establish a database connection
db = aem_connect();

# Download the data from the monthly archive, saving them locally
# in parquet files
# Only the data requirements for a RegionalNetworkConfiguration are downloaded.
populate(
    db, Date(2025, 1, 1), Date(2025, 1, 2);
    tables = table_requirements(RegionalNetworkConfiguration()),
)

date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2)
demand_df = read_demand(db, date_range)
println(demand_df)
```

`read_demand(db, date_range)` returns aggregate timestamps from the start of the range up to,
but excluding, its end. With a coarser `resolution`, it reads complete bins before averaging.

And parsing the data into `PowerSystems.jl`

```julia
# Instantiate a System
sys = nem_system(db, RegionalNetworkConfiguration(); date_range)

println(sys)
```

## Features

* **Data Fetching:** Fetch data from AEMO's NEMWEB data source for specified time ranges.
* **Data Processing:** Read and process various NEMDB tables, including:
  * Interconnector data
  * Regional demand
  * Generation unit details
* **PowerSystems.jl Integration:** Parse AEMO data into `PowerSystems.jl` models for simulation.

## Data Sources

Market data is sourced from the [Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/):

* **NEMWEB (MMSDM):** Historical market data downloaded on demand by `AustralianElectricityMarketsData` comes from AEMO's public [NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb) data archives and data models.
* **2025 IASR / ISP operational cost tables:** The CSV tables bundled under `AustralianElectricityMarkets/data/isp2025/` are extracted from AEMO's [2025 Inputs, Assumptions and Scenarios Report (IASR) and Inputs and Assumptions Workbook](https://www.aemo.com.au/energy-systems/major-publications/integrated-system-plan-isp/2026-integrated-system-plan-isp/2025-26-inputs-assumptions-and-scenarios).

AEMO Material is copyright Australian Energy Market Operator Limited (`© AEMO`) and used under [AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions), subject to [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices). All AEMO data is provided as-is without warranty of accuracy or completeness. This project is an independent open-source effort and is not affiliated with, sponsored by, or endorsed by AEMO.

## License

The software in this repository is licensed per package:

* `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`, and `AustralianElectricityMarketsData` are licensed under the BSD-3-Clause License.
* `AustralianElectricityMarketsSimulations` and `AustralianElectricityMarketsPortfolio` are each dual-licensed:
  * **Open-source license:** GNU Affero General Public License v3.0 or later (`AGPL-3.0-or-later`; see the `LICENSE` in each package's directory).
  * **Commercial license:** Available for proprietary or commercial use without AGPL-3.0 copyleft obligations. Contact Youssef Miftah (`miftahyo@outlook.fr`) for commercial licensing inquiries.

Bundled datasets sourced from AEMO are not covered by these software licenses; they remain copyright AEMO (and any applicable third-party contributors) under their respective terms.
