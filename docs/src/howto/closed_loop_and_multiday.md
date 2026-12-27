# [Closed-loop and multi-day runs](@id closed-loop-multiday)

Recipes for running closed-loop NEMDE trajectories, chunking multi-day horizons across
trading-day and financial-year boundaries, controlling memory, and overriding dispatch
options.

## Run a closed-loop trajectory

Pass [`NEMClosedLoopDispatchProblem`](@ref) to [`nem_dispatch_sequence`](@ref) so each
interval after the first starts from the previous interval's solved dispatch and
interconnector flow rather than AEMO's metered telemetry:

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsSimulations
using Dates
import PowerSimulations as PSI

db = aem_connect()
date_range = DateTime(2025, 1, 2, 8, 5):DISPATCH_INTERVAL:DateTime(2025, 1, 2, 9, 5)
sys = nem_system(db, NEMDEConfiguration(); date_range)
steps = dispatch_intervals(sys)

template = template_nemde()
(; models, sequence) = nem_dispatch_sequence(
    NEMClosedLoopDispatchProblem, template, sys;
    optimizer = nemde_optimizer(; output_flag = false),
    initial_time = first(steps),
)

simulation = PSI.Simulation(;
    name = "closed_loop",
    steps = length(steps),
    models,
    sequence,
    simulation_folder = mktempdir(),
    initial_time = first(steps),
)
PSI.build!(simulation; store_systems_in_results = false)
PSI.execute!(simulation)

results = PSI.get_decision_problem_results(PSI.SimulationResults(simulation), "dispatch")
solved = read_solved_interval(results, sys)
close(db)
```

Between consecutive intervals, `NEMClosedLoopDispatchProblem` carries forward unit
injection (`NEMInitialPower`) and interconnector flow (`NEMInitialFlow`), and recomputes
state-dependent inputs (ramp bounds, effective FCAS trapeziums and stranding checks, and
regulation joint-ramping limits) from the previous solved state. Each fast-start unit starts in
the dispatch mode it ended the previous solve in (see
[Fast-start dispatch](@ref nemde-fast-start)).

## Chunk multi-day horizons and control memory

`nem_system(..., NEMDEConfiguration())` requires all dispatch intervals to fall within one
trading day and one financial year. Use [`trading_day_steps`](@ref) for a single trading
day (04:05 to 04:00 next calendar day, 288 intervals) or [`dispatch_chunks`](@ref) to split
any longer `StepRange{DateTime}` cleanly across trading-day and financial-year boundaries:

```julia
steps = DateTime(2025, 6, 30, 0, 5):DISPATCH_INTERVAL:DateTime(2025, 7, 2, 0, 0)
chunks = dispatch_chunks(steps)  # splits at 04:00 trading-day and 1 July FY boundaries

db = aem_connect()
template = template_nemde()

for (k, chunk) in enumerate(chunks)
    date_range = first(chunk):DISPATCH_INTERVAL:(last(chunk) + DISPATCH_INTERVAL)
    sys = nem_system(
        db, NEMDEConfiguration();
        date_range,
        time_series_in_memory = false,
        time_series_directory = mktempdir(),
    )
    (; models, sequence) = nem_dispatch_sequence(
        NEMDispatchProblem, template, sys;
        optimizer = nemde_optimizer(; output_flag = false),
        initial_time = first(chunk),
    )
    simulation = PSI.Simulation(;
        name = "chunk_$k",
        steps = length(chunk),
        models,
        sequence,
        simulation_folder = mktempdir(),
        initial_time = first(chunk),
    )
    PSI.build!(simulation; store_systems_in_results = false)
    PSI.execute!(simulation; cache_size_mib = 64)
end
close(db)
```

Key memory controls for long runs:

- `time_series_in_memory = false` with `time_series_directory` backs `PowerSystems.System`
  time series with an HDF5 file on disk instead of RAM.
- `store_systems_in_results = false` in `PSI.build!` skips serializing a copy of `sys` into
  the simulation store.
- `cache_size_mib` in `PSI.execute!` bounds PSI's HDF5 write cache (64 MiB is sufficient
  for single-day chunks).

## Select intervention runs (`intervention = 1`)

During an AEMO intervention, MMSDM tables carry both the pricing run (`INTERVENTION = 0`,
default) and the physical dispatch run (`INTERVENTION = 1`). Pass `intervention = 1` to both
`nem_system` and `read_published_interval` to build and compare against the physical run:

```julia
sys = nem_system(db, NEMDEConfiguration(); date_range = horizon, intervention = 1)
published = read_published_interval(db, steps; intervention = 1)
```

## Override dispatch, fast-start, and solver options

`nem_dispatch_sequence` forwards extra keyword arguments to `PSI.DecisionModel{M}`:

- **Market Price Cap override:** pass `market_price_cap = 17500.0` (`$/MWh`) to override the
  financial-year cap resolved from `MARKET_PRICE_CAP_BY_FINANCIAL_YEAR`. Pass the same value to
  `read_solved_prices`, `read_solved_fcas_prices` or `read_solved_interval` to compute `RRP` with
  the overridden cap.
- **Over-constrained re-run:** pass `ocd_rerun = false` to keep the prices of the first solve in
  an over-constrained interval (see [From the solution to prices](@ref nemde-prices)).
- **Area-balance slacks:** `area_balance_slacks = true` (default) replaces PSI's default
  balance slacks with [`AreaBalanceSlack`](@ref AustralianElectricityMarketsSimulations.AreaBalanceSlack) priced at `150 * MPC`.
- **Single-pass vs. fast-start two-pass:** pass `fast_start = false` to solve one model per
  interval without inflexibility profiles. When two-pass fast-start is active, inspect the
  commitment pass results using [`FAST_START_COMMITMENT_NAME`](@ref):

  ```julia
  sim_results = PSI.SimulationResults(simulation)
  commitment_results = PSI.get_decision_problem_results(sim_results, FAST_START_COMMITMENT_NAME)
  dispatch_results = PSI.get_decision_problem_results(sim_results, "dispatch")
  ```

- **Solver attributes:** [`nemde_optimizer`](@ref) configures HiGHS with the defaults in
  [`NEMDE_HIGHS_OPTIONS`](@ref) (`mip_rel_gap = 1e-9`, `mip_abs_gap = 1e-10`) and accepts
  overrides as keyword arguments:

  ```julia
  optimizer = nemde_optimizer(; output_flag = false, threads = 4, time_limit = 60.0)
  ```
