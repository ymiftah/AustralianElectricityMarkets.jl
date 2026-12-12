# Roadmap

Planned, in-progress, and completed milestones for modelling the Australian National
Electricity Market from public AEMO market data, ISP inputs, and open grid data.

## Near-term and in progress

- Register all four v0.2 packages (`Cache`, `Data`, `AustralianElectricityMarkets`, `Simulations`) in General.
- Ingest 2026 ISP / IASR assumptions and build forward-looking generation portfolios.
- Add an ISP sub-regional network configuration (inter-sub-regional limits and losses from IASR) and open-data grid models for AC/DC power flow studies.
- Publish benchmark validation against historical NEMDE outcomes and nempy (JOSS manuscript).

## NEMDE fidelity backlog

- Carry fast-start end state from one interval to the next in closed-loop runs (`NEMClosedLoopDispatchProblem`).
- Model over-constrained dispatch (OCD) pricing re-runs and administered price adjustments (`RRP` vs `ROP`).
- Compute post-solve FCAS actual availability per unit and service.
- Support optional dynamic right-hand-side evaluation for generic constraints.

## Completed (v0.2)

- Reorganise the repository into four peer monorepo packages (`AustralianElectricityMarketsCache`, `AustralianElectricityMarketsData`, `AustralianElectricityMarkets`, `AustralianElectricityMarketsSimulations`) sharing a Julia 1.13 workspace.
- Run `AustralianElectricityMarketsSimulations` on stock registered `PowerSimulations.jl`, `HDF5.jl`, and `InfrastructureSystems.jl` with no pinned forks or unreleased upstream commits.
- Replace the Python `nemdb` dependency with native Julia NEMWEB archive downloads (`populate`, `populate_legacy_archive`) and DuckDB Parquet readers.
- Model all NEM dispatchable unit types (scheduled, semi-scheduled, bidirectional batteries, scheduled loads, wholesale demand response, and FCAS-only non-scheduled units) with registration resolved over the requested `date_range`.
- Enforce 10-band energy and FCAS bids, FCAS trapeziums and joint capacity/ramping constraints, generic constraints, piecewise-linear interconnector losses, MNSP offers, and energy tie-breaking in `AustralianElectricityMarketsSimulations`.
- Model fast-start inflexibility profiles in two sequential runs per interval with starting-mode pre-processing resets ([Fast-start dispatch](@ref nemde-fast-start)).
- Support both open-loop (`NEMDispatchProblem`) and closed-loop (`NEMClosedLoopDispatchProblem`) dispatch runs and comparison against published NEMDE outcomes ([Running NEMDE dispatch](@ref run-nemde)).
