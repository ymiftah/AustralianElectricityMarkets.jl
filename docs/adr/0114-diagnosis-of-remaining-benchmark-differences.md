# 0114 Diagnosis of the remaining benchmark differences

## Status

Accepted. A diagnosis of the 1000-interval LDC 2025 benchmark: it records causes and ranks fixes, and changes
no formulation. Fixes 1 to 3 are implemented in [0115](0115-non-scheduled-generator-fcas-offers.md) to
[0118](0118-zero-agc-enablement-limits-on-batteries.md); the over-constrained re-run is follow-up work.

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

### Mainland regulation on batteries: ties, not a formulation error

- 74 of the 98 non-degenerate mainland regulation prices are below published. Over the 20 re-solved intervals
  the replica enables 85 MW more `LOWERREG` than NEMDE, but per battery the gaps offset (`VBB1` +80 MW, `TIB1`
  -30 MW, `BRNDBES1` -35 MW against `ULPBESS1` +35 MW).
- Each battery gap of more than 0.5 MW sits on a band priced at the clearing price, with the published and
  solved prices equal: NEMDE has no FCAS tie-break (CVP item 53 is energy only), so the split is a tied optimum.
  `VBB1`'s 80 MW surplus clears at \$0. The one non-tie interval, 2025-10-30 08:35, matched after
  [0115](0115-non-scheduled-generator-fcas-offers.md); 2025-11-12 17:50 differs in Tasmania (`F_TASCAP_LREG_0210`).
- The per-side energy term of two-sided regulation ([0017](0017-fcas-market-formulation.md)) agrees with NEMDE's
  behaviour: in 2025 NEMDE enables `LOWERREG` above a discharging battery's energy target in 13,666 unit
  intervals (up to 244 MW for `WDBESS1`), and `RAISEREG` above a charging battery's load in 22,079 (up to 200 MW
  for `TIB1`), which net energy on both sides would forbid.
- Effective MaxAvail against `ACTUALAVAILABILITY` is no evidence either way: the replica's figure sums the two
  per-side trapeziums, AEMO's is the amalgamated trapezium of *FCAS Model in NEMDE* section 7.

### Differing dispatch: unit-specific constraints are degenerate, not causes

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
- All 32 `#<DUID>_E` rows (batteries `KESSB1`, `LVES1`, `WDBESS1`, `LGAPBS1` and others, wind and solar farms)
  are a one-unit limit `<DUID>.ENERGY <= RHS` whose RHS equals the unit's bid MaxAvail or UIGF, and the replica's
  dispatch of the unit equals the published one in every row. Two rows bind at one point, so which carries the
  dual is arbitrary. `T_MRWF_GCS` at 2025-11-12 17:50 is the same case.
- Of the 26 battery dispatch differences above 0.5 MW, 16 sit at a regional price of \$0 with the battery
  offering a \$0 band: a \$0 band refers to \$0 in every region, and NEMDE breaks ties per region only, so
  the split between regions is a tied optimum (2025-02-21 07:05: NEMDE clears the SA batteries' \$0 bands pro
  rata at 23.07% and QLD's at 0; the replica the reverse).
- `WTAHB1`'s +2.0 MW at 2025-10-03 18:00 and 2025-10-05 18:30 is a wholesale demand response unit: NEMDE
  dispatches `DRXNFF01` at 2 MW, which the replica leaves unavailable ([0032](0032-scheduled-loads-and-unresolved-constraint-terms.md)),
  and the marginal NSW battery covers it. Wholesale demand response is dispatched in 11 of the 1000 sampled
  intervals (52 MW) and 1466 intervals of 2025.
- `BRAEMAR6`'s 154 MW difference at 2025-03-06 18:40 is not explained by its unit constraints; the network and
  regulation requirement rows of the table are the remaining leads.

### TAS1 and mainland lower contingency

- Not diagnosed. TAS1 holds 37 differences (35 above published), including the over-constrained interval of
  [0113](0113-ocd-rerun-and-administered-pricing-not-modelled.md). Mainland lower contingency holds 19.

## Ranked fixes

1. Done in [0115](0115-non-scheduled-generator-fcas-offers.md): a non-scheduled generator with an FCAS bid is
   available for FCAS with zero energy availability, as a non-scheduled load is. In the 97 re-solved intervals
   where `SNOWYGJP` offers, every mainland raise contingency price now matches.
2. Done in [0116](0116-wholesale-demand-response-as-generation.md): wholesale demand response units are
   dispatched as load reduction on their `GEN` bid.
3. Done for the largest cases: `BRAEMAR6` was a fast-start mode reset
   ([0117](0117-fast-start-mode-preprocessing.md)), and the mainland regulation prices set by `WDBESS1` came from
   zero AGC limits ([0118](0118-zero-agc-enablement-limits-on-batteries.md)).
4. Model the over-constrained re-run ([0113](0113-ocd-rerun-and-administered-pricing-not-modelled.md)).

## How

The sample, the per-unit FCAS comparison and the binding-constraint comparison are reproduced by
`benchmarking/diagnosis/fcas_units.jl` and `benchmarking/diagnosis/binding_constraints.jl`, run on the
intervals of the benchmark's `dual_ranges.csv` and `price_errors.csv`.

