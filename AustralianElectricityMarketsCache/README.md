# AustralianElectricityMarketsCache.jl

Configuration, DuckDB connections, and table metadata for the Hive-partitioned AEMO NEMWEB (MMSDM)
Parquet cache shared by `AustralianElectricityMarketsData.jl` and
`AustralianElectricityMarkets.jl`.

## Overview

`AustralianElectricityMarketsCache` provides:

- `HiveConfiguration` for locating a local (`"file"`) or remote (`"s3"`, `"gs"`) Hive-partitioned
  Parquet cache.
- `aem_connect` and `AEMDB` for opening and managing the DuckDB connection over the cache.
- `list_available_tables` and `get_table` for inspecting the supported NEMWEB table specifications.

Most users interact with this package through
[`AustralianElectricityMarkets.jl`](https://github.com/ymiftah/AustralianElectricityMarkets.jl) and
`AustralianElectricityMarketsData.jl`. See the
[repository README](https://github.com/ymiftah/AustralianElectricityMarkets.jl#readme) and
[documentation](https://ymiftah.github.io/AustralianElectricityMarkets.jl/dev) for installation and
usage.

## License

`AustralianElectricityMarketsCache.jl` is licensed under the BSD 3-Clause License; see `LICENSE` in
this directory.
