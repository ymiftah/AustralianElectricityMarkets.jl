# Roadmap

Planned, in-progress, and completed milestones for modelling the Australian National
Electricity Market from public AEMO market data, ISP inputs, and open grid data.

## Near-term and in progress

- Ingest 2026 ISP / IASR assumptions and build forward-looking generation portfolios.
- Add an ISP sub-regional network configuration (inter-sub-regional limits and losses from IASR) and open-data grid models for AC/DC power flow studies.

## NEMDE fidelity backlog

In priority order. [Assumptions and deviations](@ref nemde-deviations) describes the current behaviour.

- Benchmark a sample of intervals after 1 October 2026, to cover the regulated Basslink (from 1 July 2026) and the loop that `NSW1-SA1` (Project EnergyConnect) closes.
- Find NEMDE's rule for a fast-start unit whose rebid changes its profile while it is in mode 2 or 3. The present rule gives AEMO's state in 25 of 35 mode 2 rebids; 2025-04-26 18:05 (`BRAEMAR1`) is a known miss.
- Solve NEMDE's second Basslink run, with the frequency controller off, for closed-loop and scenario runs. It needs the dynamic right-hand sides below.
- Support optional dynamic right-hand-side evaluation for generic constraints, for closed-loop and scenario runs.
- Trigger administered price periods from the cumulative price of a closed-loop run, and apply market suspension prices.
- Extend the model from five-minute dispatch to pre-dispatch and five-minute pre-dispatch, with the energy limits and stored energy that only those runs enforce.

## Completed (v0.2)

- Reorganise the repository into four peer monorepo packages (`AustralianElectricityMarketsCache`, `AustralianElectricityMarketsData`, `AustralianElectricityMarkets`, `AustralianElectricityMarketsSimulations`) sharing a Julia 1.13 workspace.
- Run `AustralianElectricityMarketsSimulations` on stock registered `PowerSimulations.jl`, `HDF5.jl`, and `InfrastructureSystems.jl` with no pinned forks or unreleased upstream commits.
- Replace the Python `nemdb` dependency with native Julia NEMWEB archive downloads (`populate`, `populate_legacy_archive`) and DuckDB Parquet readers.
- Model all NEM dispatchable unit types (scheduled, semi-scheduled, bidirectional batteries, scheduled loads, wholesale demand response, and FCAS-only non-scheduled units) with registration resolved over the requested `date_range`.
- Enforce 10-band energy and FCAS bids, FCAS trapeziums and joint capacity/ramping constraints, generic constraints, piecewise-linear interconnector losses, MNSP offers, and energy tie-breaking in `AustralianElectricityMarketsSimulations`.
- Model fast-start inflexibility profiles in two sequential runs per interval with starting-mode pre-processing resets ([Fast-start dispatch](@ref nemde-fast-start)).
- Price over-constrained intervals by AEMO's re-run, and derive the `RRP` from the solved `ROP` (cap, floor, administered pricing and inter-regional scaling).
- Compute the FCAS actual availability of each unit and service after a run.
- Carry fast-start modes between the intervals of a closed-loop run.
- Support both open-loop (`NEMDispatchProblem`) and closed-loop (`NEMClosedLoopDispatchProblem`) dispatch runs and comparison against published NEMDE outcomes ([Running NEMDE dispatch](@ref run-nemde)).
