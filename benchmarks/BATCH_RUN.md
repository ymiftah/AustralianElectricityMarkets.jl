# Historical NEM dispatch runs

These scripts build systems from the local NEMWEB cache, solve five-minute dispatch
replicas, and compare them with AEMO's published NEMDE outcomes. Run commands from
the repository root, using the `benchmarks` workspace environment:

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl --help
```

## Detailed statistics from saved runs

`benchmarks/runner/batch_run.jl` writes this report to `<run>/simulation_statistics/` when the run ends, and prints
its three headline tables (`--report false` skips it). `benchmarks/statistics/simulation_statistics.jl` reports saved
outputs without running another simulation, for instance to pool several runs:

```sh
julia --project=benchmarks benchmarks/statistics/simulation_statistics.jl \
    $HOME/aem_validation/overnight_10h_20261027T120955Z \
    $HOME/aem_validation/overnight_10h_parallel_20261027T131045Z \
    --hive "$HOME/.nemdb_cache"
```

`--hive` is optional: with it, the dispatch errors are also grouped by each unit's region, dispatch type
and schedule type, read from the cache's `DUDETAILSUMMARY` as of each trading day.

The default report folder is `<first run>/simulation_statistics/`. Set
`--output /path/to/report` to choose another folder. Re-running the command
refreshes only the generated report files. Source logs and comparisons are read
without alteration; running jobs, dependency settings and solver settings are
not changed. Active runs are supported: incomplete trailing CSV records are
ignored with warnings, and failed/in-progress timing prefixes remain visible.

The report includes:

| File | Contents |
| --- | --- |
| `report.md` | Runtime breakdown, timing percentiles, NEMDE errors, energy price tail, error distributions by category, regional prices, unit outliers and failures |
| `statistics.json` | Full report, provenance, status, warnings and coverage |
| `runtime.csv` | Per-day totals, updates, MIP, pricing, auxiliary work, writes, state and residual time |
| `timing_percentiles.csv` | Call counts, totals, min/mean, p5/p25/p50/p75/p90/p95/p99/max by phase and update cohort |
| `match_rates.csv` | Share of the pooled values of each metric within 0.001, 0.01 and 1 of the published NEMDE outcome, with the MAE and maximum error |
| `time_breakdown.csv` | Where the wall time of the completed days went: `phase` rows partition the day wall time, `within execute` rows partition the execute phase, and `overlapping` rows (compilation, garbage collection) are already inside the phases |
| `memory.csv` | Per worker process: peak resident set size, the largest end-of-day resident set size and live GC memory, and the run's allocation per interval, in MiB |
| `errors.csv` | Per-day absolute-error percentiles, signed bias, MAE, RMSE, missing rows and duplicates |
| `category_errors.csv` | Pooled error distributions by category: FCAS by service, region and direction; energy prices by region and four-hour block; flows and losses by interconnector; dispatch by unit region, dispatch type and schedule type (with `--hive`) |
| `entity_errors.csv` | The same distributions by DUID, region, FCAS region/service and interconnector, with paired-interval coverage |
| `worst_errors.csv` | Largest comparison errors and their interval/entity/published/solved values |
| `over_constrained_intervals.csv` | Price-triggered intervals with a generic-constraint violation, excluded from the pooled errors in `report.md` and `statistics.json` |
| `price_duration.csv` | Interval prices of the pooled days ranked by published price, highest first: `position`, `interval`, `published`, `solved` |
| `slowest_intervals.csv` | Slowest update, MIP, pricing and write calls per day |
| `native_timers.csv` | Native timer snapshots with their hierarchy and call counts; nested totals overlap |
| `phase_boundaries.csv` | Loading, build, execution, comparison and export boundaries with observed phase spans |

The energy price tail section of `report.md` (and `price_tail` in `statistics.json`) covers the pooled
days. It gives the signed ROP error (solved minus published: mean, median, p5, p95), the same summary for the
interval price, and the error distribution and count of the regional ROP rows by published price band (above
\$300/MWh, \$0 to \$300/MWh, below \$0/MWh). Regional demand is not in the comparison files, so the interval
price is the unweighted mean of the regional ROPs paired in the interval, not a demand-weighted price.

Energy comparisons use **ROP against ROP**, not RRP. Percentiles use linear
interpolation; unqualified error percentiles describe absolute errors. Signed
bias and signed p5/p95 are included. Missing values are never replaced with zero.
Every duplicated comparison key is excluded, rather than choosing an arbitrary
copy. Regional/FCAS expected groups stay visible even when no values are paired.
Dispatch/interconnector inventories are inferred from exported rows.

Accuracy reports use completed days only. Pooled errors retain the first
completed attempt of each trading day in argument order, exclude overlaps and
exclude attempts with different recorded provenance. Each day's own results
remain available. Different seeds do not guarantee disjoint trading days.
Independent numerical-feasibility audit coverage is not established by this
script, even when the source solver reports `OPTIMAL`.

Timing distinguishes the solve wrapper from its nested MIP/pricing/auxiliary
timers. Compilation and GC are already included in measured wall times, and
cover instrumented calls only. Allocation totals describe allocation traffic,
not retained memory. Unattributed execution includes state work when native
state timings are unavailable. Ambiguous cumulative native snapshots are not
summed. Observed phase spans include framework overhead and overlap internal
timers. Summed parallel worker time is not elapsed host wall time.

The default `--cache-windows 24` only labels likely refill boundaries. Set it to
the input-cache window count used by the source run; it does not change a run's
cache. The labels identify a timing pattern, not a measured attribution to IO.

Its regression tests run in the `benchmarks` test suite:

```sh
julia --project=benchmarks benchmarks/test/runtests.jl
```

## Overnight: random trading days for ten hours

The default command shuffles all 181 trading days from **2026-01-01 through
2026-06-30**, without replacement, and starts days until ten hours have elapsed.
It finishes the day already in progress, including exports and comparison, even
if that takes the run past ten hours. It stops earlier if every day is attempted.
The budget includes the worker's one-time startup, package loading and compilation, system and model
construction, execution, comparisons and exports. It is checked between days;
there is no solver time limit.

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --output "$HOME/aem_validation/overnight-2026-01-to-06"
```

The examples use `-O1` for Julia code optimisation. Each supervisor starts one
persistent Julia worker process that runs all of its trading days in sequence, so
package loading and first-use compilation happen once per worker. The worker is
restarted only if it dies, and the day it was running is recorded as failed. The supervisor checks one
monotonic admission deadline and never kills the final admitted day at that deadline.

`--output` is required and names the new run folder, which must not already exist. The script prints
it on launch.

For an unattended run that survives closing the terminal:

```sh
mkdir -p benchmarks/results
nohup julia -O1 --project=benchmarks \
    benchmarks/runner/batch_run.jl --output "$HOME/aem_validation/overnight" \
    > benchmarks/results/overnight-launch.log 2>&1 < /dev/null &
echo $! > benchmarks/results/overnight.pid
tail -f benchmarks/results/overnight-launch.log
```

The launch log shows the output folder and each phase change of the worker, with elapsed time. The
supervisor writes the worker's detailed output to `<run folder>/run.log`.
The machine must remain awake and the output drive mounted during the run.

An explicit configuration equivalent to the defaults:

```sh
julia -O1 --project=benchmarks \
    benchmarks/runner/batch_run.jl \
    --first 2026-01-01 --last 2026-06-30 --hours 10 --seed 20261026 \
    --hive "$HOME/.nemdb_cache" \
    --output $HOME/aem_validation/overnight-2026-01-to-06 \
    --solver-threads 1 --cache-size-mib 64
```

`--time-series-in-memory` holds the time series in memory (default `true`). `false` writes them to an
HDF5 file in the day folder, which lowers peak memory but reopens the file on every series read and makes
each interval's model build and parameter updates several times slower.

Every mode builds its decision models with `nem_dispatch_sequence`. When the system has a unit whose energy
offer carries a fast-start profile, each interval runs NEMDE's two dispatch runs: the commitment run
(`fast_start_commitment`) and then the dispatch run (`dispatch`), which holds the fast-start units to their
inflexibility profile. The outputs, comparisons and violations are the dispatch run's. `--fast-start false` solves
the single model instead, without inflexibility profiles; each day's `provenance.toml` records `fast_start`.

`--closed-loop true` runs each interval after the first from the previous interval's solved output instead
of AEMO's observed state, fast-start modes included (`NEMClosedLoopDispatchProblem`). It is a counterfactual run: its gap to NEMDE grows with
the gap between the solved and metered trajectories. Each day's `provenance.toml` records `closed_loop`, and the
statistics report never pools closed-loop with open-loop days.

`--start` and `--intervals` run one range of consecutive intervals instead of whole trading days.
`--start` is an interval-ending time on a five-minute boundary, and the range must end within the
trading day of `--start`. Both options must be given together, and they replace `--first`, `--last`
and `--seed` for scheduling. This runs 10 intervals from 2026-06-04T04:05:00:

```sh
julia -O1 --project=benchmarks \
    benchmarks/runner/batch_run.jl \
    --start 2026-06-04T04:05:00 --intervals 10 \
    --output $HOME/aem_validation/range-2026-06-04-10
```

### One whole trading day

`--day DATE` runs the 288 intervals of one trading day, from 04:05 on that date. It is the whole-day run of a
one-day period: one system and one model build, with each interval's inputs updated in place, which is how the
package's own run interface is used. `--closed-loop true` applies to it.

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --day 2025-04-15 --output "$HOME/aem_validation/day-2025-04-15"
```

### Selected intervals (benchmark mode)

`--intervals-file PATH` runs the intervals of a CSV (header `interval`, one interval-ending ISO timestamp
per row, on the five-minute grid) instead of whole days. `--sample N` draws `N` intervals from `--sample-days`
(default 20) whole trading days of `--first` through `--last`. The days are drawn by max-min selection over the
percentile ranks of their mean demand and mean price, so they spread across both load duration curves; the
intervals are then drawn the same way over the intervals of those days. The draws are seeded by `--seed`, and the
day and interval tables are written as `ldc_days.csv` and `ldc_intervals.csv` in the run folder. The options, and
`--start`, are alternatives, and `--closed-loop true` is rejected because it needs consecutive intervals.
`--hours` still applies between days; days run in a seeded random order, so a truncated run is itself a
random subset.

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --sample 1000 --first 2026-01-01 --last 2026-06-30 --seed 1 --hours 14 \
    --output "$HOME/aem_validation/sample-1000"
```

The selected intervals are grouped by trading day, and the days run in the supervisor's persistent worker. Each trading day
builds one system over its selected intervals, and each selected interval is a one-step open-loop simulation of
`nem_dispatch_sequence`, built from AEMO's observed state: NEMDE's commitment and dispatch runs when the
system has a fast-start unit, one model otherwise. This is the same independent solve as the nempy
benchmark, and a gap in the published inputs between two selected intervals (for example the missing
`BIDPEROFFER_D` rows at 13:30 to 13:45 on 2024-11-19) cannot fail them. The system covers the day's span, so
it reads the inputs between the selected intervals too.
The day folders hold the same CSVs as a whole-day run, restricted to the selected intervals. `chunks.csv`
has one row for the day, and `interval_runtimes.csv` has one row per interval:

| Column | Measurement |
| --- | --- |
| `interval` | Interval-ending timestamp |
| `system_build_s`, `compare_s` | The interval's equal share of the day's system build and comparison, in seconds |
| `simulation_build_s` | Build of both models and of the one-step simulation |
| `execute_s` | `PSI.execute!`: parameter updates, both solves, the dual calculation and the result write |
| `results_s` | Reading the solved interval, constraint violations and solver statistics back from the store |
| `total_s` | Sum of the five phases above |
| `commitment_solve_s`, `dispatch_solve_s` | PSI's measured solve time of the fast-start commitment run (0 without one) and of the dispatch run |
| `dual_calculation_s`, `parameter_update_s` | Dual calculation and parameter updates of the dispatch run |
| `allocated_mib`, `gc_s`, `compile_s` | Allocation, garbage-collection time and compilation time of the build, execute and result-read steps |
| `rss_mib`, `peak_rss_mib` | Resident set size after the interval and the process high-water mark, in MiB |

The solve, dual, update, GC and compilation columns are inside the phases, so do not add them to `total_s`.
Each interval's simulation folder is removed once read, so there are no native PSI simulation folders.
`chunk_1/interval_timings.csv` holds the schema 2 rows of every interval, and `timers_build_chunk_1.toml` and
`timers_execute_chunk_1.toml` hold PSI's timer trees summed over the day's intervals. `provenance.toml`
records the sampling settings under `interval_sampling`. `benchmarks/statistics/simulation_statistics.jl` reads the run
unchanged. `benchmarks/data/nempy_2024h2_intervals.csv` has the interval list of nempy's 2024 H2 benchmark.

### Parallel workers

`--workers N` runs `N` persistent worker processes, each taking the next scheduled day when it is free. The
default is 1, which is the setting to use when the run times are the result: workers share memory bandwidth and,
past the number of performance cores, cores, so every interval takes longer. The supervisor warns when `N`
exceeds the performance cores. With several workers the supervisor prints each finished day, `status.toml`
holds the phase of whichever worker wrote last, and `phases.csv` rows carry the worker `pid`.

The seed fixes the shuffled order for the same Julia version. Change `--seed` for
a different order. Failed days are recorded and skipped, with no automatic retry.
If no day completes, the command exits with an error. A run with some failures
retains its successful days and records both counts in `outcome.toml`.

### Solver and system defaults

The workspace runs on the registered PowerSimulations 0.38 and PowerSystems 5.12 releases. It
temporarily pins an unreleased upstream commit of InfrastructureSystems
([`787856a`](https://github.com/Sienna-Platform/InfrastructureSystems.jl/commit/787856aff5c3af5350e175a35530deb0b11f3785),
which limits the forecast cache's initial sizing read to one forecast window) and one of HDF5.
After updating the checkout, compare `Pkg.status` with these revisions. A root
`Pkg.resolve()` applies root source pins only; for a stale subproject pin, run
`Pkg.add(url = ..., rev = ...)` with that project active. Existing frozen run
launches retain their own dependency versions.

- HiGHS with `mip_rel_gap = 1e-9` and `mip_abs_gap = 1e-10`.
- One solver thread, the default `template_nemde()` template, and `intervention = 0` (pricing run).
- A new system and model per trading day, with interval parameters updated in
  place within the day. The existing workflow also splits at 00:05 on July 1.
- Historical metered `INITIALMW` at each interval, rather than the previous
  replica's dispatch target.
- File-backed system time series and a 64 MiB PSI results write cache, limiting
  memory retained for time series and buffered results. The worker process is
  reused for every day of the run; PSI timers are reset between days, so a sampled
  day's first timer file does not hold the previous day's last build.

Each selected trading day contains **288 interval-ending timestamps**, from
04:05 AEST on that date through 04:00 AEST the following date. Market timestamps
use fixed AEST (UTC+10), including during daylight saving in Melbourne.
The June 30 trading day therefore includes July 1 intervals, and both of its
financial-year chunks finish before the next budget check.

### Required cached inputs

The scripts read existing local parquet data and do not download missing inputs.
`benchmarks/runner/populate_cache.jl --first DATE --last DATE` downloads the months a period needs.
The cache must contain all tables used by `NEMDEConfiguration`, including
`DISPATCHINTERCONNECTORRES`, plus the published dispatch and price tables used by
`read_published_interval`. The three MNSP offer tables (`MNSP_DAYOFFER`, `MNSP_BIDOFFERPERIOD`
and `DISPATCH_MNSPBIDTRK`) are needed only while a market interconnector is in service. The
half-open input range ends ten minutes after the final solved interval, so its five-minute input
grid includes the following interval. To include June 30, retain July 1 inputs through 04:05
AEST, as well as the applicable July 1 static definitions, bids and penalty settings.
Historical/as-of tables may require earlier effective records. The generic constraint
definitions need every month from July 2009.

The selected day order is saved before any model is built. A missing partition,
incomplete interval coverage, failed pre-flight check or solve failure appears
in `failures.csv` and the day's `error.txt`, with partial PSI files retained.
Check these files in the morning even if the command exits successfully.

## Outputs and monitoring

Set `run` to the folder printed at launch:

```sh
run=$HOME/aem_validation/20261026T100000Z_12345
tail -f "$run/run.log"
```

In another terminal:

```sh
watch -n 10 "cat '$run/status.toml'; tail -n 3 '$run/phases.csv'; tail -n 3 '$run/days.csv'"
```

Some files appear only after the first day finishes. CSVs and status files are
flushed as they are written; successfully exported days survive later failures.

| File | Contents |
| --- | --- |
| `run.toml` | Options, Julia version, Git revision, start time, solver gaps and `low_power_mode`: whether macOS Low Power Mode was on at launch, which about doubles run times and is the macOS default on battery (the supervisor warns) |
| `scheduled_days.csv` | Full shuffled order, with each day's first and last interval and its interval count |
| `selected_intervals.csv` | With `--sample` or `--intervals-file`: the selected intervals, header `interval` |
| `status.toml` | Current trading day and phase; completion/failure counts at the end |
| `phases.csv` | UTC time, elapsed seconds and worker `pid` at system build, model build, execution, comparison and export boundaries |
| `days.csv` | One row per successfully exported day, with interval count and timing totals |
| `failures.csv` | One row per failed day, elapsed time and exception; created only on failure |
| `outcome.toml` | Final completed/failed counts, elapsed time and stopping reason |
| `worker_memory.csv` | One row per day a worker finished: `trading_day`, worker `pid`, live GC memory and resident set size after a full collection, and `peak_rss_mib`, the high-water mark of the process, in MiB (`rss_mib` is `NaN` where `ps` is unavailable) |
| `workers.csv` | One row per worker process: `pid`, start time and `package_load_s`, the time to load the market and optimisation packages |
| `simulation_statistics/` | The statistics report, written when the run ends unless `--report false` |
| `run.log` | Detailed worker and PSI output |
| `YYYY-MM-DD/` | Day's comparison CSVs, timings, violations and native PSI result stores |

Timing columns in `days.csv`:

| Column | Measurement in seconds |
| --- | --- |
| `system_build_s` | System construction |
| `model_build_s` | Simulation/model construction, pre-flight checks and `PSI.build!` |
| `execute_s` | Complete execution loop, including updates, solves, dual calculation and result writes |
| `results_s` | Sampled days: reading each interval's results back from its store. `NaN` on a whole-day run, where `compare_s` holds it |
| `solver_s` | Sum of solver-reported solve times (`NaN` with HiGHS) |
| `timed_solve_s` | Sum of PSI's measured solve times of the dispatch run |
| `commitment_solve_s` | Sum of PSI's measured solve times of the fast-start commitment run (0 without one) |
| `dual_calculation_s` | Sum of PSI's dual-calculation times |
| `parameter_update_s`, `compile_s`, `gc_s` | Sampled days: parameter updates, compilation and garbage collection, summed over the intervals |
| `allocated_mib`, `peak_rss_mib` | Sampled days: allocation summed over the intervals. Both modes: the worker's peak resident set size when the day ended |
| `compare_s` | Result extraction and reading/joining published outcomes |
| `elapsed_s` | Whole day, including CSV exports |

The sampled-day columns are `NaN` on a whole-day run.

First-use compilation is included in the phase where it happens. A worker starts
inside the first day it serves (the first day of a run, or the day after a restart), so that
day's elapsed time includes the worker's startup and its package load, recorded in `workers.csv`.
Supervisor setup and between-day overhead explain the remainder in overall run wall time. The fields describe overlapping measurements: do not add
`execute_s`, `solver_s`, `timed_solve_s` and `dual_calculation_s` together.
Daily timing totals become available when a day finishes. While it is running,
use `status.toml`, `phases.csv` and the native PSI logs.

Each day folder contains:

- `chunks.csv`: chunk boundaries, output folders and build/execute/compare times.
- `solver_stats.csv`: per-interval objective, solver solve time, measured solve
  time of the dispatch run (`timed_solve_time`) and of the fast-start commitment run
  (`commitment_solve_time`), dual-calculation time and termination status.
- `comparison_prices.csv`: solved and published `ROP` and `RRP`.
- `comparison_dispatch.csv`: solved and published `TOTALCLEARED` by DUID.
- `comparison_interconnectors.csv`: solved and published `MWFLOW` and `MWLOSSES`.
- `comparison_fcas_prices.csv`: solved and published FCAS `ROP` and `RRP` by region/service.
- `summary.csv`: paired-row MAE, RMSE, maximum absolute error and signed bias for
  energy prices, dispatch MW, interconnector flows/losses and FCAS prices, with
  missing and non-finite row counts reported separately.
- `skipped_constraints.csv`, `constraint_violations.csv`, `ramp_violations.csv`.
- `chunk_1/` (and `chunk_2/` at the financial-year boundary): native PSI simulation
  folders, logs, `simulation_store.h5` and file-backed system time series.

Prices are in $/MWh and power quantities are in MW. Compare solved prices with
published **ROP**, the unadjusted dispatch price. The solved `RRP` applies the price cap and floor,
the administered price periods flagged in `DISPATCHPRICE` and inter-regional price scaling. CSV comparison tables retain published rows without a
solved counterpart as empty cells. Missing rows do not count as zero error.
The summary covers the published keys retained by the existing run workflow;
it is a diagnostic, not a claim that the replica exactly matches NEMDE.

## Consecutive days or selected intervals

For consecutive intervals, use the AEMSim run API directly. This example runs
one trading day in the chunks of `dispatch_chunks`, keeps the native PSI stores under
`folder`, and compares each chunk with the published outcome in memory:

```julia
using AustralianElectricityMarkets, AustralianElectricityMarketsSimulations
using Dates
import PowerSimulations as PSI

db = aem_connect(HiveConfiguration(hive_location = joinpath(homedir(), ".nemdb_cache")))
optimizer = nemde_optimizer(; threads = 1, output_flag = false)
template = template_nemde()
folder = "$HOME/aem_validation/consecutive-days"

for (k, steps) in enumerate(dispatch_chunks(trading_day_steps(Date(2026, 1, 1))))
    chunk_folder = joinpath(folder, "chunk_$k")
    horizon = first(steps):DISPATCH_INTERVAL:(last(steps) + DISPATCH_INTERVAL)
    sys = nem_system(
        db, NEMDEConfiguration(); date_range = horizon, time_series_in_memory = false,
        time_series_directory = joinpath(chunk_folder, "time_series"),
    )
    model = PSI.DecisionModel(
        NEMDispatchProblem, template, sys; optimizer, initial_time = first(steps), name = "dispatch",
    )
    skipped = template_skipped_constraints(sys, template)
    models = PSI.SimulationModels(; decision_models = [model])
    sequence = PSI.SimulationSequence(; models, ini_cond_chronology = PSI.InterProblemChronology())
    simulation = PSI.Simulation(;
        name = "problem_workflow", steps = length(steps), models, sequence,
        simulation_folder = chunk_folder, initial_time = first(steps),
    )
    PSI.build!(simulation; store_systems_in_results = false) == PSI.SimulationBuildStatus.BUILT || error("build failed")
    PSI.execute!(simulation; cache_size_mib = 64) == PSI.RunStatus.SUCCESSFULLY_FINALIZED || error("execution failed")
    results = PSI.get_decision_problem_results(PSI.SimulationResults(simulation), "dispatch")
    comparison = compare_intervals(read_published_interval(db, steps), read_solved_interval(results, sys))
    comparison_summary(comparison)
    read_constraint_violations(results, sys)
    PSI.read_optimizer_stats(results)
end
```

The overnight runner in `benchmarks/runner/batch_run.jl` runs this same sequence per trading
day, writes the tables as CSVs and records the phase timings. A loop like this has
no ten-hour budget.

The solved interconnector losses of a saved run can be checked against the loss curve
at each solved flow with `read_interconnector_loss_gaps(results, sys)`.

## HDF5 dependency

The environment requires HDF5 0.17.5 or later (`HDF5 = "0.17.5"` in `[compat]`), which
contains the datatype-handle cleanup needed to prevent construction overhead growing across
repeated builds. Instantiate the checked-out project before launching; the worker snapshots
its resolved manifest and package sources.

## Validation and detailed timing

`nem_system` validates its inputs as the last step of each chunk's system build, over the
padded five-minute range including the interval after the trading day used by forecast
preparation. It checks the typed records of every dispatch device, the constraint build
report (missing intervals, defaulted weights, skipped constraints and dropped terms) and
both MNSP directional links. Model-level input checks still run. No data is downloaded and
failed days are retained without retrying. Keep the checkout unchanged during a batch
so code cannot change while a worker loads it.

`phases.csv` separates system/preprocessing, model build, execution, comparison and export.
Each worker's `runner_source/` and `package_source/` snapshots, under
`worker_<pid>/`, identify the scripts, package sources, actual worker revision and
dirty checkout state. Each day's `provenance.toml` records the worker's PID, start
time and snapshot paths, so all days of one worker share them.

Per-model `interval_timings.csv` is derived after `execute!` from PSI's native
records, without wrapping any PSI method. Each executed step writes two rows, a
`parameter_update` row and a `solve_and_write` row. The step's `ProblemExecutionEvent`
start opens the `parameter_update` span, which ends at the last `ParameterUpdateEvent`
logged for that step's simulation time (zero when the step logs none, as for the first
step of a chunk). The `solve_and_write` span runs from there to the step's
`ProblemExecutionEvent` done, so it also holds the objective rebuild that follows the
parameter updates, initial-condition updates and the simulation state update. Solver fields come from
`PSI.read_optimizer_stats`. Schema version 2 is in the `schema_version` column.

Schema 2 changes the meaning of these fields:

- `phase`: `solve_impl` and `result_write` are replaced by `solve_and_write`, which
  covers the solve, pricing, auxiliary calculation and result write.
- `wall_s`: the `parameter_update` wall now starts at the step's execution start,
  so it includes any time before the first logged update.
- `allocated_bytes`, `gc_s`: on `solve_and_write` rows these are the allocation and GC
  time of the optimizer call itself (`solve_bytes_alloc`, `sec_in_gc`), not of the
  whole phase.
- `timed_solve_s`, `pricing_s`, `auxiliary_s`: on `solve_and_write` rows, the optimizer's
  own timers for the solve, dual and auxiliary calculations, unchanged in meaning.
- `execution_count`: the zero-based step index within the chunk, as before.
- `timestamp_utc`: the end of the phase, converted from the recorder's local clock with
  the offset at write time rounded to 15 minutes; a run spanning a daylight-saving change
  is off by an hour on one side of it.

Unavailable in schema 2 and written as `NaN`: `compilation_s` on every row, and
`allocated_bytes`, `gc_s` and the solver fields on `parameter_update` rows. Native
`timers_build_chunk_*.toml` and `timers_execute_chunk_*.toml` retain the nested PSI
timing tree. MIP, pricing and auxiliary solve times are nested in the solve span; do
not sum both. The state update is inside `solve_and_write`, so do not subtract the
execution timers' state update from it. The statistics report refuses to pool schema 1
and schema 2 runs. Add the unmeasured residual
to reconcile phase totals with overall wall time; compilation/GC measurements are not
whole-run coverage.

## Dual price range probe

`benchmarks/diagnosis/dual_range_probe.jl <targets.csv> <out.csv> [hive_location]` brackets the optimal prices of benchmark intervals whose solved price differs from AEMO's, within ±h MW of the operating point; the `targets.csv` columns are `interval,market,region,published,solved`.
