# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Version 0.2 is a rewrite. The package becomes four packages and gains a replica of
AEMO's NEM dispatch engine (NEMDE) in PowerSimulations.jl. The entries below describe the change
against 0.1.3.

### Breaking

- The project is split into four packages in peer subdirectories (`AustralianElectricityMarkets/`,
  `AustralianElectricityMarketsCache/`, `AustralianElectricityMarketsData/`,
  `AustralianElectricityMarketsSimulations/`) sharing a root Julia workspace and nested per-package
  `test/` workspaces:
  `AustralianElectricityMarketsCache` (configuration, DuckDB connection, cache metadata),
  `AustralianElectricityMarketsData` (NEMWEB download and cache population),
  `AustralianElectricityMarkets` (readers and PowerSystems.jl system construction) and
  `AustralianElectricityMarketsSimulations` (NEMDE formulations and runs in PowerSimulations.jl).
- All four packages require Julia 1.13 or later.
- The Python `nemdb` dependency, `PyHiveConfiguration` and `fetch_table_data` are removed. NEMWEB
  MMSDM archives are downloaded natively with `populate(db, table, start, stop)` from
  `AustralianElectricityMarketsData`, which is idempotent per archive month (pass
  `force_new = true` to refresh). `populate_legacy_archive` covers months before 2015.
- `HiveConfiguration(; hive_location, filesystem)` is the only configuration and reads no
  environment variables; `filesystem` is `"file"`, `"s3"` or `"gs"`. `aem_connect` returns an
  `AEMDB`. `list_available_tables` moves to `AustralianElectricityMarketsData` and is no longer
  exported by `AustralianElectricityMarkets`.
- Readers query the parquet cache through DuckDB instead of TidierDB, and live in the `Readers`
  submodule, re-exported at the top level. They take the range of interval-ending
  `SETTLEMENTDATE` stamps they read, and `as_of` and `resolution` as keywords:
  - `read_units`, `read_interconnectors` and `read_demand` take `date_range`.
  - `read_energy_bids` is removed: `read_offers` returns every bid row, `read_bids` the energy
    bids and `read_fcas_bids` the FCAS bids, with flat `PRICEBAND1`-`PRICEBAND10` and
    `BANDAVAIL1`-`BANDAVAIL10` columns.
  - `read_demand` returns `TOTALDEMAND`, `LOSSDEMAND` and the regional semi-scheduled UIGF.
- `nem_system(db, config; date_range)` takes the dispatch range as a keyword, and
  `nem_network(db; date_range)` builds the base network alone.
- `set_renewable_pv!`, `set_renewable_wind!` and `set_hydro_limits!` are replaced by
  `set_regional_availability!(sys, db, date_range; resolution = Minute(5))`, which attaches
  per-unit availability from UIGF and dispatch limits.
- `set_demand!` attaches `TOTALDEMAND` as `max_active_power` and `LOSSDEMAND` as `loss_demand`,
  throws on missing or non-finite demand, and replaces both series on a repeat call.
- `set_market_bids!` stores each unit's offer in a `NEMUnitData` supplemental attribute
  (`NEMOfferCost`, one `NEMEnergyBid` per side, `NEMFCASBid`s), as series keys, instead of a
  `MarketBidCost` alone.
- The cached table schemas changed. Repopulate an 0.1 cache with `populate(...; force_new = true)`.
- The NEMDE pipeline stages that `nem_system` runs (`set_unit_conditions!`, `add_nem_constraints!`,
  `attach_mnsp_offers!`, `attach_interconnector_flow_limits!`, `attach_interconnector_losses!`) are
  declared `public` rather than exported. So are the constraint violation penalty factors
  (`*_CVP_FACTOR`), the NEMDE input series names (`NEM_*_SERIES`, `*_series_name`), and the
  scalar derivation kernels. Qualify them, e.g. `AustralianElectricityMarkets.ENERGY_UIGF_CVP_FACTOR`.
- The internal PowerSimulations variable, parameter, constraint, slack, initial-condition and
  feedforward types of `AustralianElectricityMarketsSimulations` are declared `public` rather than
  exported, leaving the user workflow exported. Qualify them when needed, e.g.
  `AustralianElectricityMarketsSimulations.NEMConstraintLimit`.
- The `RegionModel` submodule of `AustralianElectricityMarkets` is dissolved; `nem_network` and
  `nem_system` now live directly in `AustralianElectricityMarkets`.

### Added

- `NEMDEConfiguration`: `nem_system(db, NEMDEConfiguration(); date_range)` builds a NEMDE replica
  of the exact half-open `date_range` (`dispatch_intervals(sys) == collect(date_range)[1:(end - 1)]`,
  with internal padding for single-interval runs): unit registrations and loss factors, energy and FCAS
  bids, telemetry and observed state, generic constraints with their CVPs, interconnector loss
  models, MNSP offers, fast-start profiles and the energy tie-break. It writes every derived NEMDE
  input once and records the availability it was derived for.
- NEM domain types, each a PowerSystems supplemental attribute, service or device parameter:
  `NEMUnitData` (`NEMRegistration`, `NEMTelemetry`, `NEMObservedState`, `NEMOfferCost`),
  `FCASService`, `FCASTrapezium`, `GenericConstraint` with `UnitTerm`, `RegionTerm`,
  `InterconnectorTerm` and `FCASRequirement`, `InterconnectorLossModel`, `NEMMNSPLink`,
  `NEMMNSPBid`, `NEMInterconnectorLimits` and `EnergyTieBreak`, with typed accessors.
- Readers for the NEMDE inputs and outcomes: offers, FCAS bids and requirements, invoked
  constraints and their definitions and terms, interconnector loss models and limits, MNSP links
  and offers, unit conditions and UIGF, fixed loadings, and published prices, dispatch and FCAS
  outcomes (`read_prices`, `read_fcas_prices`, `read_fcas_dispatch`, `read_published_interval`).
  Readers of dispatch inputs and outcomes select the pricing or physical run with `intervention`.
- `NEMBuildReport` and `get_build_report` record what a NEMDE build left out: skipped and
  unavailable constraints, dropped terms, missing intervals and defaulted constraint weights.
- Regional systems build a battery registered as separate generator and load units as one
  `EnergyReservoirStorage`, named after its generator unit, with the storage data of the
  bidirectional unit that replaced it. Dates with such batteries also need `DUDETAIL` and
  `DUDETAILSUMMARY` cached for December 2024 or later.
- `AustralianElectricityMarketsSimulations`:
  - `NEMDispatchProblem` and `NEMClosedLoopDispatchProblem` for
    `DecisionModel(problem, template, sys)`, with the dispatch interval fixed at five minutes, and
    pre-flight checks in `PSI.validate_template`.
  - The `NEMDispatch` device formulation for generators, loads and batteries: per-band offers,
    MaxAvail and UIGF limits, ramp rates and fixed loadings, each elastic at its CVP.
  - `FCASMarket`: co-optimisation of the ten FCAS markets with trapezium scaling, joint capacity
    and joint ramping rows.
  - `LinearFactorLimit`: elastic generic constraints, including FCAS terms.
  - `NEMInterconnectorLoss` and `NEMInterconnectorLossless` interconnector formulations, with
    piecewise demand-dependent losses, and MNSP link offers.
  - The energy tie-break and NEMDE's two-run fast-start dispatch (`nem_dispatch_sequence`).
  - `template_nemde` and its presets (`template_energy_only`, `template_interconnected`,
    `template_losses`, `template_fcas`, `template_constraints`), and `nemde_optimizer`.
  - Result readers: `read_solved_interval`, `read_solved_prices`, `read_solved_fcas_prices`,
    `read_constraint_violations`, `read_interconnector_loss_gaps`, and `compare_intervals` /
    `comparison_summary` against the published outcome, with the share of values within tolerance
    and the gap to the published `RRP`.
- The `benchmarks/` workspace subproject (`--project=benchmarks`) holds the NEMDE validation and
  benchmarking tooling: `benchmarks/runner/batch_run.jl` runs trading days or sampled intervals on
  the run API, `benchmarks/statistics/simulation_statistics.jl` summarises saved runs, and
  `benchmarks/nempy/nempy_benchmark.jl` runs a benchmark of nempy's design on a calendar year.
- The batch runner's default `--sample` draws whole trading days across the demand and price load
  duration curves (`--sample-days`, default 20), then intervals from those days across the same
  curves. Each trading day is built as one `nem_system` and solved in one worker.
- `benchmarks/runner/populate_cache.jl --first DATE --last DATE` downloads every archive month a batch
  run of those trading days needs, and reports any that AEMO has not published.
- The batch runner takes `--day DATE` to run one whole trading day, `--workers N` to run trading days in parallel worker processes, and writes the
  statistics report when the run ends (`--report false` skips it). A sampled day writes
  `interval_runtimes.csv`, one row per interval with its build, execute, result-read, solve, allocation,
  compilation and resident-memory figures. The report opens with the match rates against AEMO, a
  breakdown of where the wall time went and the memory of each worker.
- An over-constrained interval takes its prices from AEMO's over-constrained dispatch re-run: when a
  network, FCAS or interconnector limit is violated and a price reaches the Market Price Cap or the
  floor, the violated limits are relaxed and the interval is priced again. Dispatch targets do not
  change. `ocd_rerun = false` keeps the prices of the first solve.
- `read_solved_prices`, `read_solved_fcas_prices` and `read_solved_interval` return `RRP` beside `ROP`:
  the solved price after the Market Price Cap and floor, administered pricing and inter-regional price
  scaling. `read_administered_periods` reads the administered price periods of `DISPATCHPRICE`, and
  `comparison_summary` gains `fcas_price_rrp`.
- `read_solved_fcas_dispatch` returns the enablement and actual availability of each unit and FCAS of a
  run, with the columns of `read_fcas_dispatch`.
- The loss equations of a market interconnector (MNSP) can be violated at `MNSP_LOSSES_CVP_FACTOR`
  (365), item 17 of AEMO's penalty schedule. `read_constraint_violations` reports them as `mnsp_losses`.
- `is_non_scheduled` tests any unit, generator or load, for a non-scheduled registration. A
  non-scheduled generator that offers FCAS is dispatched for FCAS with its energy held at 0 MW, as
  a non-scheduled load is.
- Wholesale demand response units (`DISPATCHTYPE = LOAD`, `DISPATCHSUBTYPE = WDR`) are built as
  generators and dispatched as load reduction on their `GEN` bid (`is_wholesale_demand_response`).
  `DUDETAILSUMMARY` gains the `DISPATCHSUBTYPE` column; repopulate it with `force_new = true`.
- `DISPATCHLOAD` caches `RAISE1SECFLAGS` and `LOWER1SECFLAGS`; months cached earlier read them as
  missing until repopulated with `force_new = true`.
- AEMO's fast-start pre-processing resets a unit changing from slow-start to fast-start, or offered
  unavailable, to mode 4 or mode 0 before dispatch (`fast_start_reset_state`). `NEMObservedState`
  gains `previous_target`, and `read_unit_conditions` returns `TOTALCLEARED`.
- A battery's zero AGC regulation enablement limit is applied, as NEMDE does, instead of being read
  as absent (`scale_fcas_trapezium(...; zero_enablement_limits)`).
- `check_fcas_requirement_factors` refuses, before a build, an FCAS requirement constraint whose
  regional FCAS term has a factor other than 1, which NEMDE does not allow and
  `read_solved_fcas_prices` does not weight.
- `Base.close(::AEMDB)` closes the DuckDB connection of an `AEMDB` (Cache package).
- Tests for models built with `rebuild_model = true`, wholesale demand response units, and the
  state a closed-loop fast-start run carries between intervals.

### Changed

- A closed-loop run starts each fast-start unit in the dispatch mode its previous solve ended in,
  instead of AEMO's observed mode. The dispatch run reports it as `FastStartEndMode` and
  `FastStartEndTime`.
- A fast-start unit is committed by a target above 0.005 MW, AEMO's threshold, instead of any target
  above zero.
- `energy_price_rrp` of `comparison_summary` compares the solved `RRP`, not the solved `ROP`, with the
  published `RRP`.
- SciMLStyle improvements across all four packages: SQL string-literal escaping (`sql_quote`) for
  interpolated cache/parquet paths, typed exceptions (`ArgumentError` and `NEMDispatchError`)
  instead of generic `error(...)`, concrete field parameterization on
  `FastStartCommitmentFeedforward`, `Abstract`-prefixed internal parameter supertypes, `<:` / `==`
  instead of `===` for type comparisons, initialized parameter arrays, removal of `@inbounds`,
  `public` reader helpers instead of `_`-prefixed cross-module calls, and cleaner module imports
  and control flow.
- The `"segment_order|ub"` and `"segment_order|lb"` rows of `InterconnectorLossConstraint` are indexed
  `("<interconnector>|<s>", t)`, one row per interconnector and segment boundary, so interconnectors
  with different numbers of loss segments leave no unassigned cells. The model is unchanged.
- `read_solved_prices` takes a `resolution` keyword, and it and `read_solved_interval` use the
  resolution recorded on the results instead of a fixed five minutes.
- A closed-loop or other model built with `rebuild_model = true` now fails with an `ArgumentError`
  for the constraint coefficient and bound parameters.
- A rebuild of a NEM dispatch model after changing the `"area_balance_slacks"` setting follows the
  setting; PSI's own balance slacks are no longer left off by an earlier build.
- The per-build scratch of the formulations is a typed struct, and reads of PowerSimulations
  parameter attributes use its accessors where it has them.
- `AustralianElectricityMarketsSimulations` runs on the registered PowerSimulations 0.38.5, HDF5 and
  InfrastructureSystems releases, with the PowerSimulations compat held at that version.
- A NEM dispatch `DecisionModel` defaults `warm_start` to `false` and does not run PowerSimulations'
  numerical-bounds check; `check_numerical_bounds = true` throws an `ArgumentError`. A solve whose
  pricing run fails is a failed solve, and its integer variables are made integer again.
- `PSI.serialize_optimization_model(model, path, format)` of a NEM dispatch model writes JSON with
  its infinite row bounds one-sided or left out.
- A stock PowerSimulations problem type that carries NEM formulations must be built with
  `check_numerical_bounds = false` and solved with `export_optimization_problem = false`.
- Internal cleanup of `src/system`: one dispatch-grid and device-loop helper, and the large builders
  split into smaller steps. NEMDE system output is unchanged.
- `AustralianElectricityMarketsSimulations` is dual-licensed under GNU `AGPL-3.0-or-later`
  (`AustralianElectricityMarketsSimulations/LICENSE`) or a separate commercial license;
  `AustralianElectricityMarkets`, `AustralianElectricityMarketsCache`, and
  `AustralianElectricityMarketsData` remain licensed under BSD-3-Clause. The root `LICENSE` states
  this per-package split ahead of the BSD-3-Clause text.
- Energy, FCAS and MNSP offer band widths are enforced as direct variable upper bounds updated via
  `NEMVariableUpperBoundParameter` instead of explicit `OfferBandWidthConstraint` linear rows, and
  band/binary helper variables skip result-store serialization (`should_write_resulting_value = false`).
- Two-run fast-start commitment transfer uses a dedicated `FastStartCommitmentFeedforward` and
  `FastStartCommitmentTargetParameter` (`VariableValueParameter`), removing the unused
  `FastStartModeTimeSeriesParameter` columns.
- System-base per-unit energy/FCAS variables and parameters (`EnergyOfferBandVariable`,
  `FCASCapacityVariable`, `FCASSideCapacityVariable`, `FCASOfferBandVariable`,
  `InitialPowerTimeSeriesParameter`, `FCASOfferLimitParameter`, `FCASBandWidthParameter`,
  `FCASRampingLimitParameter`) now convert results to natural units (MW) automatically.
- Optimized DuckDB readers (pushing `INTERVENTION = 0` filters and `QUALIFY` predicates, local
  directory partition discovery, explicit column projections, reusing `DISPATCHLOAD` and offer reads
  during `nem_system`), system construction, result readers, closed-loop parameter updates, and
  legacy archive ingestion.
- A device on a bus with no area, a named component missing from the system, and a NEM dispatch
  model with no output directory now throw a descriptive `ArgumentError` instead of a `MethodError`
  on `nothing`, and `energy_bid` returns `nothing` for a device with no offer. `device_region(device)` is public and names the region `Area` of a device's bus.
  Internal functions state the `System`, database and device types they take.

### Fixed

- A remote `HiveConfiguration` whose `hive_location` carried its scheme (`"s3://bucket/prefix"`, as the
  documentation showed) resolved to `s3://s3://bucket/prefix`. The scheme is now moved into
  `filesystem`, so it may be given in either place, and one that contradicts `filesystem` throws.
- Basslink's from-region loss share is the published `FROMREGIONLOSSSHARE`, no longer fixed at 1.0.
  Runs from 1 July 2026, when Basslink became regulated with a share of 0, charged its losses to
  Tasmania instead of Victoria. Earlier dispatch runs are unchanged, as an MNSP's losses do not use the share.
- `nem_system` with `NEMDEConfiguration` needs the MNSP offer tables only when a market interconnector is
  in service. AEMO stopped publishing them after July 2026, so a cache of later months could not build.
- Basslink's losses are charged to one region by the flow the interval starts from, as in AEMO's dispatch: Tasmania
  when it is zero or towards Victoria, Victoria otherwise. They followed the dispatched direction, which put them in
  the wrong region whenever Basslink started importing into Tasmania from standstill. Its offer, availability and
  fixed loading now refer to the MW delivered. `MNSPToAreaLossVariable` holds the part of the losses the to region
  supplies.
- A fast-start unit that cuts its `T1` while synchronising keeps the time already spent, which counts towards its
  next modes, as AEMO's published modes show. The excess was dropped, which held the unit back in its start-up.
- `read_interconnector_loss_gaps` prices an MNSP's losses in the region that supplies them, in its
  `weighted_loss_price` column.
- `NetworkModel(; use_slacks = false)` now suppresses AEMSim's own `AreaBalanceSlack` variables.
- Mixed-configuration `GenericConstraint` models in one container now create slack and dual
  containers across all stashed constraints rather than only the first model.
- `check_fcas_requirement_factors` now handles unexpanded type-level `GenericConstraint` templates.
- Closed-loop initial conditions (`NEMInitialPower`, `NEMInitialFlow`) now support
  `rebuild_model = true` (scalar `Float64` values) alongside non-rebuild recurrent solves.
- `AustralianElectricityMarketsData._write_d_lines` now closes its ZIP entry stream on error.
- The ISP OPEX fill of `RegionalNetworkConfiguration` generators overwrote every unit of a
  `(kind, isp_technology)` group with the group median instead of filling only the missing
  values, flattening the variable, fixed and thermal cost parameters. Present values are now kept
  and missing ones are filled by prime-mover median, then group median, then kind median.
- Registration tables (`DUDETAILSUMMARY`, `DUDETAIL`, `GENUNITS`, `DUALLOC`, `STATION`,
  `STATIONOPERATINGSTATUS`, `INTERCONNECTOR`, and `INTERCONNECTORCONSTRAINT` in `read_interconnectors`)
  are read from the archive of the `date_range` instead of the newest cached archive, so a build of
  a past period no longer depends on archives published after it. A reader throws an `ArgumentError`
  naming the `populate` call when no archive of the range is cached.
- `read_constraint_terms` and `read_uigf` read `DUDETAILSUMMARY` from every cached archive, so a
  registration row that a later archive closed could still map a connection point to a unit.
  `read_constraint_terms` now uses the registration predicate of `read_units`.
- Closed-loop FCAS problems (`NEMClosedLoopDispatchProblem`) no longer apply static open-loop
  variable upper bounds to FCAS capacity variables, so units stranded in the observed window can be
  enabled once closed-loop dispatch brings them into range.
- Unused `InterconnectorLossSegmentFullVariable` binary cells (when interconnectors have different
  breakpoint counts) are now bounded to `[0, 0]`, `dispatch_chunks` now validates the 5-minute step
  and handles empty ranges, MNSP inactive fixed-loading relaxation now uses a 100,000 MW floor so
  negative losses or zero-extent curves cannot spuriously bind, `read_solved_fcas_prices` now checks
  dual finiteness, and remaining private `PowerSimulations` accesses are wrapped in `psi_compat.jl`.
- `read_mnsp_offers`, `read_mnsp_links`, and `read_demand` now deduplicate overlapping
  `archive_month` partitions by `archive_month DESC`, `read_mnsp_links` checks that
  `MNSP_INTERCONNECTOR` is cached, `read_demand` and `read_uigf` use the half-open interval-ending
  `DUDETAILSUMMARY` predicate (`START_DATE < SETTLEMENTDATE <= END_DATE`), `set_regional_availability!`
  now handles single-interval ranges and thermal/storage-only systems, `read_units` fixes its
  omission check and warning text, and `_composite_up_ramp` propagates `NaN` `initial_mw`.
- `AustralianElectricityMarketsCache` now escapes `temp_directory` with `sql_quote`, isolates per-PID
  temp directories, closes DuckDB connections on initialization failure, tracks closed state via
  `Base.isopen(db)` so `Base.show` is safe on closed and remote `AEMDB` instances, joins remote URIs
  with `/` on Windows, and declares `cached_date_range` `public`.
- `AustralianElectricityMarketsData` now uses HTTPS URLs, sends a package-identifying `User-Agent`
  header, classifies only HTTP 404 as `MissingDataError` and other non-transient HTTP/protocol
  errors as `DownloadError` (with `Base.showerror` methods and `public` declarations), explicitly
  types all 20 remaining `TABLE_SPECS` columns in `COLUMN_TYPES`, fixes multi-byte UTF-8 CSV field
  slicing, releases `Mmap` handles before unlinking ZIPs, handles quoted `I,` headers and mid-file
  schema changes, writes local partitions atomically via staging, rejects inverted/empty date
  ranges, validates `Content-Range` and range-block lengths in legacy archive reads, and reuses a
  single DuckDB connection across deduplicated tables in `populate_legacy_archive`.
- `benchmarks/nempy/nempy_benchmark.jl` now honours `--populate-only` and `--hive` and computes
  `error_rrp` from `RRP_solved - RRP_published`; `benchmarks/runner/populate_cache.jl` imports
  `cached_months` from `AustralianElectricityMarketsCache`; and `benchmarks/runner/batch_run_worker.jl`
  closes the cache with `close(db)`.

### Documentation

- The documentation follows the Explanation, Tutorials, How-to and Reference layout. It adds an
  introduction to the NEM, NEMDE formulation chapters (energy, FCAS, interconnectors, fast start,
  pricing), an "Intro to PowerSimulations.jl" tutorial series (JuMP, PowerSystems.jl, and
  PowerSimulations.jl), and how-to pages for each NEMDE template preset.
- Literate pages are pre-rendered into `docs/frozen/`, so the docs build runs no Literate code.
- Exported names are documented and checked in the docs build.
- Added AEMO data attribution and BSD-3-Clause software vs. bundled data license-scope notices in
  `README.md`, `docs/src/index.md`, and `AustralianElectricityMarkets/data/isp2025/README.md`, and
  removed unused `docs/data/` Git LFS snapshots.
- The docs site title is shortened to `AEM.jl`, so it fits the sidebar header.
- An About > Benchmark page reports the accuracy of the latest NEMDE benchmark run: 1,000 sampled
  2025 intervals compared with the published NEMDE outcomes.
- The NEMDE chapters list the assumptions made where AEMO gives no rule and the known deviations
  from NEMDE, and the roadmap lists the planned work.
- The maintainer's email address is removed from the `LICENSE` files, `Project.toml` files, READMEs,
  and documentation; commercial licensing inquiries now go through the maintainer's GitHub profile.
- Added `AustralianElectricityMarketsSimulations/NOTICE.md` (BSD-3-Clause attribution for adapted
  `PowerSimulations.jl` code), added `nempy`'s BSD-3-Clause notice to `NOTICE.md` and
  `benchmarks/data/README.md`, aligned standalone package `LICENSE` files and `docs/` / `benchmarks/`
  license scope, added `AustralianElectricityMarketsData/README.md`, dropped unused
  `AustralianElectricityMarkets/data/isp2025/heatrates.csv`, and fixed broken documentation examples,
  stale docstrings, and unused package dependencies.

## [0.1.3] - 2026-03-09

### Added

- **Literate.jl Documentation**: Switched all documentation examples from hand-written Markdown to [Literate.jl](https://fredrikekre.github.io/Literate.jl/v2/), enabling executable, tested documentation notebooks (#61).

### Changed

- **nemdb v0.4.0**: Bumped the `nemdb` Python dependency to v0.4.0, updating API call signatures in `AustralianElectricityMarketsData.jl` and `configurations.jl` accordingly (#60).
- **Build System**: Streamlined the documentation CI workflow and added Git LFS tracking for test Parquet fixtures (#59).
- **CI Rollback**: Restored stable CI/CD configuration for Documentation and TagBot workflows (#56).

### Fixed

- Removed stale fetch test helper calls in `test/fetch_data.jl` (#57).

## [0.1.2] - 2026-01-31

### Added

- **Storage Model Support**: Introduced full support for battery storage components (`EnergyReservoirStorage`).
- **Bi-directional Bidding**: Added automated handling of both generation ("GEN") and load ("LOAD") market bids for storage units.
- **New Documentation**: Added a comprehensive "Clearing with Batteries" example (`docs/src/examples/clearing-with-batteries.md`).
- **Decremental Cost Curves**: Added support for concave decremental variable cost curves derived from load bids.

### Changed

- **Parser Refactoring**: Significant overhaul of `set_market_bids!` in `src/parser.jl` to handle storage components separately from standard generators.
- **Bid Extraction Logic**: Improved `PiecewiseStepData` extraction to correctly handle the directionality of bids.
- **Documentation Updates**: Updated multiple existing examples (`economic_dispatch.md`, `market_bids.md`, `interchanges.md`) to reflect the new storage model capabilities.

### Fixed

- **Storage Capacity Scaling**: Fixed an issue where storage capacity was not correctly scaled by `base_power` during component addition in `region_model.jl`.

## [0.1.1] - 2026-01-27

### Added

- New project roadmap documentation (`docs/src/roadmap.md`).

### Changed

- **CI/CD Overhaul**: Streamlined GitHub Actions workflows, merging test and CI scripts into a unified `Test.yml`.
- **Quality Control**: Add hooks to `pre-commit` for automated linting and formatting.
- **Documentation**: Cleanup of examples, fixing typos, and improving cross-linking.
- **Project Structure**: Removed deprecated `geoutils.jl` and simplified `Project.toml` dependencies.

### Fixed

- Link duplication and typos in documentation examples (#44).

## [0.1.0] - 2026-01-26

### Added

- **Mock Testing Framework**: Introduced `test/mock_data.jl` for generating Hive-partitioned Parquet datasets, enabling offline and fast testing.
- **Comprehensive Testing**: Added extensive unit tests for `RegionModel`, `DataReader`, and time-series setters.
- **New Examples**: Added "Gathering Data" example documentation.
- **Cloud Support**: Enhanced database reader and parsers for better compatibility with cloud storage (S3/GCS) and Hive-partitioned layouts.

### Changed

- **Licensing**: Formalized the project under the BSD 3-Clause license.
- **Interconnector Logic**: Refactored `region_model.jl` to correctly handle interconnector constraints and directionality.

### Fixed

- Bug in interface definitions and interchange examples (#42).
- Date range ceiling and boundary issues in data parsers (#38).
- Various minor fixes in `parser.jl` for 5-minute vs 30-minute resolution handling.

---

[Unreleased]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.3...HEAD
[0.1.3]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/ymiftah/AustralianElectricityMarkets.jl/releases/tag/v0.1.0
