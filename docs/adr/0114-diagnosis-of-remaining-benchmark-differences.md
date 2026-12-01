# 0114 Diagnosis of the remaining benchmark differences

## Status

Accepted. A diagnosis of the 1000-interval LDC 2025 benchmark: it records causes and ranks fixes, and changes
no formulation. Fix 1 is implemented in [0115](0115-non-scheduled-generator-fcas-offers.md); the others are
follow-up work.

## What

The benchmark's non-degenerate price differences (those that are not an optimal price of the model within
0.001 MW of its operating point) and its differing-dispatch intervals were traced to their causes by re-solving
sampled intervals and comparing them unit by unit with AEMO's published `DISPATCHLOAD` and `DISPATCHCONSTRAINT`.

| Bucket | Non-degenerate differences | Solved above published |
| --- | --- | --- |
| Mainland raise contingency | 441 | 425 |
| Mainland regulation | 98 | 24 |
| TAS1, all FCAS | 37 | 35 |
| Mainland lower contingency | 19 | 10 |

### Mainland raise contingency: a non-scheduled generator is dropped

- `SNOWYGJP` (Jindabyne Pump at Guthega, VIC1) is registered `NON-SCHEDULED`, `DISPATCHTYPE = GENERATOR`. It bids
  no energy and offers `RAISE6SEC`, `RAISE60SEC` and `RAISE5MIN` on the `GEN` side from its cheapest bands.
- `set_market_bids!` makes it unavailable ("no bid data for a required direction"). Only a non-scheduled
  *load* with an FCAS bid is kept available with zero energy availability; a non-scheduled *generator* is not.
  NEMDE enables it, typically 32 MW in each of the three markets.
- Evidence over the whole sample, from the cache:
  - `SNOWYGJP` is enabled in 98 of the 1000 sampled intervals.
  - It is enabled in 69 of the 71 intervals with a mainland raise contingency price error, and in 29 of the 929
    without one (where it is not marginal).
  - 425 of the 437 non-degenerate mainland `RAISE6SEC`, `RAISE60SEC` and `RAISE5MIN` differences fall in
    intervals where it is enabled.
  - In the 20 re-solved intervals with the most non-degenerate differences, it is the only unit NEMDE enables
    that the replica does not have. NEMDE enables it in 19 of them, and the replica replaces its MW with dearer
    offers, which is why 425 of the 441 replica prices are above published.
- The AGC ramp derivation and the missing FCAS energy pre-conditions are not the cause: in the 20 re-solved
  intervals no present unit's effective MaxAvail falls below AEMO's published actual availability by more than
  1 MW.

### Mainland regulation: an unconfirmed lead on batteries

- 74 of the 98 non-degenerate mainland regulation prices are below published, so the replica finds regulation
  slightly cheaper than NEMDE. Over the 20 re-solved intervals the replica enables 85 MW more `LOWERREG` in total
  than NEMDE, and the same `RAISEREG` within 2 MW.
- The largest unit gaps are on batteries (`TIB1`, `VBB1`, `WANDB1`, `LOYYB2`), whose effective regulation
  MaxAvail is far above AEMO's published actual availability (for `TIB1`, 398 MW against 197 MW in
  `LOWERREG`). Actual availability is a post-dispatch quantity, so this gap alone is not proof of an error; the
  joint capacity and trapezium treatment of two-sided storage regulation (ADRs 0020 and 0105) is the lead to
  check against AEMO's *FCAS Model in NEMDE*.

### Differing dispatch: unit-specific constraints on batteries

- For the 14 intervals whose price and dispatch both differ, the replica's generic-constraint duals (binaries
  fixed at the optimum) were compared with `DISPATCHCONSTRAINT.MARGINALVALUE`. Constraints binding in only one
  of the two, or binding with values more than 0.5 apart:

  | Family | Rows | Intervals |
  | --- | --- | --- |
  | Unit-specific `#<DUID>_E…` and `#..._RAMP_…` | 43 | 11 |
  | Network | 28 | 12 |
  | FCAS regulation requirement | 25 | 8 |
  | Participant fixed loading `$<DUID>` | 9 | 7 |
  | FCAS contingency requirement | 7 | 4 |

- `$<DUID>` rows are absent from the replica by design: it applies a fixed loading through the unit's own
  rows. They are not a difference.
- The unit-specific constraints are mostly on batteries and hybrid units (`KESSB1`, `LVES1`, `MREHA1`, `WDBESS1`,
  `PIBESS1`, `BBATTERY1`, `GPWFEST1-3`), often binding in the replica with a large dual where NEMDE's is zero.
  `BRAEMAR6`'s 154 MW difference at 2025-03-06 18:40 coincides with `#WDBESS1_E1` and `#GPWFEST2_E1` binding in
  the replica only. Which constraint is the cause and which the consequence needs NEMDE's case file for each
  interval; only one is cached.

### TAS1 and mainland lower contingency

- Not diagnosed. TAS1 holds 37 differences (35 above published), including the over-constrained interval of
  [0113](0113-ocd-rerun-and-administered-pricing-not-modelled.md). Mainland lower contingency holds 19.

## Ranked fixes

1. Done in [0115](0115-non-scheduled-generator-fcas-offers.md): a non-scheduled generator with an FCAS bid is
   available for FCAS with zero energy availability, as a non-scheduled load is. In the 97 re-solved intervals
   where `SNOWYGJP` offers, every mainland raise contingency price now matches.
2. Load the NEMDE case files of the 14 differing-dispatch intervals and compare the unit-specific battery
   constraints term by term (factors, RHS and the units each resolves to).
3. Check two-sided storage regulation availability against *FCAS Model in NEMDE* on the battery units above.
4. Model the over-constrained re-run ([0113](0113-ocd-rerun-and-administered-pricing-not-modelled.md)).

## How

The sample, the per-unit FCAS comparison and the binding-constraint comparison are reproduced by
`benchmarking/diagnosis/fcas_units.jl` and `benchmarking/diagnosis/binding_constraints.jl`, run on the
intervals of the benchmark's `dual_ranges.csv` and `price_errors.csv`.

