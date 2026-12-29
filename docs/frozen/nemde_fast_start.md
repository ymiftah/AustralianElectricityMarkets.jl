<!-- frozen source=bac5ba5a883d7a8e97bb8f1517c781677ec7a851611c847f716c65b31e4a6414 -->
```@meta
EditURL = "../../literate/formulation/nemde_fast_start.jl"
```


# [Fast-start dispatch](@id nemde-fast-start)

The NEM has no central unit commitment. A participant decides for itself when to start a
slow plant, and offers it into dispatch once it is running. The exception is the
**fast-start unit**: a generator, typically a gas turbine or a hydro unit, that can
synchronise and reach its minimum load within minutes. Such a unit can ask NEMDE to start
it when the price justifies it. In return NEMDE must respect the shape of its start-up,
which the unit declares as a **dispatch inflexibility profile**.

Formulation follows AEMO's
[Fast Start Unit Inflexibility Profile](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/fast-start-unit-inflexibility-profile.pdf).
Symbols follow the [notation table](@ref nemde-notation).

## The inflexibility profile

A profile has a minimum load ``M`` in MW and four durations in minutes, submitted with the
unit's daily energy offer.

| Parameter | Meaning |
| --- | --- |
| ``T_1`` | Time to synchronise after the instruction to start. Output is zero |
| ``T_2`` | Time to ramp from zero to minimum load |
| ``T_3`` | Time the unit must stay at or above minimum load |
| ``T_4`` | Time to shut down from minimum load |

The four durations are non-negative, at least one is positive, and they sum to less than
60 minutes. A unit that offers all four as zero is dispatched as an ordinary unit.

The position of a unit on its profile is its **mode**, together with the minutes ``\tau``
it has spent in that mode. NEMDE receives both at the start of each interval.

| Mode | AEMO's name | Lasts | Output at the end of the interval |
| --- | --- | --- | --- |
| 0 | Offline | Until committed | Zero |
| 1 | Synchronising | ``T_1`` | Zero |
| 2 | Start up | ``T_2`` | Exactly ``M\,\tau/T_2`` |
| 3 | Minimum loading | ``T_3`` | At least ``M`` |
| 4 | Normal operation, first ``T_4`` minutes | ``T_4`` | At least ``M\,(1-\tau/T_4)`` |
| 4 | Normal operation, after ``T_4`` | Until the target is at most 0.005 MW | Unrestricted by the profile |

In modes 1 and 2 the output is fixed: the unit follows its start-up and cannot be
dispatched up or down. In modes 3 and 4 the profile is only a floor, and the unit can be
dispatched anywhere above it. The floor in mode 4 falls from ``M`` to zero over ``T_4``
minutes, which lets the unit shut down no faster than it declared. A segment with zero
duration is skipped.

![Fast-start inflexibility profile with fixed output in modes 1 and 2 and a floor in modes 3 and 4](nemde_fast_start-4.png)

*Constructed profile with ``M=40`` MW and ``(T_1,T_2,T_3,T_4)=(2,4,3,4)`` minutes. The
dashed lines mark the changes of mode at 2, 6, 9 and 13 minutes.*

## The constraints the profile adds

Write ``\phi_u`` for the profile value at the end of the interval, from the table above.
The unit's target ``p_u`` must satisfy:

```math
p_u+\sigma_u^{\mathrm{def}}\ge\phi_u\quad\text{in every mode},\qquad
p_u-\sigma_u^{\mathrm{sur}}\le\phi_u\quad\text{in modes 0, 1 and 2}.
```

The first constraint is the floor. The second, present only while the output is fixed,
turns the floor into an equality. Both slacks have a penalty factor of 1130, item 10 of
AEMO's [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf).
That is below the ramp-rate factor of 1155 and above the availability factor of 370, so a
unit on its profile is held there even above its declared availability.

## Deciding which units to start: two solves

A start is a yes-or-no decision, which a linear programme cannot take. If the profiles were
simply enforced, NEMDE could not tell whether starting a unit is worthwhile. AEMO resolves
this with two solves in every interval.

1. **First solve, without profiles.** All profile constraints are ignored. Units that
   start the interval in modes 0, 1 or 2 are also freed from their energy ramp rates and
   from the joint energy and FCAS ramping constraints. The solve shows how much each
   fast-start unit would produce if it were fully flexible.
2. **Commitment.** Each unit's mode at the end of the interval is set from its mode at the
   start and its first-solve result.
   - An offline unit is **started** if its first-solve target is above 0.005 MW. It then moves
     along its profile; if ``T_1+T_2`` is under five minutes it is already in mode 3 by the
     end of the interval.
   - A unit already on its profile **continues** along it.
   - A unit that has completed ``T_4`` runs as an ordinary unit until its target reaches
     zero.
3. **Second solve, with profiles.** The profile constraints are enforced for the modes
   found in step 2. This solve produces the published targets and prices.

In mode 4, before ``T_4`` has elapsed, the unit's lower limit is the tighter of its
ramp-down limit and the falling profile floor. Units that begin the interval in modes 0, 1
or 2 have no joint energy and FCAS ramping constraints in either solve
([FCAS Model in NEMDE, §6.5, p. 28](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/fcas-model-in-nemde.pdf)).

## Correcting the starting mode

Before the first solve AEMO corrects the starting mode in two cases, using the unit's
metered output ``p^0_u``.

| Case | Condition | Mode passed to NEMDE |
| --- | --- | --- |
| The unit was running outside any profile, and now offers one | It had a positive target in the previous interval, was in mode 0, and is offered available | Mode 0 if ``p^0_u`` is below 1 MW; otherwise mode 4 with ``T_4`` completed |
| The unit is on its profile and is now offered unavailable | Availability is zero | Mode 0 if it was in mode 0 and ``p^0_u`` is below 1 MW; otherwise mode 4 with ``T_4`` completed |

In both cases, mode 4 with ``T_4`` completed means the unit is treated as an ordinary
running unit that can be ramped down and shut down.

![Fast-start mode transition diagram showing modes 0 to 4 and pre-solve starting-mode resets](nemde_fast_start-6.png)

*Fast-start mode progression and pre-solve starting-mode resets. Fixed-output modes hold
the target on the profile, floor modes set a lower bound, and pre-solve resets move
unavailable or newly profiled running units to unrestricted mode 4.*

## A worked example

Take the profile in the figure: ``M=40`` MW and durations of 2, 4, 3 and 4 minutes. The
unit is offline, and the first solve gives it a target of 25 MW. That is above 0.005 MW, so the
unit is started.

| Interval end | Minutes since start | Mode | Constraint on the target |
| --- | --- | --- | --- |
| First | 5 | 2, with ``\tau=3`` | Exactly ``40\times3/4`` = 30 MW |
| Second | 10 | 4, with ``\tau=1`` | At least ``40\times(1-1/4)`` = 30 MW |
| Third | 15 | 4, ``T_4`` completed | None from the profile |

The unit spends minutes 6 to 9 in mode 3, entirely inside the second interval. In the first
interval it produces 30 MW whatever the price turns out to be. The cost of those fixed MW
is the risk the two-solve scheme is designed to weigh.

![Worked example of five-minute interval sampling and two-solve fast-start commitment along an inflexibility profile](nemde_fast_start-8.png)

*Sampling the worked-example profile (``M = 40`` MW, durations 2, 4, 3 and 4 minutes) at
five-minute interval ends. At ``t = 5`` minutes a positive Pass 1 target commits the start
and fixes Pass 2 at 30 MW; mode 3 passes entirely inside the second interval.*

## How the run implements it

`nem_dispatch_sequence` builds the run of each interval as two PowerSimulations decision
models that run in order at the same timestamp, when the `System` has an available
fast-start unit (a unit whose energy offer has a positive ``T_1`` to ``T_4``):

1. **Commitment run.** The full dispatch without profile rows. A fast-start unit that
   starts the interval in mode 0, 1 or 2 has no energy ramp rows and no joint ramping rows.
2. **End state.** From the commitment run's target, `fast_start_end_state` commits a unit
   starting in mode 0 when that target is above 0.005 MW, AEMO's threshold, then advances it
   through modes 1, 2 and 3 by the five minutes of the interval. A unit never leaves mode 4 in
   the run.
3. **Dispatch run.** The same dispatch with the profile rows of the end mode, elastic at the
   fast-start penalty factor of 1130 times the Market Price Cap (`FAST_START_CVP_FACTOR`).
   Its targets, prices and violations are the run's results.

| End mode | Row of the dispatch run |
| --- | --- |
| 0 or 1 | ``p_u\le 0`` |
| 2 | ``p_u=M\,\tau/T_2`` |
| 3 | ``p_u\ge M`` |
| 4 | ``p_u\ge M\,(1-\tau/T_4)``, a lower bound only |

In the dispatch run a unit ending in mode 0, 1 or 2 has no energy ramp rows. A unit that
left mode 2 during the interval ramps up from its minimum load instead of its starting
output, ``p_u\le M+R^{\uparrow}t_2``, where ``t_2`` is the time since the end of mode 2 and
``R^{\uparrow}`` the lesser of the offered and telemetered ramp-up rates per minute. Every other
unit keeps its usual ramp rows. Participant fixed loadings are dropped while the unit starts
the interval in mode 1 or 2.

![Post-mode-2 ramp-up ceiling restarted from minimum load compared with standard ramping from metered output](nemde_fast_start-10.png)

*Illustrative interval with ``p^0 = 15`` MW, ``M = 40`` MW, ``R^{\uparrow} = 6`` MW/min
and mode 2 ending at minute 3 (``t_2 = 2`` minutes remaining). Restarting the ramp-up bound
from ``M`` permits up to 52 MW instead of the 45 MW limit from standard ramping.*

The starting mode and minutes in mode come from the previous interval's `DISPATCHMODE` and
`DISPATCHMODETIME` in `DISPATCHLOAD`, adjusted by the two starting-mode reset rules above
(`fast_start_reset_state`). In modes 2 to 4 the minutes are capped at the length of the mode. The
profile and ``M`` come from the latest `BIDDAYOFFER` version with `OFFERDATE` at or before
the `LASTCHANGED` of the interval's `BIDPEROFFER_D` row (falling back to `BIDDAYOFFER_D`
when no matching `BIDDAYOFFER` row exists), so a rebid during the day changes them. Pass
`fast_start = false` to `nem_dispatch_sequence`, or `--fast-start false` to the batch
runner, to solve one model per interval, without profiles.

!!! note "Assumption in AustralianElectricityMarketsSimulations"
    **AEMO:** does not say what happens to a unit whose rebid changes `T1` to `T4` while it is
    in mode 1.
    **AustralianElectricityMarketsSimulations:** applies the new profile from the published
    minutes, and minutes past a shortened `T1` count towards the next modes. This gives AEMO's
    state in all 102 such rebids published from July 2024 to June 2026.

!!! note "Deviation in AustralianElectricityMarketsSimulations"
    **AEMO:** publishes the mode and minutes that follow a rebid in mode 2 or 3, and does not
    document the rule behind them.
    **AustralianElectricityMarketsSimulations:** applies the new profile from the published mode
    and minutes. In mode 2 this gives AEMO's state in 25 of 35 rebids. In mode 3 the minutes
    often differ from AEMO's, which does not change the profile rows until the unit reaches
    mode 4.

In a closed-loop run each interval after the first starts a unit from the mode and minutes in
mode it ended the previous solve in, with the same two starting-mode resets, as AEMO carries
them from one interval to the next (`fast_start_next_state`). The solved mode and minutes are
the results `FastStartEndMode` and `FastStartEndTime` of the dispatch run.

Batteries have no profile rows: a bidirectional unit cannot offer an inflexibility profile
([Dispatch Procedure](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/power_system_ops/procedures/so_op_3705-dispatch.pdf), §2).

## References

- AEMO, [Fast Start Unit Inflexibility Profile](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/fast-start-unit-inflexibility-profile.pdf), §§2-5, pp. 5-11: profile, modes, corrections and the two solves.
- AEMO, [FCAS Model in NEMDE](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/dispatch/policy_and_process/fcas-model-in-nemde.pdf), §6.5, p. 28: joint ramping exception.
- AEMO, [Schedule of Constraint Violation Penalty Factors, v8.0](https://www.aemo.com.au/-/media/files/electricity/nem/security_and_reliability/congestion-information/2025/schedule-of-constraint-violation-penalty-factors.pdf), item 10.

## [Where the data lives](@id nemde-fast-start-data)

The **Table** column is the MMSDM table and the cache directory; see
[the cache layout](@ref nemde-data).

| Symbol | Quantity | Table | Columns | Time key | Role |
| --- | --- | --- | --- | --- | --- |
| ``M`` | Minimum load | `BIDDAYOFFER` | `MINIMUMLOAD`, with `BIDTYPE = ENERGY` | Offer version in force | Input |
| ``T_1`` to ``T_4`` | Profile durations, minutes | `BIDDAYOFFER` | `T1`, `T2`, `T3`, `T4` | Offer version in force | Input |
| | Availability | `BIDPEROFFER_D` | `MAXAVAIL` | Trading day and interval end | Input |
| ``p^0_u`` | Metered starting output | `DISPATCHLOAD` | `INITIALMW` | Interval end | Input |
| | Mode and minutes in mode at the start | `DISPATCHLOAD` | `DISPATCHMODE`, `DISPATCHMODETIME` | Interval end of the **previous** interval | Input |
| | Target of the previous interval | `DISPATCHLOAD` | `TOTALCLEARED` | Interval end of the previous interval | Input |
| | Mode and minutes in mode at the end | `DISPATCHLOAD` | `DISPATCHMODE`, `DISPATCHMODETIME` | Interval end | Result |
| ``p_u`` | Energy target | `DISPATCHLOAD` | `TOTALCLEARED` | Interval end | Result |

`DISPATCHMODE` and `DISPATCHMODETIME` are results of the interval they are stamped with.
The starting state of an interval is therefore read from the row of the interval before it.
