# Benchmarks and NEMDE validation

This workspace subproject (`--project=benchmarks`) holds the NEMDE validation and benchmark
runners, interval lists, diagnosis tools, and accuracy gate. Detailed options
and output schemas for `runner/batch_run.jl` and `statistics/simulation_statistics.jl` are in
[`BATCH_RUN.md`](BATCH_RUN.md).

## Layout

| Folder | Contents |
| --- | --- |
| `runner/` | Cache download (`populate_cache.jl`) and batch runner (`batch_run.jl`, `batch_run_support.jl`, `batch_run_worker.jl`, `ldc_sample.jl`) |
| `nempy/` | End-to-end nempy-style benchmark (`nempy_benchmark.jl`) and accuracy gate (`check_thresholds.jl`) |
| `statistics/` | Run summariser (`simulation_statistics.jl`) and accuracy, timing, I/O, and report helpers |
| `diagnosis/` | Discrepancy diagnosis scripts (`binding_constraints.jl`, `fcas_units.jl`, `dual_range_probe.jl`) |
| `common/` | Shared stdlib utilities (`stdlib.jl`) |
| `data/` | Reference interval lists (`nempy_2024h2_intervals.csv`) |
| `test/` | Regression test suite (`runtests.jl`) |

## Benchmark after 1 October 2026

These commands benchmark the network with a regulated Basslink and the `NSW1-SA1` interconnector.
Run them from the repository root. The last trading day is 29 November 2026, because the trading day of
30 November ends in December, which AEMO had not published when this was written.

1. Install the environment, then download the data. `--dry-run true` lists the months without downloading.
   Months already cached are skipped, so the same command resumes an interrupted download.

   ```sh
   julia --project=benchmarks -e 'using Pkg; Pkg.instantiate()'
   julia --project=benchmarks benchmarks/runner/populate_cache.jl \
       --first 2026-10-01 --last 2026-11-29
   ```

   An empty cache needs about 2 GB of downloads: 1.8 GB for October and November 2026, and the rest for
   generic constraint definitions, which go back to July 2009. Each file is unpacked in the system temporary
   folder before it is converted. The largest, `BIDPEROFFER_D`, takes about 4.5 GB there.

   The log shows `No data available (not published by AEMO)` for some constraint definition months. This is
   expected: AEMO publishes no file for a month in which a definition table did not change. The last line of
   the output says whether the cache is complete.

2. Solve one whole trading day, to check the inputs and time the run.

   ```sh
   julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
       --day 2026-11-27 --output "$HOME/aem_validation/day-2026-11-27"
   ```

   Check `failures.csv` in the run folder, then `simulation_statistics/report.md`.

3. Solve the same design of sample as the published 2025 benchmark: 1,000 intervals from 20 trading days.

   ```sh
   julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
       --sample 1000 --sample-days 20 --first 2026-10-01 --last 2026-11-29 \
       --seed 20261026 --workers 6 --hours 24 \
       --output "$HOME/aem_validation/two-curve-1000-2026-10-to-11"
   ```

   Set `--workers` to at most the number of performance cores.

## Interval benchmark against nempy

`data/nempy_2024h2_intervals.csv` holds the 1000 dispatch intervals of nempy's benchmark
(`get_test_intervals(number=1000)` in
[UNSW-CEEM/nempy `benchmarking`](https://github.com/UNSW-CEEM/nempy/tree/master/benchmarking)):
`random.seed(1)`, then `random.sample(range(1, n), 1000)` over the five-minute grid from
2024-07-01 00:00 to 2025-01-01 00:00. Running the same intervals, each solved independently,
allows a like-for-like comparison of the energy price error against NEMDE.

The timestamps are interval-ending `SETTLEMENTDATE` values in AEST (UTC+10), sorted, with the
header `interval`. An interval ending 00:05 through 04:00 belongs to the previous trading day.

## One-command run

`benchmarks/nempy/nempy_benchmark.jl` runs a benchmark of the same design on a calendar year (`--year`, default 2025):
optional cache population, `--number` (default 1000) intervals drawn along that year's system-demand load duration
curve, each solved independently in `--workers` parallel shards, and the statistics report. It does not read
`data/nempy_2024h2_intervals.csv`, so its `nempy_comparison.md` sets its errors beside nempy's published 2024 H2
figures without the two covering the same intervals; use the [Run](#run) command below for nempy's own intervals.
It writes analysis-ready files to `<output>/analysis/`: `price_errors.csv`, `interval_runtimes.csv`,
`fcas_errors.csv`, `dispatch_errors.csv`, `interconnector_errors.csv`, `nempy_comparison.md` and `manifest.toml`.
The per-day folders keep all raw files.

```sh
julia -O1 --project=benchmarks benchmarks/nempy/nempy_benchmark.jl \
    --populate true --hours 24 --output "$HOME/aem_validation/ldc-2025"
```

## Populate the cache

The run reads the local cache and downloads nothing, so populate July to December 2024 first.
The tables are those of `table_requirements(NEMDEConfiguration())`. `DISPATCH_FCAS_REQ` covers the
months before 2025-06, and `DISPATCH_FCAS_REQ_CONSTRAINT` only applies from 2025-06, so skip it here.

```julia
using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using Dates

db = aem_connect()
tables = filter(!=(:DISPATCH_FCAS_REQ_CONSTRAINT), table_requirements(NEMDEConfiguration()))
for table in tables
    populate(db, table, Date(2024, 6, 30), Date(2024, 12, 31))
end
```

The range starts on 2024-06-30 because the first intervals of 2024-07-01 (00:05 to 04:00) belong to
that trading day. `populate` is idempotent and skips months already cached.

## Run

From the repository root, using the `benchmarks` workspace environment. Each trading day is one worker
that builds one system and solves its selected intervals one by one, so `--hours` bounds the run
(days run in a seeded random order). The run folder must not exist.

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --intervals-file benchmarks/data/nempy_2024h2_intervals.csv \
    --hours 24 --output "$HOME/aem_validation/nempy-2024h2"
```

Then report it:

```sh
julia --project=benchmarks benchmarks/statistics/simulation_statistics.jl \
    "$HOME/aem_validation/nempy-2024h2"
```

The energy price error is the signed `ROP_solved - ROP_published` of `comparison_prices.csv`,
summarised under `energy_price` in the report.

## Accuracy gate

`nempy/check_thresholds.jl` reads the `analysis/` folder of a run and fails when the share of energy
prices, dispatch targets, FCAS prices or interconnector flows that match AEMO's published outcome
falls below its floor. The floors sit just below the 1000-interval 2025 run, so a full benchmark run
doubles as a regression check:

```sh
julia --project=benchmarks benchmarks/nempy/check_thresholds.jl <output>/analysis
```

## Regression tests

```sh
julia --project=benchmarks benchmarks/test/runtests.jl
```

## nempy's published result

Energy price error against the published `ROP` over these 1000 intervals, from nempy's
`benchmarking/bidirectional_units.py`:

| Mean | Median | p5 | p95 |
| --- | --- | --- | --- |
| 0.13818 | 0.0 | -0.13336 | 0.01353 |

AEMSim's solved price is compared with the unadjusted `ROP`, as nempy's is.
