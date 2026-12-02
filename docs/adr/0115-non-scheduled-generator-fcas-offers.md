# 0115 Non-scheduled generator FCAS offers

## Status

Accepted. Extends the non-scheduled load treatment of [0038](0038-load-fcas-offers.md) to non-scheduled
generators, and implements the first ranked fix of [0114](0114-diagnosis-of-remaining-benchmark-differences.md).

## What

- NEMDE dispatches FCAS for "each scheduled resource or ancillary service unit with a valid market ancillary
  service offer" (AEMO *Pre-dispatch Operating Procedure*, Inputs; `nem-expert`,
  `references/predispatch-procedure/03-inputs.md`). An FCAS Facility is an ancillary service generating unit
  or load, whatever its energy schedule type (*Market Ancillary Service Specification*, Definitions).
- Two non-scheduled generators offered FCAS in 2025: `SNOWYGJP` (`RAISE6SEC`, `RAISE60SEC`, `RAISE5MIN` on the
  point trapezium `(0, 0, 0, 0)`, typically 32 MW, with a metered `INITIALMW` of 0 in every enabled interval)
  and `KEPBG1`. `set_market_bids!` made both unavailable because they bid no energy, so NEMDE enabled MW the
  replica replaced with dearer offers.

## How

- `is_non_scheduled(device)` holds for any device whose registration is `NON_SCHEDULED` (or, without one, whose
  `ext["non_scheduled"]` is set). `is_non_scheduled_load` is that test restricted to a `ControllableLoad`.
- A non-scheduled device with one energy side is treated as 0038 treats a non-scheduled load: it bids no energy,
  is available only when commissioned with an FCAS bid on its energy side, gets a zero `MAXAVAIL` series of that
  side, and its energy is pinned at 0 MW in the dispatch limits, the unit conditions, the FCAS energy limits and
  the `ActivePowerVariable`.
- A non-scheduled storage device (two energy sides) is set unavailable. The one in the 2025 data, `MOORABS1`,
  offers no FCAS.

## Result

- The 97 sampled intervals of the 1000-interval LDC 2025 benchmark in which `SNOWYGJP` offers a non-zero
  `MAXAVAIL` were re-solved:
  - mainland raise contingency prices within 0.001 \$/MW: 1552 of 1552, from 1135;
  - all FCAS prices of those intervals: 4811 of 4850, from 4364;
  - regional energy prices: 476 of 485, from 471.
- Spliced into the full sample, the FCAS share within 0.001 \$/MW rises from 98.39% to 99.28% and the energy
  ROP share from 98.9% to 99.0%. Dispatch targets within 0.01 MW move by one unit at 2025-12-11 16:15, a tie
  at 0 \$/MWh between `MANSLR1` and `WARWSF1`/`WARWSF2` whose prices are unchanged.

## Not modelled

- The metered output of a non-scheduled generator is not its FCAS energy point: energy is held at 0 MW, as for
  a non-scheduled load, since its output is already netted from regional demand.
