# Roadmap

Planned and completed milestones for modelling the National Electricity Market from public
Australian Energy Market Operator (AEMO) market data and GIS sources.

## Open

- Carry fast-start end state from one interval to the next in closed-loop runs (`NEMClosedLoopDispatchProblem`).
- Build a full nodal network configuration from public GIS line data for AC/DC power flow problems (initial work in [nemdb](https://github.com/ymiftah/nemdb)).
- Review operational cost assumptions and expand ISP assumption parsing.
- Release pinned `PowerSimulations.jl`, `InfrastructureSystems.jl`, and `HDF5.jl` fork changes upstream so `AustralianElectricityMarketsSimulations` can be registered in General.
- Interface with [GenX](https://github.com/GenXProject/GenX.jl) for capacity expansion modelling.
- Extract a general market-interface package (`ElectricityMarkets.jl`) and validate it against a second electricity market.

## Completed

- Separate data download and cache population into `AustralianElectricityMarketsData` and shared cache infrastructure into `AustralianElectricityMarketsCache`.
- Model all NEM dispatchable unit types (scheduled, semi-scheduled, bidirectional batteries, scheduled loads, wholesale demand response, and FCAS-only non-scheduled units) with registration resolved over the requested `date_range`.
- Enforce the FCAS trapezium, joint capacity and ramping constraints, generic constraints, and piecewise-linear interconnector losses inside `AustralianElectricityMarketsSimulations`.
- Run NEMDE dispatch on real intervals and compare against published AEMO outcomes ([Running NEMDE dispatch](@ref run-nemde)).
- Support closed-loop runs (`NEMClosedLoopDispatchProblem`) where each interval starts from the previous solve.
- Model fast-start inflexibility profiles in two sequential runs per interval ([Fast-start dispatch](@ref nemde-fast-start)).
