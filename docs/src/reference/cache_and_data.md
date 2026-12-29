# [Cache and data population](@id ref-cache-data)

Configuration, DuckDB connection management, table metadata, and NEMWEB cache population
from `AustralianElectricityMarketsCache` and `AustralianElectricityMarketsData`.

## Cache infrastructure (`AustralianElectricityMarketsCache`)

```@autodocs
Modules = [AustralianElectricityMarketsCache]
Private = false
```

```@docs
Base.close(::AustralianElectricityMarketsCache.AEMDB)
```

## Cache population (`AustralianElectricityMarketsData`)

```@docs
AustralianElectricityMarketsData
AustralianElectricityMarketsData.populate
AustralianElectricityMarketsData.populate_legacy_archive
AustralianElectricityMarketsData.MissingDataError
AustralianElectricityMarketsData.TransientDownloadError
AustralianElectricityMarketsData.DownloadError
AustralianElectricityMarketsData.CONSTRAINT_DEFINITION_TABLES
```
