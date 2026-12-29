# [Package architecture](@id package-architecture)

How the four packages in `AustralianElectricityMarkets.jl` divide responsibilities, how
market data flows into a `PowerSystems.System`, and how `AustralianElectricityMarketsSimulations`
solves NEMDE without mutating the `System`.

## Four-package boundary

```text
AustralianElectricityMarketsCache
   ├── AustralianElectricityMarketsData   (downloads NEMWEB -> Parquet cache)
   └── AustralianElectricityMarkets       (DuckDB readers -> PSY System + derived NEMDE inputs)
          └── AustralianElectricityMarketsSimulations   (read-only PSI formulations & solvers)
```

- **`AustralianElectricityMarketsCache`** holds `HiveConfiguration`, the `AEMDB` DuckDB
  wrapper, `TABLE_SPECS`, and partition inspection (`cached_months`). It has no HTTP,
  PowerSystems, or JuMP dependencies.
- **`AustralianElectricityMarketsData`** downloads monthly NEMWEB archives and writes
  Hive-partitioned Parquet files (`populate`, `populate_legacy_archive`). It depends only on
  `Cache`, so data-pipeline jobs never load `PowerSystems.jl` or solvers.
- **`AustralianElectricityMarkets`** reads the Parquet cache via DuckDB (`Readers`), defines
  NEM domain types, and builds `PowerSystems.System`s (`nem_system`, `nem_network`). It does
  not depend on `Data` or `Simulations`.
- **`AustralianElectricityMarketsSimulations`** consumes a `System` built by
  `nem_system(..., NEMDEConfiguration())` and defines the `PowerSimulations.jl` formulations,
  templates, dispatch sequences, and result/comparison readers. It never queries DuckDB or
  the Parquet cache (outside its precompile workload).

## Two network configurations

`nem_system(db, config; date_range)` accepts two `NetworkConfiguration` types:

| Aspect | `RegionalNetworkConfiguration` | `NEMDEConfiguration` |
| --- | --- | --- |
| Primary use | Medium-term economic dispatch and exploratory studies with stock PSI formulations | High-fidelity 5-minute NEMDE dispatch with `AustralianElectricityMarketsSimulations` |
| Cost / offer representation | ISP 2025 operational costs (optionally replaced via `set_market_bids!`) | 10-band energy and FCAS offers, MNSP offers, and loss-factor-adjusted prices |
| Unit metadata | Standard PSY fields only | Stock PSY devices (`NEM_DISPATCH_DEVICE_TYPES`) each carrying a `NEMUnitData` supplemental attribute (`NEMOfferCost`, `NEMRegistration`, `NEMTelemetry`, `NEMObservedState`) |
| Network and constraints | 5 regional `Area`s and `AreaInterchange`s | Adds piecewise-linear `InterconnectorLossModel`s, `FCASService`s, `GenericConstraint`s, `EnergyTieBreak`, and `NEMBuildReport` |

A device in a `System` is identified as a NEMDE unit by `has_nem_unit_data(device)`, not by
custom PSY device subtypes. That keeps every component compatible with `PowerSystems.jl`
serialization and tooling.

## Write-once inputs and read-only simulation

`nem_system(db, NEMDEConfiguration(); date_range)` runs all derivation stages once before
returning `sys`: loss-factor-adjusted offer curves, effective FCAS trapeziums and stranding
checks, ramp and availability envelopes, fast-start starting-mode resets, loss demand
coefficients, tie-break scales, and 5-minute forecast windows.

`AustralianElectricityMarketsSimulations` treats `sys` as strictly read-only: building or
running a simulation never mutates component fields, time series, availability, or `ext` on
`sys`. Because derived inputs depend on the set of available devices, `PSI.validate_template`
checks an availability fingerprint and refuses to build if device availability was modified
after `nem_system`.

## Time and archive-snapshot conventions

- **Half-open interval-ending ranges:** Every `date_range` uses AEST (UTC+10, no daylight
  saving) interval-ending `SETTLEMENTDATE` stamps, covering `first(date_range) <= t < last(date_range)`.
  `nem_system(..., NEMDEConfiguration(); date_range)` simulates the exact half-open range
  (`dispatch_intervals(sys) == collect(date_range)[1:(end - 1)]`); for single-interval runs
  (`length(date_range) == 2`), it pads the internal `SingleTimeSeries` to two points automatically.
- **Trading-day and financial-year boundaries:** Offer prices are fixed per trading day
  (04:00 to 04:00 AEST) and the Market Price Cap and loss equations change on 1 July. Each
  NEMDE `System` therefore spans intervals within one trading day and one financial year;
  `dispatch_chunks` splits longer ranges at those boundaries.
- **Registration snapshots:** Tables whose monthly NEMWEB archive carries the entire table
  (`DUDETAILSUMMARY`, `DUDETAIL`, `GENUNITS`, `DUALLOC`, `STATION`,
  `STATIONOPERATINGSTATUS`, `INTERCONNECTOR`, and `INTERCONNECTORCONSTRAINT` in
  `read_interconnectors`) are read from the archive month matching `date_range`, not from
  the newest archive on disk. Caching newer months therefore never alters past builds. The
  storage data of batteries registered as separate generator and load units is the exception:
  `RegionalNetworkConfiguration` takes it from any cached archive that holds the bidirectional
  unit that replaced them.

## Open-loop vs. closed-loop dispatch

- **`NEMDispatchProblem` (open-loop):** Every interval starts from AEMO's metered `INITIALMW`
  and `METEREDMWFLOW`. Intervals are independent of prior solver errors, making open-loop
  runs suitable for direct comparison against published NEMDE outcomes.
- **`NEMClosedLoopDispatchProblem` (closed-loop):** Only the first interval starts from
  metered state; each subsequent interval carries forward the previous interval's solved
  dispatch, interconnector flows and fast-start modes, recomputing state-dependent ramp and FCAS inputs at
  each step.
