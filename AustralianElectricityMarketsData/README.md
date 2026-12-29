# AustralianElectricityMarketsData.jl

Downloads historical AEMO NEMWEB (MMSDM) archives and writes Hive-partitioned Parquet tables into
an `AustralianElectricityMarketsCache` store with `populate` and `populate_legacy_archive`.

## Data Sources and Attribution

All market data downloaded by this package is sourced from the
[Australian Energy Market Operator (AEMO)](https://www.aemo.com.au/) public
[NEMWEB](https://www.aemo.com.au/energy-systems/electricity/national-electricity-market-nem/data-nem/market-data-nemweb)
archives (MMSDM).

AEMO Material is copyright Australian Energy Market Operator Limited (`© AEMO`) and subject to
[AEMO's Copyright Permissions](https://www.aemo.com.au/privacy-and-legal-notices/copyright-permissions)
and [AEMO's Privacy and Legal Notices](https://www.aemo.com.au/privacy-and-legal-notices). All AEMO
data is provided as-is without warranty of accuracy or completeness. This project is an independent
open-source effort and is not affiliated with, sponsored by, or endorsed by AEMO.

## License

`AustralianElectricityMarketsData.jl` is licensed under the BSD 3-Clause License; see `LICENSE` in
this directory.
