# [Validate inputs and diagnose discrepancies](@id diagnostics-validation)

How to inspect the NEMDE build report, run pre-flight template checks, read targeted
dispatch/price/violation diagnostics, and resolve common build or solve errors.

## Inspect the system build report

`nem_system(db, NEMDEConfiguration(); date_range)` attaches a [`NEMBuildReport`](@ref) to
`sys` recording every constraint or term that was skipped, dropped, defaulted, or missing an
interval during assembly:

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsSimulations
import PowerSimulations as PSI

report = get_build_report(sys)

get_skipped_constraints(sys)            # constraints omitted from sys and reason
get_dropped_terms(sys)                  # LHS terms dropped (e.g. retired DUIDs)
get_missing_constraint_intervals(sys)   # invoked intervals absent from RHS series
get_defaulted_constraint_weights(sys)   # constraints using a fallback CVP weight
get_unavailable_constraints(sys)        # constraints marked unavailable
```

A dropped term for a unit not registered over `date_range` contributes zero and is allowed.
Every other dropped term or non-vacuous skipped constraint is rejected during model build so
the solver never runs on a silent partial left-hand side.

## Run pre-flight checks before building

`PSI.build!` calls `PSI.validate_template` automatically on any `DecisionModel` backed by
`NEMDispatchProblem` or `NEMClosedLoopDispatchProblem`. You can also run each check directly
without modifying `sys`:

```julia
template = template_nemde()

# Report constraints that `template` will omit (e.g. :no_available_device, :unmodeled_fcas_service)
skipped = template_skipped_constraints(sys, template)

# Verify template device coverage, constraint reports, and availability consistency
check_template_against_sys(template, sys)

# Verify every modeled available FCASService has buildable devices and observed initial_mw
check_fcas_services(template, sys)

# Verify FCAS requirement constraints carry unit factor (1.0) on their regional FCAS terms
check_fcas_requirement_factors(template, sys)

# Verify NEM dispatch envelope inputs on modeled devices
check_dispatch_envelope(template, sys)
```

## Read targeted results and diagnose price/dispatch gaps

Use the focused result readers on either a single-interval `PSI.OptimizationProblemResults`
or a multi-interval `PSI.SimulationProblemResults`:

```julia
# Energy ROP and RRP ($/MWh); `administered` is needed in administered price periods only
administered = read_administered_periods(db, date_range)
energy_prices = read_solved_prices(results, sys; administered)

# FCAS ROP and RRP ($/MWh); pass `resolution = DISPATCH_INTERVAL` for single-interval OptimizationProblemResults
fcas_prices = read_solved_fcas_prices(results, sys; resolution = DISPATCH_INTERVAL)

# FCAS enablement and actual availability per unit and service
fcas_dispatch = read_solved_fcas_dispatch(results, sys)

# All solved tables together (prices, dispatch, interconnectors, fcas_prices)
solved = read_solved_interval(results, sys)

# Every constraint or unit slack above tolerance
violations = read_constraint_violations(results, sys)

# Difference between solved interconnector loss and exact loss curve at solved flow
loss_gaps = read_interconnector_loss_gaps(results, sys)
```

When solved prices or dispatch diverge from published NEMDE outcomes:

1. **Check `read_constraint_violations(results, sys)` first.** In an over-constrained interval
   the prices come from a re-run with the violated constraints relaxed. A violation that differs
   from AEMO's therefore changes them. A warning in the log names an interval whose re-runs did not
   resolve it. Its prices still contain penalty prices.
2. **Check `read_interconnector_loss_gaps(results, sys)`.** Under full breakpoints, `gap_mw`
   should be near zero. Non-zero gaps indicate a thinned loss curve (`loss_breakpoints`) or
   a MIP tolerance issue (`nemde_optimizer()` sets `mip_rel_gap = 1e-9`).
3. **Check `template_skipped_constraints(sys, template)`.** Constraints skipped under a
   reduced preset (such as `template_constraints()` omitting FCAS constraints) explain
   differences from the full `template_nemde()`.
4. **Check `INTERVENTION` and `APCFLAG`.** Compare `ROP` with `ROP` and `RRP` with `RRP`. Pass
   `administered` for the `RRP` of an administered price period. During intervention intervals, pass `intervention = 1` if comparing physical dispatch rather
   than pricing runs.

## Common errors and fixes

| Error / symptom | Cause | Fix |
| --- | --- | --- |
| `validate_template` refuses a `System` after availability edits | Device availability changed after `nem_system` derived the NEMDE inputs. | Set device availability before calling `nem_system`, or rebuild `sys` from the cache. |
| Wholesale demand response (WDR) units marked unavailable | The cached `DUDETAILSUMMARY` partition has no `DISPATCHSUBTYPE` column. | Repopulate with `populate(db, :DUDETAILSUMMARY, start, stop; force_new = true)`. |
| Missing registration rows for an older month | Registration tables (`DUDETAILSUMMARY`, `DUDETAIL`, `GENUNITS`, `DUALLOC`, `STATION`, `STATIONOPERATINGSTATUS`, `INTERCONNECTOR`, `INTERCONNECTORCONSTRAINT`) are read from the archive of `date_range` rather than the newest archive on disk. | Populate those tables for the archive month of `date_range`. |
| Missing `GENCONDATA` or `SPD*CONSTRAINT` definitions | The month in which the constraint last changed is not cached. | Populate the definition tables from January 2015, and run `populate_legacy_archive(db)` once for the months before. |
| `read_solved_fcas_prices` throws `ArgumentError` about `resolution` | Single-interval `OptimizationProblemResults` does not record a step resolution. | Pass `resolution = DISPATCH_INTERVAL` explicitly. |
| `DecisionModel` rejects `horizon`, `interval`, `resolution`, or `ext` | NEM dispatch problems fix step timing to one 5-minute interval and manage `ext` internally. | Omit `horizon`/`interval`/`resolution`; pass `market_price_cap`, `area_balance_slacks`, `ocd_rerun`, or `fast_start` via `nem_dispatch_sequence`. |
