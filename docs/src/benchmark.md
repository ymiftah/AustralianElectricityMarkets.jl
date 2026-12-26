# [Benchmark](@id benchmark)

Selected results from a benchmark run replicating AEMO's NEM dispatch engine (NEMDE)
solved on historical 2025 intervals and compared with the published NEMDE outcomes. The full
report format, and how to produce it, is described in [Batch runs and benchmark](@ref run-batch).

## Setup

| Item | Value |
| --- | --- |
| Sample | 1,000 five-minute intervals from 19 trading days of 2025, drawn across the demand and price load duration curves (two-curve sample, seed `20261026`) |
| Compared | 954 intervals from 18 completed trading days |
| Model | Open-loop `NEMDispatchProblem`, fast-start inflexibility profiles on, each interval solved on its own |
| Solver | HiGHS.jl 1.29.0, one thread, relative MIP gap `1e-9`, absolute MIP gap `1e-10` |
| Hardware | Apple M5, six worker processes in parallel |
| Software | Julia 1.13.4, run in December 2026 |

One sampled day, 2025-10-01 (46 intervals), failed at system construction: the local cache held no
MNSP offers for Basslink on that day. It is excluded from every figure below.

The sample predates two network changes: Basslink's conversion to a regulated interconnector on
1 July 2026, and the `NSW1-SA1` interconnector, in dispatch from 1 October 2026. No published
benchmark covers either yet.

## Accuracy against AEMO

Share of the pooled values within each absolute tolerance of the published NEMDE outcome, in the
metric's unit. Energy prices compare the regional original price (ROP) with the published ROP.

| Metric | Values | Within 0.001 MW | Within 0.01 MW | Within 1 MW | Mean absolute error |
| --- | --- | --- | --- | --- | --- |
| Unit dispatch (MW) | 478,035 | 99.41 % | 99.96 % | 99.99 % | 0.0014 MW |
| Regional energy price (\$/MWh) | 4,770 | 98.74 % | 99.48 % | 99.83 % | 7.12 \$/MWh |
| FCAS price (\$/MWh) | 47,700 | 99.28 % | 99.35 % | 99.86 % | 0.67 \$/MWh |
| Interconnector flow (MW) | 5,724 | 67.71 % | 98.72 % | 99.55 % | 0.15 MW |
| Interconnector losses (MW) | 5,724 | 98.45 % | 99.39 % | 99.88 % | 0.014 MW |

The price errors are concentrated in two over-constrained intervals of 2025-01-15 (14:00 and
14:05), where a generic constraint is violated and AEMO's over-constrained dispatch re-run, which
was not modelled when this sample was run, sets the published price. Without those two intervals:

| Metric | Values | Mean absolute error | Largest error |
| --- | --- | --- | --- |
| Regional energy price | 4,760 | 0.0033 \$/MWh | 2.76 \$/MWh |
| FCAS price | 47,600 | 0.0057 \$/MWh | 6.18 \$/MWh |

## After the NEMDE fidelity changes

The figures above predate the over-constrained re-run and the Basslink and fast-start rules of
[Assumptions and deviations](@ref nemde-deviations). A second sample was solved before and after
those changes: 1,000 intervals from 20 trading days between 1 January and 30 December 2025, with the
same seed. The day range is one day shorter, so the days differ from the sample above. 960
intervals from 19 days are compared; 2025-10-01 fails again, as AEMO's September and October 2025
archives hold no Basslink offers for that trading day.

| Metric | Values | Within 0.01, before | Within 0.01, after | Mean absolute error, before | Mean absolute error, after |
| --- | --- | --- | --- | --- | --- |
| Unit dispatch (MW) | 489,552 | 99.96 % | 99.96 % | 0.0009 MW | 0.0010 MW |
| Regional energy price (\$/MWh) | 4,800 | 99.58 % | 99.79 % | 0.0026 \$/MWh | 0.0002 \$/MWh |
| FCAS price (\$/MWh) | 48,000 | 99.58 % | 99.56 % | 8.46 \$/MWh | 0.0043 \$/MWh |
| Interconnector flow (MW) | 5,760 | 98.11 % | 98.61 % | 0.22 MW | 0.23 MW |
| Interconnector losses (MW) | 5,760 | 99.06 % | 99.13 % | 0.028 MW | 0.030 MW |

After the changes the largest energy price error is 0.31 \$/MWh. The FCAS error before them comes from
one over-constrained interval, 2025-07-08 10:40.

Many of the remaining differences are ties: AEMO's published flows and unit targets, held in the
model, cost the same as its own solution. Loops of parallel interconnectors and FCAS prices at a
kink of the supply curve are the usual cases. `benchmarks/diagnosis/dual_range_probe.jl` tests an
interval for this.

## Energy prices by price band

Regional ROP errors grouped by the published price, over all 954 intervals.

| Published ROP | Values | Share | Mean absolute error | Largest error |
| --- | --- | --- | --- | --- |
| Above 300 \$/MWh | 58 | 1.2 % | 585 \$/MWh | 33,954 \$/MWh |
| 0 to 300 \$/MWh | 3,833 | 80.4 % | 0.0035 \$/MWh | 2.76 \$/MWh |
| Below 0 \$/MWh | 879 | 18.4 % | 0.0024 \$/MWh | 1.17 \$/MWh |

The highest-priced intervals of the sample, by the unweighted mean of the regional ROPs:

| Interval (AEST) | Published (\$/MWh) | Solved (\$/MWh) |
| --- | --- | --- |
| 2025-01-15 14:05 | 27,117.70 | 33,908.50 |
| 2025-01-22 18:35 | 5,245.17 | 5,245.17 |
| 2025-04-07 17:15 | 4,390.47 | 4,390.47 |
| 2025-01-15 14:00 | 4,232.75 | 4,232.75 |
| 2025-04-07 17:30 | 3,875.46 | 3,875.46 |
| 2025-01-22 13:35 | 2,845.02 | 2,845.02 |

## Reproducing

Populate the cache for 2025, then run a two-curve sample and its report from the repository root:

```sh
julia -O1 --project=benchmarks benchmarks/runner/batch_run.jl \
    --sample 1000 --sample-days 20 --first 2025-01-01 --last 2025-12-31 \
    --seed 20261026 --output $HOME/aem_validation/two-curve-1000-2025
```

The batch above split the sampled intervals into six `--intervals-file` shards, one per worker
process, and pooled them with `benchmarks/statistics/simulation_statistics.jl`.
