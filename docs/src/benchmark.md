# [Benchmark](@id benchmark)

Accuracy of the replica of AEMO's NEM dispatch engine (NEMDE), solved on 2025 dispatch intervals
and compared with the published NEMDE outcomes. The full report format, and how to produce it, is
described in [Batch runs and benchmark](@ref run-batch).

## Setup

| Item | Value |
| --- | --- |
| Sample | 1,000 five-minute intervals from 20 trading days between 1 January and 30 December 2025, drawn across the demand and price load duration curves (two-curve sample, seed `20261026`) |
| Compared | 960 intervals from 19 trading days |
| Model | Open-loop `NEMDispatchProblem`, fast-start inflexibility profiles and over-constrained re-run on, each interval solved on its own |
| Solver | HiGHS, one thread, relative MIP gap `1e-9`, absolute MIP gap `1e-10` |

One sampled day, 2025-10-01 (40 intervals), is excluded: AEMO's archives hold no Basslink offers for
that trading day.

The sample covers 2025 only. It does not include Basslink as a regulated interconnector (from
1 July 2026) or the `NSW1-SA1` interconnector (in dispatch from 1 October 2026).

## Accuracy against AEMO

Share of the pooled values within 0.01 of the published NEMDE outcome, and mean absolute error, in
the metric's unit. Prices compare the regional original price (ROP) with the published ROP.

| Metric | Values | Within 0.01 | Mean absolute error |
| --- | --- | --- | --- |
| Unit dispatch (MW) | 489,552 | 99.96 % | 0.0010 MW |
| Regional energy price (\$/MWh) | 4,800 | 99.79 % | 0.0002 \$/MWh |
| FCAS price (\$/MWh) | 48,000 | 99.56 % | 0.0043 \$/MWh |
| Interconnector flow (MW) | 5,760 | 98.61 % | 0.23 MW |
| Interconnector losses (MW) | 5,760 | 99.13 % | 0.030 MW |

The largest energy price error is 0.31 \$/MWh.

Many of the differences are ties: AEMO's published flows and unit targets, held in the model, cost
the same as its own solution. Loops of parallel interconnectors and FCAS prices at a kink of the
supply curve are the usual cases. `benchmarks/diagnosis/dual_range_probe.jl` tests an interval for
this. [Assumptions and deviations](@ref nemde-deviations) lists the known differences between the
model and NEMDE.

## Reproducing

Populate the cache for 2025, then run the sample and its report from the repository root:

```sh
julia --project=benchmarks benchmarks/runner/populate_cache.jl \
    --first 2025-01-01 --last 2025-12-30
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --sample 1000 --sample-days 20 --first 2025-01-01 --last 2025-12-30 \
    --seed 20261026 --workers 6 --hours 24 --output $HOME/aem_validation/two-curve-1000-2025
```

`simulation_statistics/match_rates.csv` in the output folder holds the shares and mean absolute
errors of the table above. Set `--workers` to at most the number of performance cores.
