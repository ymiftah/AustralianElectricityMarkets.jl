# Roadmap

Planned work on modelling the Australian National Electricity Market from public AEMO market data,
ISP inputs, and open grid data.

## Portfolios and network models

- Ingest 2026 ISP / IASR assumptions and build forward-looking generation portfolios.
- Add an ISP sub-regional network configuration (inter-sub-regional limits and losses from IASR) and open-data grid models for AC/DC power flow studies.

## NEMDE replication

[Assumptions and deviations](@ref nemde-deviations) describes the current behaviour.

- Benchmark a sample of intervals after 1 October 2026, to cover the regulated Basslink (from 1 July 2026) and the loop that `NSW1-SA1` (Project EnergyConnect) closes.
- Find NEMDE's rule for a fast-start unit whose rebid changes its profile while it is in mode 2 or 3.
- Solve NEMDE's second Basslink run, with the frequency controller off, for closed-loop and scenario runs. It needs the dynamic right-hand sides below.
- Support optional dynamic right-hand-side evaluation for generic constraints, for closed-loop and scenario runs.
- Trigger administered price periods from the cumulative price of a closed-loop run, and apply market suspension prices.
- Extend the model from five-minute dispatch to pre-dispatch and five-minute pre-dispatch, with the energy limits and stored energy that only those runs enforce.
