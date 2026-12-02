# 0116 Wholesale demand response units are dispatched as generation

## Status

Accepted. Replaces the wholesale demand response clause of
[0032](0032-scheduled-loads-and-unresolved-constraint-terms.md), and implements the second ranked fix of
[0114](0114-diagnosis-of-remaining-benchmark-differences.md).

## What

- A wholesale demand response unit (WDRU) is registered with `DISPATCHTYPE = LOAD` and
  `DISPATCHSUBTYPE = WDR` (`DUDETAILSUMMARY`, MMSDM data model). It offers energy on the `GEN` side, and its
  dispatch target is the estimated load reduction below a baseline (*Constraint Formulation Guidelines*,
  section 2; `nem-expert`, `references/constraint-formulation-guidelines/02-general-principles-of-constraint-equations.md`).
  Load reduction "is equivalent to power generation" (*FCAS Model in NEMDE*, section 2.3).
- Its baseline consumption is already in regional demand, so the reduction enters the regional balance as
  generation, and `DISPATCHLOAD.TOTALCLEARED` publishes it as a non-negative MW.
- The replica left these units unavailable, so NEMDE's demand response MW were supplied by the marginal unit of
  the region (`WTAHB1` +2.0 MW for `DRXNFF01` at 2025-10-05 18:30).

## How

- `is_wholesale_demand_response(dispatch_type, dispatch_subtype)` classifies a `read_units` row.
  `get_generators_dataframe` builds such a unit as a `:thermal` generator (`ThermalStandard`) with the `OT`
  prime mover and `OTHER` fuel, since it has no `GENUNITS` technology; `get_scheduled_loads_dataframe` leaves
  it out. It then follows the generator path: `GEN` energy and FCAS bids, generation loss factor, ramp rates,
  registration and telemetry.
- `DISPATCHSUBTYPE` is a new `DUDETAILSUMMARY` column. Readers take that table from its latest archive month,
  so repopulating that month with `force_new = true` is enough. A cache without the column reads it as
  `NULL`: the unit stays a load that bids `GEN`, is set unavailable, and the warning names the repopulation.

## Result

- The 11 sampled intervals of the 1000-interval LDC 2025 benchmark in which AEMO dispatches a WDRU (the only
  ones where a WDRU band is priced at or below its regional price) were re-solved: regional energy prices
  55 of 55, from 48; interconnector flows 66 of 66, from 53; dispatch differences 2, from 14 (the 2 are a
  0.18 MW tie between `ER01` and `ER02`). Every one of the 31 dispatched WDRU rows matches.
- Spliced into the full sample: energy ROP within 0.001 \$/MWh 99.14% (from 99.0%), interconnector flows within
  0.01 MW 98.12% (from 97.9%).

## Not modelled

- WDRU baselines are not read: the dispatch target is the load reduction itself, as NEMDE's.
