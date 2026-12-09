# [Market and ISP readers](@id ref-readers)

Typed DuckDB readers defined in `AustralianElectricityMarkets.Readers` and re-exported from
`AustralianElectricityMarkets`. Every time-bounded reader takes a positional `date_range`
(half-open on interval-ending `SETTLEMENTDATE` stamps) and keyword arguments `as_of` and
`resolution` (default `Minute(5)`) where applicable.

## Module and Hive access

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["Readers.jl", "hive.jl"]
Private = false
```

## Units, demand, prices, and published intervals

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["units.jl", "demand.jl", "prices.jl", "intervals.jl"]
Private = false
```

## Bids, offers, and dispatch conditions

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["bids.jl", "dispatch.jl"]
Private = false
```

## FCAS

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["fcas.jl"]
Private = false
```

## Generic constraints

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["constraints.jl"]
Private = false
```

## Interconnectors and MNSPs

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["interconnectors.jl", "mnsp.jl"]
Private = false
```

## ISP 2025 operational cost parameters

```@autodocs
Modules = [AustralianElectricityMarkets.Readers]
Pages = ["isp.jl"]
Private = false
```
