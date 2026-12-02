# 0118 Zero AGC enablement limits are applied to batteries

## Status

Accepted. Amends the zero guard of [0018](0018-fcas-trapezium-scaling.md) for bidirectional units.

## What

- *FCAS Model in NEMDE* section 4.1 says no scaling is applied "if the AGC enablement limit is zero or
  absent". [0018](0018-fcas-trapezium-scaling.md) applied that to every unit, so a battery whose telemetered
  regulation enablement limits are `(0, 0)`, or `(0, max)` while charging, kept its whole bid trapezium.
- NEMDE applies a zero limit on a bidirectional unit, whose energy axis crosses zero. Over the 2025
  `DISPATCHLOAD` rows of `BIDIRECTIONAL` units with `AGCSTATUS = 1` and a positive `RAISEREGAVAILABILITY`:
  - limits `(0, 0)` and a non-zero `INITIALMW`: 4,737 rows, never enabled, 1,587 flagged stranded;
  - lower limit `0`, upper above zero, charging: 64,213 rows, never enabled;
  - upper limit `0`, lower below zero, discharging: 8,701 rows, never enabled;
  - both limits non-zero: enabled in about a third of rows in every state.
- A generator's zero lower limit cannot tighten a non-negative trapezium, and generators with `(0, 0)` limits
  occur once in 2025, so their treatment is unchanged.
- `WDBESS1` with `(0, 0)` limits cleared 42 and 57 MW of `RAISEREG` in the replica at 2025-02-23 04:25 and
  2025-02-21 23:35, where NEMDE flags it stranded. Its cheap offer set the mainland price at 7.99 and 4.79
  against AEMO's 11.00 and 10.62.

## How

- `scale_fcas_trapezium` takes `zero_enablement_limits`: when it holds, a `0.0` AGC enablement limit is
  applied. The NEMDE input stage sets it for `PSY.Storage` devices. The `0.0` ramping-capability guard of
  section 4.2 is unchanged.
- A `(0, 0)` window gives a side's upper-slope row `energy + Reg <= 0`, so the side offers nothing at 0 MW, and the
  stranded check disables it at any other starting output.

## Result

- Re-solved: the 174 sampled intervals of the 1000-interval LDC 2025 benchmark with a regulation price
  difference, and 100 random others as controls. Over the 274: mainland regulation prices 2135 of 2192, from
  2075; all FCAS prices 13532 of 13700, from 13404; energy prices 1363 of 1370, from 1358.
- In the controls, 17 FCAS prices that matched now differ, all Tasmanian or mainland regulation by about
  \$1/MW and one `LOWER6SEC`/`LOWER60SEC` swap. The dual-range probe puts AEMO's price inside the replica's
  range of optimal prices within 0.001 MW in every case tested: tied vertices
  ([0094](0094-highs-root-heuristics-and-tied-vertices.md)).
- Spliced into the full sample, after [0115](0115-non-scheduled-generator-fcas-offers.md) to
  [0117](0117-fast-start-mode-preprocessing.md): FCAS prices within 0.001 \$/MW 99.58%, energy ROP 99.28%,
  dispatch within 1 MW 99.989%, interconnector flows 98.23%.
- The full sample solved again at this revision, after [0115](0115-non-scheduled-generator-fcas-offers.md) to
  [0117](0117-fast-start-mode-preprocessing.md): energy ROP 99.28%, FCAS prices 99.488%, dispatch within 0.01 MW
  99.953% and within 1 MW 99.988%, interconnector flows 98.233%. FCAS prices are below the spliced estimate
  because 121 prices that matched in the first run differ, in 87 intervals: 113 regulation prices off by about
  \$1/MW, 79 of them Tasmanian, and 8 `LOWER6SEC`/`LOWER60SEC` swaps. The dual-range probe of the run puts 72%
  of the differing prices inside the replica's range of optimal prices within 0.0001 MW.
- TAS1 energy at 2025-07-07 12:15 now differs (190.04 against 163.575) and `RAISEREG` matches, the reverse of
  the first run, with the same dispatch: `T-V-MNSP1` sits on a band edge that NEMDE clears 0.00013 MW inside.
  AEMO's price is reached within 0.01 MW but not within 0.0001 MW.
