# Roadmap

Planned, in-progress, and completed milestones for modelling the Australian National
Electricity Market from public AEMO market data, ISP inputs, and open grid data.

## Near-term and in progress

- Ingest 2026 ISP / IASR assumptions and build forward-looking generation portfolios.
- Add an ISP sub-regional network configuration (inter-sub-regional limits and losses from IASR) and open-data grid models for AC/DC power flow studies.

## NEMDE fidelity backlog

In priority order. [Assumptions and deviations](@ref nemde-deviations) describes the current behaviour.

- Benchmark a sample of intervals after 1 October 2026, to cover the regulated Basslink (from 1 July 2026) and the loop that `NSW1-SA1` (Project EnergyConnect) closes. `benchmarks/README.md` has the commands.
- Model the over-constrained dispatch (OCD) re-run, which sets the published `ROP` when a constraint is violated, then the price cap and floor that turn `ROP` into `RRP`. The two over-constrained intervals of the [benchmark](@ref benchmark) account for nearly all of its mean price error.
- Read NEMDE's solver files (`NemSpdOutputs`) as an input source and an input-level check. They hold the telemetered ramp rates, which MMSDM does not publish, and the loss segments, penalty prices, constraint equations and relaxed right-hand sides of each run.
- Use the telemetered ramp rates of those files in FCAS joint ramping.
- Carry fast-start end state from one interval to the next in closed-loop runs (`NEMClosedLoopDispatchProblem`), and take the joint-ramping exemption of the second fast-start run from the end mode.
- Support optional dynamic right-hand-side evaluation for generic constraints, for closed-loop and scenario runs.
- Compute post-solve FCAS actual availability per unit and service.
- Price violations of the MNSP loss equations (CVP item 17), for runs before 1 July 2026.
- Establish whether offered daily energy limits bind in five-minute dispatch, and model them if they do.
- Model administered and intervention pricing.
- Extend the model from five-minute dispatch to pre-dispatch and five-minute pre-dispatch.

## Completed (v0.2)

- Reorganise the repository into four peer monorepo packages (`AustralianElectricityMarketsCache`, `AustralianElectricityMarketsData`, `AustralianElectricityMarkets`, `AustralianElectricityMarketsSimulations`) sharing a Julia 1.13 workspace.
- Run `AustralianElectricityMarketsSimulations` on stock registered `PowerSimulations.jl`, `HDF5.jl`, and `InfrastructureSystems.jl` with no pinned forks or unreleased upstream commits.
- Replace the Python `nemdb` dependency with native Julia NEMWEB archive downloads (`populate`, `populate_legacy_archive`) and DuckDB Parquet readers.
- Model all NEM dispatchable unit types (scheduled, semi-scheduled, bidirectional batteries, scheduled loads, wholesale demand response, and FCAS-only non-scheduled units) with registration resolved over the requested `date_range`.
- Enforce 10-band energy and FCAS bids, FCAS trapeziums and joint capacity/ramping constraints, generic constraints, piecewise-linear interconnector losses, MNSP offers, and energy tie-breaking in `AustralianElectricityMarketsSimulations`.
- Model fast-start inflexibility profiles in two sequential runs per interval with starting-mode pre-processing resets ([Fast-start dispatch](@ref nemde-fast-start)).
- Support both open-loop (`NEMDispatchProblem`) and closed-loop (`NEMClosedLoopDispatchProblem`) dispatch runs and comparison against published NEMDE outcomes ([Running NEMDE dispatch](@ref run-nemde)).
