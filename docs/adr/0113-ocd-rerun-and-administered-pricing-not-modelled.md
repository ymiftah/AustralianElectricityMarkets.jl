# 0113 The over-constrained dispatch re-run and administered pricing are not modelled

## Status

Accepted. Records a departure from AEMO's dispatch procedure; replaces the one-line note in
[0064](0064-elastic-energy-offer-totals.md).

## What

- A NEM dispatch run solves NEMDE's original run only. Its prices are the duals of that run.
- AEMO's over-constrained dispatch (OCD) re-run is not modelled. When an interconnector, network or
  ancillary service constraint is violated and an energy price reaches the Market Price Cap or the
  Market Floor Price, or an ancillary service price reaches the Market Price Cap, AEMO re-runs NEMDE
  with the violated constraints relaxed. All regional energy and FCAS prices are then published from
  the re-run, while dispatch targets stay those of the original run, with fast-start commitment
  fixed as before the original run. Source: AEMO *Power System Operating Procedure SO_OP_3705:
  Dispatch* v97, section 5.1(b) and (c) (`nem-expert`,
  `references/dispatch-procedure/04-commitment-decommitment-and-dispatch-reruns.md`).
- Administered pricing (the cumulative price threshold and the administered price cap) is not
  modelled either.
- Comparisons against published outcomes use `ROP`, the regional price before administered
  adjustments. `ROP` still carries the OCD re-run price: AEMO revises both `RRP` and `ROP`, and the
  MMSDM tables carry no flag for an OCD interval.

## Why

- Dispatch, flows and the original-run duals match NEMDE in OCD intervals; only the published prices
  differ. In the 1000-interval 2025 benchmark, the single FCAS price error above 12 $/MW is the OCD
  interval 2025-03-17 01:20. Both TAS1 regulation requirements (`F_T+LREG_0050`, `F_T+RREG_0050`)
  are violated by 50 MW in AEMO's own `DISPATCHCONSTRAINT` (`MARGINALVALUE` 175,000), matching the
  replica. The published `RAISEREG` and `LOWERREG` prices of 8.27 and 2.26 come from the re-run.
- A re-run needs AEMO's relaxation of each violated constraint, which the procedure does not
  specify beyond "relaxed violated constraint inputs". A replica would have to choose a relaxation,
  and every price of the interval would follow that choice.

## How to recognise an affected interval

- A constraint row of `read_constraint_violations` for an interconnector, network or FCAS
  constraint, together with a solved energy price at or above the Market Price Cap or at or below
  the Market Floor Price, or a solved FCAS price at or above the Market Price Cap.
- In AEMO's data: a `DISPATCHCONSTRAINT` row with a non-zero `VIOLATIONDEGREE` in an interval whose
  published prices are all below those caps.
- Benchmarks report such intervals separately rather than as price errors.

## What implementing it would take

1. Detect the OCD condition from the solved original run, using the conditions above.
2. Relax every violated constraint to its solved left-hand side and re-solve with the fast-start
   commitment and integer decisions of the original run fixed.
3. Read prices from the re-run and dispatch from the original run.
4. Validate the relaxation against the OCD intervals of a benchmark sample, since AEMO publishes the
   re-run prices but not the relaxed constraint values.
