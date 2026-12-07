# AustralianElectricityMarkets.jl

Julia monorepo that turns AEMO **NEMWEB (MMSDM)** market data into **PowerSystems.jl** `System`s and
solves NEM dispatch replicas of them with **PowerSimulations.jl**. It is a Julia 1.13 workspace of
four packages, plus the `benchmarks` and `docs` subprojects, sharing the root `Manifest.toml`, and
one standalone package with its own manifest:

| Package (and folder) | Responsible for | Depends on |
| --- | --- | --- |
| `AustralianElectricityMarketsCache` | Configuration, DuckDB connections, cache metadata, table specs | none of the others |
| `AustralianElectricityMarketsData` | NEMWEB download and Hive-partitioned parquet population; the ISP PLEXOS, IASR and open-data grid caches | Cache |
| `AustralianElectricityMarkets` (AEM) | Domain types, readers, PowerSystems system construction, per-interval NEM inputs | Cache |
| `AustralianElectricityMarketsSimulations` (AEMSim) | NEMDE problems in PowerSimulations: formulations, templates, problems, results, pre-flight checks | AEM |
| `AustralianElectricityMarketsPortfolio` | 2026 ISP PLEXOS source records and property resolution; standalone, with its own `Manifest.toml` because PSIP requires HTTP 1.x | Cache |

Keep these dependency directions: Data and AEM never depend on each other, and nothing depends on
AEMSim.

## Commands

```bash
julia --project=AustralianElectricityMarketsCache -e 'using Pkg; Pkg.test()'
julia --project=AustralianElectricityMarketsData -e 'using Pkg; Pkg.test()'
julia --project=AustralianElectricityMarkets -e 'using Pkg; Pkg.test()'
julia --project=AustralianElectricityMarketsSimulations -e 'using Pkg; Pkg.test()'
julia --project=AustralianElectricityMarketsPortfolio -e 'using Pkg; Pkg.test()'
julia --project=benchmarks benchmarks/test/runtests.jl   # benchmarks and batch-runner suite
julia --project=docs docs/make.jl                        # documentation
pre-commit run -a                                        # Runic, markdownlint, YAML checks (CI "Lint" job)
```

All five suites run on generated test data and never hit the network. The AEM and Simulations
runners take test group names, listed in `TEST_GROUPS` at the top of each `test/runtests.jl`. Run
the groups covering the source you edited, and the full suites for cross-cutting changes or before
opening a PR:

```bash
julia --project=AustralianElectricityMarkets -e 'using Pkg; Pkg.test(; test_args = ["fcas", "timeseries_setters"])'
julia --project=AustralianElectricityMarketsSimulations/test \
    AustralianElectricityMarketsSimulations/test/runtests.jl fcas_market effective_offers
```

## Where things live

| Path | Role |
| --- | --- |
| `…Cache/src/tables.jl` | `TABLE_SPECS`: the supported NEMWEB tables and their columns |
| `…Data/src/grid/aemo_equipment.jl`, `…Data/data/grid/` | AEMO equipment list matching and the conflation of grid circuits and ratings; reviewed `substation_aliases.csv` and `line_overrides.csv` of the grid build |
| `…Data/src/nemweb_load/column_types.jl` | `COLUMN_TYPES`; unlisted columns silently become `VARCHAR` |
| `AustralianElectricityMarkets/src/AustralianElectricityMarkets.jl` | Exports and includes |
| `AustralianElectricityMarkets/src/types/` | Domain types, their accessors and type-specific calculations |
| `AustralianElectricityMarkets/src/readers/` | Readers submodule, one file per external-data category |
| `AustralianElectricityMarkets/src/system/` | System construction; `nemde_inputs/` writes the per-interval NEMDE inputs |
| `AustralianElectricityMarkets/src/derivations/` | Scalar run-input kernels, with no System access |
| `AustralianElectricityMarkets/src/network_configurations.jl` | `RegionalNetworkConfiguration`, `NEMDEConfiguration`, `NodalNetworkConfiguration` and `ISPSubregionalConfiguration` |
| `…Simulations/src/types/`, `formulations/` | PowerSimulations types and the NEM device, FCAS, constraint and loss formulations |
| `…Simulations/src/templates/`, `problems/`, `results/`, `checks/` | Template builder, problem types, result readers, pre-flight checks |
| `…Simulations/src/psi_compat.jl` | Overrides of, and calls into, private PowerSimulations internals |
| `benchmarks/` | Workspace subproject for NEMDE validation and benchmarking: batch runner, statistics, benchmark and diagnosis scripts, reports and their regression tests |
| `AustralianElectricityMarkets/test/fixtures/mock_data.jl` | Generated test data shared by the AEM, Simulations and benchmarks suites |
| `…Data/src/grid/` | Open-data grid build (OpenStreetMap, Geoscience Australia, OpenElectricity) into `grid.duckdb` |
| `…Data/src/isp2026/` | ISP PLEXOS cache build and the IASR workbook readers |
| `AustralianElectricityMarkets/data/grid/` | Committed unit-bus, ISP node and ISP cut-set overrides for the grid networks |
| `scripts/grid_validation/` | Validation layers of the nodal and ISP sub-regional networks against NEM data |
| `…Portfolio/src/isp_properties.jl` | PLEXOS property resolution over ISP source records |

## Standards

- **Runic** is the formatter. Run `pre-commit run -a` at the end of a task.
- Every function ends in an explicit `return` (bare `return` for `nothing`-returning functions).
- Docstrings are reference documentation: signature line, one or two sentences of prose, then
  `# Arguments` / `# Returns` / `# Fields` / `# Example`; cross-reference with `` [`name`](@ref) ``.
  Design rationale and history go in the pull request, not in docstrings.
- Comments are one or two lines, reserved for the genuinely non-obvious.
- Naming: NEMWEB tables and columns stay `SCREAMING_CASE`; the Julia API is `snake_case`; private
  helpers are `_`-prefixed; mutating functions take `!`.
- Mutation verbs: `set_...!` assigns or replaces, `add_...!` creates components or services,
  `attach_...!` associates supplemental attributes with existing components. State repeat-call
  behaviour in each public mutator's docstring.
- Export the user workflow only. Names a sibling package or an advanced user needs are declared
  `public`, not exported. A sibling never imports a `_`-prefixed name: make it `public` first.
- `date_range` is positional in readers and setters, and a keyword in `nem_system` and
  `nem_network`. `as_of` and `resolution` are always keywords; `resolution` defaults to `Minute(5)`.
- Names exported from Cache or the Readers/RegionModel submodules are re-exported at the top level
  with `@doc (@doc Sub.f) f`.
- DataFrame work uses `@chain`. Parquet access goes through DuckDB.jl: `read_hive` returns a SQL
  source fragment you query with `DuckDB.execute`.
- No em-dashes in prose.
- PRs need green tests and Lint, updated docs, and an entry under `## [Unreleased]` in
  `CHANGELOG.md`.

## NEM correctness

Any change to the optimisation model (a dispatch, FCAS, constraint or loss formulation in AEMSim, or
the NEM types, bids and limits it reads from AEM) must be checked against AEMO's official
documentation. Cite the matching AEMO source for every variable bound, constraint and cost term in
the pull request, and state any departure from AEMO there.

## Gotchas

- The precompile workloads read `AustralianElectricityMarkets/data/precompile_hive/`, a committed
  snapshot of the test fixture. After changing `mock_data.jl` or the tables `nem_system` reads, run
  `julia --project=AustralianElectricityMarkets/test scripts/precompile_hive.jl`; the AEM
  `precompile_hive` test group fails until the snapshot matches.
- `read_hive` uses `union_by_name = true`, so old partitions read back `NULL` for newly added
  columns. `populate` skips months already cached; it needs `force_new = true` after a `TABLE_SPECS`
  column list changes.
- Registration tables whose monthly archive holds the whole table (`DUDETAILSUMMARY`, `DUDETAIL`,
  `GENUNITS`, `STATION`, `INTERCONNECTOR`, ...) are read from the archive of the `date_range`
  (`_read_hive_snapshot`), never from the newest one on disk.
- DuckDB.jl cannot prepare multiple statements at once: issue each in its own `DuckDB.execute`.
- PowerSystems component types that get serialized must live in the top-level
  `AustralianElectricityMarkets` module, not a submodule, or `System` JSON round-trips break.
- PowerSimulations compat is held at `=0.38.5`. What stock PowerSimulations lacks lives in
  `psi_compat.jl` and `problems/solve.jl`; on an upgrade, re-check both and move the compat and the
  version test in `test/psi_compat.jl` together.
- NEM rows carry infinite bounds, which PowerSimulations' numerical-bounds check and JSON model
  export reject. NEM problem types handle both; a stock problem type with AEMSim formulations needs
  `check_numerical_bounds = false` and `solve!(model; export_optimization_problem = false)`.
- A device is a NEMDE unit when `has_nem_unit_data` holds (it carries a `NEMUnitData` supplemental
  attribute), never by its type. Regional systems carry none.
- Series-key fields of the typed structs are `IS.StaticTimeSeriesKey`, never a forecast key.
- AEM writes every NEMDE input once, in `nem_system`; AEMSim never writes to the System. The run
  interface is `nem_system -> DecisionModel(NEMDispatchProblem, template, sys) -> Simulation ->
  build! -> execute!`.
