# 0121 AEMSim runs on the registered PowerSimulations 0.38

## Status

Accepted. Supersedes [0014](0014-pinned-powersimulations-fork-for-area-balance-duals.md) and the "Remaining fork
dependencies" section of [0109](0109-aemsim-owns-constraint-targets-and-area-balance-slack.md); changes the first
consequence of [0072](0072-separately-registered-packages.md).

## What

- `AustralianElectricityMarketsSimulations` no longer pins the `ymiftah/PowerSimulations.jl` fork. It resolves the
  registered PowerSimulations 0.38.5, with compat `=0.38.5`.
- The root `[sources]` entry of InfrastructureSystems points at the upstream repository (`787856a`, version 3.6.4,
  which contains the forecast-cache sizing change merged upstream as InfrastructureSystems #672), not at the fork.
- The 15 fork commits of the old pin (`6224cea`) are handled as follows.

| Fork change | Now |
| --- | --- |
| `add_parameters!(...; meta, time_series_name)` (`6105d65`, `5bae9b5`) | `_add_time_series_parameters!` in `psi_compat.jl`, a copy of PSI's private adder with the meta and series name chosen by the caller. |
| `OrderedDict` system expressions (`1391350`) | `OrderedCollections = "1"` in AEMSim's `[deps]` and `[compat]`. PSI 0.38.5 fails in `_make_system_expressions!` under OrderedCollections 2. |
| Infinite row bounds in the numerical check (`5904194`) | NEM problem types default `check_numerical_bounds = false` and refuse `true`. |
| Infinite `Interval` bounds in model export (`a2c6abe`) | `problems/solve.jl`: `solve_impl!` and `serialize_optimization_model` methods for NEM problem types write JSON through `_write_model_json`. |
| Clear primal starts for the dual LP (`e1a8f75`) | NEM problem types default `warm_start = false`, so no starts are ever set. |
| Restore integers when the dual LP fails (`86c6099`) | `solve_impl!` for NEM problem types records the integer variables before the solve, restores any that are no longer integer after it, and then fails the solve. |
| Objective resync after all-zero steps (`6224cea`) | Dropped. AEMSim adds invariant objective terms only. |
| Escape `/` in store dataset names (`1c1ab74`) | Dropped. Constraint names are container axes, not key metas; a test runs a `/`-named constraint through the HDF5 store. |
| `is_milp` memo (`e8e2f7e`), incremental output cache size (`87804b2`), `has_time_series` skip (`4bb2878`), metadata cache (`c16ab7e`, `0ab1d0b`) | Dropped. Performance only. |
| Reduced-branch emulation parameters (`0857a29`) | Dropped. AEMSim has no emulation model. |

## Why

- AEMSim could not be registered while it resolved a fork. Every change AEMSim needs for correct results has an
  equivalent in its own code, on its own types, so none is type piracy.
- `_add_time_series_parameters!` is called only with AEMSim parameter types. Stock updates work on the resulting
  containers because every call site passes exactly the devices that carry the series.
- A copy of a private PSI function is a maintenance cost. It sits in `psi_compat.jl`, the file re-checked on every PSI
  upgrade.

## Consequences

- **Stock problem types.** A `DecisionModel` of a stock PSI problem type that carries AEMSim formulations must be
  built with `check_numerical_bounds = false` and solved with `solve!(model; export_optimization_problem = false)`.
  PSI's check crashes on an infinite row bound, and its JSON writer refuses one. AEMSim cannot change either for a
  problem type it does not own. Removing the infinite bounds from the rows themselves (generic-constraint invocation
  rows, fast-start ramp rows) would lift this and is not done here: it changes the optimisation model.
- **Dual LP failure.** With the fork, a failed dual LP restored the integer variables and the solve succeeded. Now
  AEMSim restores them and the solve fails, so a step without prices is never reported as solved and a later step
  allowed by `allow_fails` solves the integer model. Leaving the model relaxed was rejected: the next step solved a
  linear program with the binaries fixed at the previous interval's values and reported success. Starts are off by
  default, which removes the known cause (see the known issue in 0109). A caller who passes `warm_start = true`
  brings that cause back.
- **Compat.** AEMSim uses about 160 non-exported PowerSimulations names and a copy of its parameter adder, so a
  patch release can break it without a load error. Compat is `=0.38.5`, and a test asserts that version. An upgrade
  is: re-check `psi_compat.jl` and `problems/solve.jl` against the new source, then move both.
- **Review.** Aqua finds no type piracy and no method ambiguity involves AEMSim: every method added to a
  PowerSimulations function is constrained by an AEMSim type, some only through a type parameter of
  `DecisionModel`, `ServiceModel`, `ParameterKey` or `InitialCondition`.
- **Performance.** The dropped performance commits were measured on the fork at 74% of result-writing time in a
  288-step replay (output cache size) and 42 ms against 20 ms per step of parameter updates (in-memory time series).
  A profiled 24-step run of 2026-06-04 on stock PSI 0.38.5 (about 2.4 s per step) spends 84% of the run in the
  solver, 11% in parameter updates (7% in time-series metadata queries), 1% in result writing and 0.2% in the output
  cache size sum. The cache size change is not worth carrying; the metadata queries are the larger cost.
  Run back to back over the trading day of 2026-06-04 (288 steps), the fork takes 438.7 s (1523 ms per step, 100 GiB
  allocated) and stock PSI 445.5 s (1547 ms per step, 119 GiB): 1.5% slower, from one run of each.
- **Results.** On that day the two give the same energy prices (1440 of 1440) and the same FCAS prices but for 16 of
  14,400, all in Tasmania and 15 of them raise regulation at \$4.72 against \$5.72. The published price agrees with
  the fork on 8 of the 16 and with stock PSI on the other 8.
- **Registration.** AEMSim is still blocked by the `[sources]` pins of unreleased upstream commits of HDF5 and
  InfrastructureSystems.

## Follow-up

- Drop `OrderedCollections` from AEMSim when a PSI 0.38 release builds under OrderedCollections 2.
- Upstream candidates, none needed by AEMSim: the output cache size, the `/` escape of dataset names, the objective
  resync, and the two infinite-bound fixes (which would lift the stock problem type restriction).
