# [Batch runs and benchmark](@id run-batch)

[Running NEMDE dispatch](@ref run-nemde) runs a few intervals in one Julia session. For
days or months of intervals, the repository ships a batch runner and a report script in the
`benchmarks/` workspace subproject. Both read the local cache and download nothing. They run from the
repository root in the `benchmarks` workspace environment.

## Download the data

`benchmarks/runner/populate_cache.jl` downloads every month that the trading days `--first` to
`--last` need, including the generic constraint definitions back to July 2009. It skips months
already cached and tables AEMO does not publish over the period, then reports any month still missing.
`--dry-run true` only lists the months to download.

```sh
julia --project=benchmarks benchmarks/runner/populate_cache.jl \
    --first 2026-10-01 --last 2026-11-29
```

## The batch runner

`benchmarks/runner/batch_run.jl` runs intervals against the published NEMDE outcome. A supervisor
process schedules trading days and feeds them to one persistent worker process
(`--worker-loop`, restarted only on crash), which builds each day's `System` with
`nem_system`, builds the models with `nem_dispatch_sequence`, and writes comparisons as CSV
files under the run folder. `--output` names the run folder, which must not exist.

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl --help
```

| Mode | Options | What is run |
| --- | --- | --- |
| Whole days | `--first DATE --last DATE --hours H --seed S` | Trading days of the period in a seeded random order, until `--hours` of wall time have elapsed; the day in progress is finished |
| One day | `--day DATE` | The 288 intervals of that trading day, with one model build and in-place updates between intervals |
| One range | `--start DATETIME --intervals N` | `N` consecutive intervals from the interval ending at `--start`, within its trading day |
| Interval list | `--intervals-file PATH` | The intervals of a CSV with the header `interval`, each solved on its own |
| Two-curve sample | `--sample N --sample-days D` | `N` intervals from `D` (default 20) whole trading days of `--first` to `--last`, both drawn across the demand and price load duration curves (seed `--seed`), each solved on its own |

`--workers N` runs `N` worker processes in parallel; keep the default of 1 when the run times are the
result, since parallel workers slow each other down. The statistics report described below is written
to `<output>/simulation_statistics` when the run ends, unless `--report false`.

Two switches change the model:

- `--closed-loop true` starts each interval after the first from the previous solve rather than
  from AEMO's observed state (`NEMClosedLoopDispatchProblem`). It needs consecutive intervals, so
  it is rejected with `--sample` and `--intervals-file`.
- `--fast-start false` solves one model per interval, without the fast-start inflexibility
  profiles. By default each interval runs NEMDE's commitment and dispatch runs when the
  `System` has a fast-start unit; see [Fast-start dispatch](@ref nemde-fast-start).

Each day folder holds the comparisons with the published outcome (`comparison_prices.csv`,
`comparison_dispatch.csv`, `comparison_interconnectors.csv`, `comparison_fcas_prices.csv`), a
`summary.csv` of paired errors, the skipped constraints and constraint violations, solver
statistics and phase timings. The report compares the solved and published regional original
prices (ROP); `summary.csv` also compares the regional reference prices (RRP). `benchmarks/BATCH_RUN.md` lists every option, output file and timing
column.

## The report

`benchmarks/statistics/simulation_statistics.jl` summarises one or more saved runs without solving anything:
runtime breakdowns, error distributions by region, service, interconnector and unit, the
energy price tail and the largest errors.

```sh
julia --project=benchmarks benchmarks/statistics/simulation_statistics.jl \
    RUN [RUN...] [--output FOLDER] [--cache-windows N] [--hive FOLDER]
```

The report goes to `<first run>/simulation_statistics/` unless `--output` is given. With
`--hive`, dispatch errors are also grouped by each unit's region, dispatch type and schedule
type. Closed-loop and open-loop days are never pooled.

## The nempy benchmark

[nempy](https://github.com/UNSW-CEEM/nempy) publishes a benchmark of its own NEMDE replica over
1000 random dispatch intervals of July to December 2024. `benchmarks/data/nempy_2024h2_intervals.csv`
holds the same intervals, so the run can be compared like for like, each interval solved
independently:

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --intervals-file benchmarks/data/nempy_2024h2_intervals.csv \
    --hours 24 --output "$HOME/aem_validation/nempy-2024h2"
julia --project=benchmarks benchmarks/statistics/simulation_statistics.jl \
    "$HOME/aem_validation/nempy-2024h2"
```

The report's `## Energy price tail` section (`price_tail` in `statistics.json`) gives the
signed error `ROP_solved - ROP_published`; `energy_price` under pooled errors reports
absolute-error percentiles alongside `MAE` and `Bias`. nempy's published energy price error
over these intervals, in \$/MWh against the published ROP:

| Mean | Median | p5 | p95 |
| --- | --- | --- | --- |
| 0.13818 | 0.0 | -0.13336 | 0.01353 |

`benchmarks/README.md` describes how the intervals were drawn and the cache the run needs.
