# AustralianElectricityMarkets.jl

Julia monorepo that turns AEMO **NEMWEB (MMSDM)** market data into **PowerSystems.jl** `System`s and
solves NEM dispatch replicas of them with **PowerSimulations.jl**. It is a Julia 1.13 workspace of
four packages sharing the root `Manifest.toml`, plus one standalone package with its own manifest:

| Package | Path | Responsible for |
| --- | --- | --- |
| `AustralianElectricityMarketsCache` | `AustralianElectricityMarketsCache/` | Shared configuration, DuckDB connections, cache metadata and partition inspection. No market readers or population pipeline. |
| `AustralianElectricityMarketsData` | `AustralianElectricityMarketsData/` | NEMWEB download and Hive-partitioned parquet population, plus the ISP PLEXOS XML load and cache build. No PLEXOS property resolution (that lives in Portfolio). Depends on Cache, with no AEM, AEMSim or PowerSystems dependency. |
| `AustralianElectricityMarkets` | repo root (`src/`) | Domain types, Readers submodule, PSY system construction and modification, attached-data accessors, per-interval NEM inputs and market-rule tables (CVP factors, MPC). Depends on Cache, with no Data or Simulations dependency. |
| `AustralianElectricityMarketsSimulations` | `AustralianElectricityMarketsSimulations/` | NEMDE problems in PSI: `AbstractNEMDispatch` device formulations (batteries included), FCAS market and trapezium formulations, NEM constraint formulations, NEMDE template builder and its presets, decision-model constructor and pre-flight checks. The overnight batch runner is in `scripts/batch_run.jl`. |
| `AustralianElectricityMarketsPortfolio` | `AustralianElectricityMarketsPortfolio/` | 2026 ISP PLEXOS portfolio package. Holds the ISP source records (`read_isp_source`) and PLEXOS property resolution (`resolve_property`, `resolve_properties`). The `AEMInvestmentPortfolio` wrapper over a `PSIP.Portfolio` is still to come. Depends on Cache, with no Data, AEM or Simulations dependency. Standalone: its own `Manifest.toml`, because PSIP requires HTTP 1.x while the workspace resolves 2.7.1. |

## Quick start

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using Dates

db = aem_connect()                                    # AEMDB wrapper over DuckDB.DB
populate(db, :DISPATCHPRICE, Date(2025, 1, 1), Date(2025, 1, 3))
date_range = start:Minute(5):stop                     # half-open interval-ending stamps
sys = nem_system(db, RegionalNetworkConfiguration(); date_range)  # energy-only regional system
sys = nem_system(db, NEMDEConfiguration(); date_range)
                                                      # NEMDE system: bids, FCAS, constraints, losses
```

Cache layout: `~/.nemdb_cache/<TABLE>/archive_month=YYYY-MM-01/*.parquet`. Configuration is entirely
via the `HiveConfiguration` struct (`filesystem = "file" | "s3" | "gs"`); no env vars are read.

## Commands

```bash
julia --project -e 'using Pkg; Pkg.test()'                                         # root suite
julia --project=AustralianElectricityMarketsCache -e 'using Pkg; Pkg.test()'       # Cache suite
julia --project=AustralianElectricityMarketsData -e 'using Pkg; Pkg.test()'        # Data suite
julia --project=AustralianElectricityMarketsSimulations -e 'using Pkg; Pkg.test()' # Simulations suite
julia --project=AustralianElectricityMarketsPortfolio -e 'using Pkg; Pkg.test()'   # Portfolio suite
julia --project=docs docs/make.jl            # Literate + Documenter/Vitepress
pre-commit run -a                            # Runic + markdownlint + yamlfmt (CI "Linting" job)
# Real-data integration suite: local only (not in Pkg.test or CI), reads ~/.nemdb_cache
julia --project=AustralianElectricityMarketsSimulations/test \
    AustralianElectricityMarketsSimulations/test/real_data/runtests.jl [hive_location]
```

The four workspace suites run on generated test data and never hit the network; the Portfolio
suite is a package-load and Aqua check in its own environment. Each package has its own CI
workflow with native `paths` filters including its source dependencies, plus the shared fixtures
where a suite uses them. Dependency or test CI changes and tags run all packages. Manual dispatch
tests the selected workflow's package. See the README's continuous integration section.

**Run only the test groups your change touches.** The root and Simulations runners take group
names (listed in `TEST_GROUPS` at the top of each `runtests.jl`; no arguments runs everything):

```bash
julia --project -e 'using Pkg; Pkg.test(; test_args = ["fcas", "timeseries_setters"])'
julia --project=AustralianElectricityMarketsSimulations/test \
    AustralianElectricityMarketsSimulations/test/runtests.jl fcas_market effective_offers
```

Pick the groups whose test file covers the source you edited (e.g. `src/types/fcas.jl` → `fcas`,
`fcas_scaling`, `fcas_service`; `…Simulations/src/formulations/fcas.jl` → `fcas_market`). Run the full
suites only for cross-cutting changes (shared fixtures, runner, dependencies, a change in one
package that the next one consumes) or before opening a PR. Use absolute paths when launching Julia
from a backgrounded subshell. Shared fixtures: `test/fixtures/mock_data.jl`
(root and Simulations), `test/integration/pscb_*.jl` (root and Simulations), and
`…Simulations/test/toy_fixture.jl` / `template_helpers.jl`; each runner loads its fixtures up
front, so every group runs on its own.

## Where things live

| Path | Role |
| --- | --- |
| `…Cache/src/tables.jl` | `TABLE_SPECS`, table lookup and supported-table metadata |
| `…Cache/src/isp_cache.jl` | ISP cache path and scenario schema helpers |
| `…Data/src/nemweb_load/column_types.jl` | `COLUMN_TYPES`; unlisted columns silently become `VARCHAR` |
| `src/AustralianElectricityMarkets.jl` | exports, includes, `@doc` re-binding of Readers/Cache/RegionModel names |
| `src/types/` | Domain types, constructors, field accessors and type-specific calculations (`NEMUnitData`, `NEMUnitState`, bids, FCAS, generic constraints, losses, tie-break) |
| `src/readers/` | Readers submodule; one file per external-data category |
| `src/system/` | System construction and modification; RegionModel submodule |
| `src/system/nemde_inputs.jl`, `src/system/nemde_inputs/` | `_set_nemde_inputs!`, the last stage of `nem_system(db, NEMDEConfiguration(); date_range)`: one writer per input family, the forecast transform and the availability record |
| `src/derivations/` | Scalar run-input kernels (state, energy, ramps, FCAS, fast-start, tie-break, loss demand): `Float64` inputs and an `NEMUnitState`, no System access |
| `src/network_configurations/` | `NetworkConfiguration` and its `RegionalNetworkConfiguration` and `NEMDEConfiguration` variants |
| `src/accessors/` | Attached component data and time-series lookup |
| `…Simulations/src/types/` | PSI parameter, variable, constraint and slack types and formulation structs; `dispatch.jl` holds the dispatch, initial-condition and fast-start types and the telemetry and observed-state accessors of a NEMDE unit |
| `…Simulations/src/formulations/` | `AbstractNEMDispatch` device formulations, FCAS, generic-constraint, loss, MNSP, slack and tie-break formulations |
| `…Simulations/src/templates/` | `template_nemde`, the keyword builder, and its presets |
| `…Simulations/src/problems/` | `NEMDispatchProblem`, the closed-loop sequence and the HiGHS optimizer settings |
| `…Simulations/src/results/` | Solved and violation readers of PSI results: `read_solved_interval`, `read_constraint_violations`, `read_solved_prices`, `read_solved_fcas_prices`, and the comparison against published outcomes |
| `…Simulations/src/checks/` | Pre-flight checks run before a build, one file per thing checked |
| `…Simulations/src/psi_compat.jl` | shims over the pinned PowerSimulations fork |
| `scripts/batch_run.jl` | overnight batch run of random trading days or sampled intervals on the AEMSim run API |
| `data/precompile_hive/` | committed mock NEMWEB cache that the AEM and AEMSim precompile workloads run on; regenerated by `scripts/precompile_hive.jl` |
| `…Portfolio/src/isp_properties.jl` | PLEXOS property resolution over ISP source records: precedence rules, timeslice matching, property catalogue |
| `docs/adr/` | architecture decisions; design rationale goes here |
| `docs/adr/nemde-documentation-audit.md` | conformance register against AEMO's documentation; record follow-up work here or in an ADR |

## Standards

- **Runic** is the formatter, run it at the end of a task.
- Every function ends in an explicit `return` (bare `return` for `nothing`-returning functions).
- Docstrings: signature line, one or two sentences of prose, then `# Arguments` / `# Returns` /
  `# Fields` / `# Example`; cross-reference with `` [`name`](@ref) ``.
- **Docstrings are reference documentation.** State what the function does, its arguments and its
  return value, in at most a short paragraph before `# Arguments`. Design rationale, test findings
  and history go in `docs/adr/`.
- **Docstrings, comments and user-facing text stand on their own**: they never cite `docs/adr/` or
  an ADR number. ADRs are internal memory for agents, not documentation for users of this package.
- **Comments are one or two lines**, reserved for the genuinely non-obvious, saying *what* the
  non-obvious thing is.
- Naming: NEMWEB tables/columns stay `SCREAMING_CASE`; Julia API is `snake_case`; private helpers
  are `_`-prefixed; mutating functions take `!`.
- Mutation verbs describe the operation: `set_...!` assigns or replaces a property, input or
  named dataset; `add_...!` creates components or services in a system; `attach_...!` associates
  supplemental attributes or metadata with existing components. State repeat-call behaviour in
  each public mutator's docstring; the verb alone does not guarantee idempotence.
- Export the user workflow only (connection, configurations, `nem_system`, readers, domain types and
  their accessors). Names a sibling package or an advanced user needs (pipeline stages, CVP factors,
  series names, derivation kernels) are declared `public`, not exported. A sibling never imports a
  `_`-prefixed name: make it `public` first.
- `date_range` is positional in readers and setters, and a keyword in `nem_system` and `nem_network`,
  whose second positional slot is the configuration. `as_of` and `resolution` are always keywords;
  `resolution` defaults to `Minute(5)`.
- Names exported from Cache or the Readers/RegionModel submodules are re-exported at the top
  level with `@doc (@doc Sub.f) f` so Documenter resolves the docstring from the top-level name.
- DataFrame work uses `@chain`. Parquet access goes through **DuckDB.jl**: `read_hive` returns a
  SQL source fragment you query with `DuckDB.execute`.
- Keep `CHANGELOG.md`'s `## [Unreleased]` current. PRs need green tests and Linting,
  and updated docs.
- Scaffolded by BestieTemplate.jl (`.copier-answers.yml`); workflows and pre-commit config are
  copier-managed and can be clobbered on template update.
- No em-dashes in prose.

## NEM correctness

Any change to the optimisation model (a dispatch, FCAS, constraint or loss formulation in
`…Simulations/src/`, or the NEM types, bids and limits it reads from `src/`) must be checked against
AEMO's official documentation. Load the user-level `nem-expert` skill during planning and again when
reviewing the change. It is installed in `~/.agents/skills/nem-expert/` and is shared across
projects. Follow its source-routing guidance and cite the matching AEMO source for every variable
bound, constraint and cost term. Record any departure from AEMO in an ADR.

## Releasing

- Packages are registered separately from their folders: `@JuliaRegistrator register subdir=<Folder>`, the root package without `subdir`.
- Order: Cache, then AEMData and AEM, then AEMSim.
- A version-bump PR bumps every changed package and the compat of its siblings together. Sibling
  compat pins the minor series (`~0.2.0`), since siblings share `public` internals.
- Registrator comment per package, in order, each after the previous merges in General.
- Tags: root `vX.Y.Z`; subfolder packages `<PackageName>-vX.Y.Z` (TagBot).
- `TestRegistered` (manual) strips `[sources]`, workspace and manifests, then tests each package against registered siblings.
- AEMSim is blocked until the PowerSimulations fork changes are released upstream.

## Gotchas

- The precompile workloads read `data/precompile_hive/`, a snapshot of `test/fixtures/mock_data.jl`, so
  they ship with the registered packages. After changing the fixture or the tables `nem_system` reads,
  run `julia --project=test scripts/precompile_hive.jl`; the root `precompile_hive` test group fails
  until the snapshot matches, and a stale snapshot can fail AEM's precompilation.
- `populate` is idempotent (skips months already cached); pass `force_new = true` after changing a
  `TABLE_SPECS` column list.
- `read_hive` uses `union_by_name = true`, so old partitions read back `NULL` for newly added columns.
  `DUDETAILSUMMARY.DISPATCHSUBTYPE` is one: without it, wholesale demand response units are left
  unavailable instead of being built as generators.
- DuckDB.jl cannot prepare multiple statements at once: issue `INSTALL httpfs` and `LOAD httpfs`
  as separate `DuckDB.execute` calls.
- PSY component types that get serialized must live in the **top-level** `AustralianElectricityMarkets`
  module: `IS.get_module` only resolves top-level package names, so submodule-nested types break
  `System` JSON round-trips.
- Simulations depends on a **pinned PowerSimulations fork** (`[sources]` in its `Project.toml`);
  check PSI behaviour against that revision, not upstream. The root `Project.toml` also pins forks of
  InfrastructureSystems and HDF5. PowerSystems is the registered release.
- NEMDE systems use stock PowerSystems devices (`NEM_DISPATCH_DEVICE_TYPES`) each carrying a
  `NEMUnitData` supplemental attribute (offer, registration, telemetry, observed state); a device is a
  NEMDE unit when `has_nem_unit_data` holds, never by its type. Regional systems carry none.
- Series-key fields of the typed structs are `IS.StaticTimeSeriesKey`; store the static key, never a
  forecast key.
- AEM writes every NEMDE input once, in `nem_system`; AEMSim never writes to the System (no PSY/IS
  mutator, `add_time_series!`, `set_available!` or `ext` write under `…Simulations/src/`). Set device
  availability before `nem_system` builds the NEMDE inputs: `validate_template` refuses a System whose
  availability changed afterwards. The run interface is `nem_system -> DecisionModel(NEMDispatchProblem,
  template, sys) -> Simulation -> build! -> execute!`; `DecisionModel` takes no `horizon`, `interval` or
  `resolution`.
