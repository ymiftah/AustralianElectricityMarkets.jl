# 0117 Fast-start mode pre-processing before dispatch

## Status

Accepted. Adds AEMO's pre-processing of fast-start parameters to the starting state of
[0106](0106-fast-start-two-run-dispatch.md)'s two-run dispatch.

## What

- Before each real-time dispatch run, AEMO resets a fast-start unit's operating mode and time in two
  non-standard cases (*Fast Start Inflexibility Profile* guide, section 3; `nem-expert`,
  `references/fast-start-inflexibility-profile/03-real-time-dispatch-preprocessing.md`):
  - section 3.2, slow-start to fast-start: the unit offers a non-zero profile, was scheduled in the previous
    run (`TOTALCLEARED > 0`) in mode 0, and is available (`MAXAVAIL > 0`);
  - section 3.3, re-offered unavailable: the unit offers a non-zero profile, was in a fast-start mode 0 to 4,
    and is offered unavailable (`MAXAVAIL = 0`).
- Either reset gives mode 0 with 0 minutes when `INITIALMW` is below 1 MW (for section 3.3, also only from
  mode 0), else mode 4 with `T4` minutes.
- The replica started every unit in the previous interval's published mode. `BRAEMAR6` at 2025-03-06 18:40
  rebid a zero profile at 18:14, ramped to 154 MW in mode 0, and rebid its profile at 18:32. NEMDE reset it to
  mode 4 and kept it at 154 MW; the replica decommitted it from mode 0 and started `W/HOE#2` instead.

## How

- `read_unit_conditions` also reads `TOTALCLEARED`; `set_unit_conditions!` stores the previous interval's value
  as the `"observed_previous_target"` series, held in the new `NEMObservedState.previous_target` field.
- `fast_start_reset_state(mode, time_in_mode, profile, initial_mw, previous_target, max_avail)` is the pure rule.
  `observed_unit_states` applies it with the `MAXAVAIL` of the energy bid carrying the profile, so the
  fast-start inputs, the closed-loop state and every reader of the starting state see the reset mode.
- An unknown `MAXAVAIL` or a unit without a fast-start profile is left unchanged.

## Result

- The 139 sampled intervals of the 1000-interval LDC 2025 benchmark where a unit offering a fast-start profile in
  2025 meets either condition's published part were re-solved. `BRAEMAR6`'s 154 MW difference and
  `W/HOE#2`'s at 2025-12-23 21:20 are gone, and every price and unit of both intervals matches.
- Spliced into the full sample (with [0115](0115-non-scheduled-generator-fcas-offers.md) and
  [0116](0116-wholesale-demand-response-as-generation.md)): energy ROP within 0.001 \$/MWh 99.18%, dispatch targets
  within 1 MW 99.986%, FCAS prices 99.32%, interconnector flows 98.15%.
