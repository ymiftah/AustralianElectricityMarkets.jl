# The fast-start commitment and inflexibility-profile rules of NEMDE's two dispatch runs: pure functions of a
# unit's starting state, its offered profile and the first run's energy target.


"""
    FAST_START_THRESHOLD_MW

The energy target in MW above which the commitment run starts a unit in mode 0, and at or below which a unit
past `T4` in mode 4 goes offline (AEMO *Fast Start Inflexibility Profile*, §5.2).
"""
const FAST_START_THRESHOLD_MW = 0.005


"""
    is_fast_start(profile) -> Bool

Whether an energy offer's fast-start profile makes the unit a fast-start unit in the interval: the profile is
set and one of `T1` to `T4` is positive. A profile of zeros, or `nothing`, is a slow-start offer.

# Arguments
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval, or `nothing` without one.

# Returns
`Bool`.
"""
is_fast_start(::Nothing) = false
is_fast_start(profile::FastStartProfile) = any(>(0.0), (profile.t1, profile.t2, profile.t3, profile.t4))


"""
    fast_start_mode_length(profile::FastStartProfile, mode::Integer) -> Float64

The length in minutes of dispatch mode `mode` of `profile`: `T1` to `T4` for modes 1 to 4, and `0.0` for mode 0.

# Arguments
- `profile`: the [`FastStartProfile`](@ref).
- `mode`: the dispatch mode, from 0 to 4.

# Returns
A `Float64` in minutes. Throws an `ArgumentError` for a mode outside 0 to 4.
"""
function fast_start_mode_length(profile::FastStartProfile, mode::Integer)
    mode == 0 && return 0.0
    mode == 1 && return profile.t1
    mode == 2 && return profile.t2
    mode == 3 && return profile.t3
    mode == 4 && return profile.t4
    throw(ArgumentError("fast-start dispatch mode $mode is outside 0 to 4"))
end


"""
    fast_start_time_in_mode(mode, dispatch_mode_time, profile) -> Float64

The time in minutes a unit has spent in its starting dispatch mode, as NEMDE's `CurrentModeTime`: the previous
interval's `DISPATCHMODETIME`, capped in modes 2 to 4 at the length of `mode` in `profile`. In mode 1 it is not
capped, so when a rebid cuts `T1` below the time already spent, the excess counts towards the next modes. It is
`0.0` in mode 0 and for an offer that is not fast-start ([`is_fast_start`](@ref)), and `NaN` when `dispatch_mode_time` is `NaN` in modes 1 to 4.

# Arguments
- `mode`: the starting dispatch mode, the previous interval's `DISPATCHMODE`, from 0 to 4.
- `dispatch_mode_time`: the previous interval's `DISPATCHMODETIME`, minutes, `NaN` where unpublished.
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval, or `nothing` without one.

# Returns
A `Float64` in minutes.
"""
function fast_start_time_in_mode(mode::Integer, dispatch_mode_time::Real, profile::Union{Nothing, FastStartProfile})
    (mode == 0 || !is_fast_start(profile)) && return 0.0
    mode == 1 && return Float64(dispatch_mode_time)
    return min(Float64(dispatch_mode_time), fast_start_mode_length(profile, mode))
end


"""
    fast_start_reset_state(mode, time_in_mode, profile, initial_mw, previous_target, max_avail) -> Tuple{Int, Float64}

The starting dispatch mode and time in mode of a unit after AEMO's pre-processing of fast-start parameters for
real-time dispatch. A unit offering a fast-start profile ([`is_fast_start`](@ref)) is reset when it changes from
slow-start to fast-start (starting in mode 0, scheduled in the previous run and available now), or when it is
offered unavailable: to mode 0 with 0 minutes when its starting output is below 1 MW (and, when offered
unavailable, it starts in mode 0), else to mode 4 with `T4` minutes. Any other state is returned unchanged.

# Arguments
- `mode`: the starting dispatch mode, the previous interval's `DISPATCHMODE`, from 0 to 4.
- `time_in_mode`: the minutes in `mode` ([`fast_start_time_in_mode`](@ref)).
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval, or `nothing` without one.
- `initial_mw`: the starting output `INITIALMW`, MW.
- `previous_target`: the previous interval's `TOTALCLEARED`, MW, `NaN` where unpublished.
- `max_avail`: the energy offer's `MAXAVAIL` at the interval, MW, `NaN` where unknown.

# Returns
`(mode, time_in_mode)`.
"""
function fast_start_reset_state(
        mode::Integer, time_in_mode::Real, profile::Union{Nothing, FastStartProfile}, initial_mw::Real,
        previous_target::Real, max_avail::Real,
    )
    unchanged = (Int(mode), Float64(time_in_mode))
    (is_fast_start(profile) && !isnan(max_avail)) || return unchanged
    if max_avail > 0.0
        # Slow-start to fast-start transition.
        (mode == 0 && previous_target > 0.0) || return unchanged
        return initial_mw < 1.0 ? (0, 0.0) : (4, profile.t4)
    end
    # Re-offered unavailable.
    return initial_mw < 1.0 && mode == 0 ? (0, 0.0) : (4, profile.t4)
end


"""
    FastStartEndState(mode, time_in_mode, time_since_end_of_mode_two)

A fast-start unit's dispatch mode at the end of an interval, from [`fast_start_end_state`](@ref).

# Fields
- `mode`: the end dispatch mode, from 0 to 4.
- `time_in_mode`: the minutes in `mode` at the end of the interval.
- `time_since_end_of_mode_two`: the minutes of the interval after the unit left mode 2, for a unit that left mode
  2 during the interval, `nothing` otherwise.
"""
struct FastStartEndState
    mode::Int
    time_in_mode::Float64
    time_since_end_of_mode_two::Union{Nothing, Float64}
end


"""
    fast_start_end_state(start_mode, time_in_mode, profile, run1_mw; interval_minutes = 5.0) -> FastStartEndState

Computes a fast-start unit's end-of-interval dispatch mode and elapsed time after NEMDE's
commitment run. A unit in mode 0 commits to mode 1 when `run1_mw` is above
[`FAST_START_THRESHOLD_MW`](@ref), then advances through modes 1 to 3 as each segment length `T_k` elapses, remaining in mode 4 with time capped at `T4`.

# Arguments
- `start_mode`: the dispatch mode at the start of the interval, from 0 to 4.
- `time_in_mode`: the minutes in `start_mode` at the start of the interval ([`fast_start_time_in_mode`](@ref)).
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval.
- `run1_mw`: the unit's energy target of the first run, MW, on its offer side's axis.
- `interval_minutes`: the interval length in minutes.

# Returns
A [`FastStartEndState`](@ref). Throws an `ArgumentError` for a `start_mode` outside 0 to 4.

# Example
```julia
profile = FastStartProfile((2.0, 3.0, 4.0, 5.0))
fast_start_end_state(0, 0.0, profile, 10.0)  # FastStartEndState(2, 3.0, nothing)
```
"""
function fast_start_end_state(
        start_mode::Integer, time_in_mode::Real, profile::FastStartProfile, run1_mw::Real;
        interval_minutes::Real = 5.0,
    )
    0 <= start_mode <= 4 || throw(ArgumentError("fast-start dispatch mode $start_mode is outside 0 to 4"))
    committed = start_mode == 0 && run1_mw > FAST_START_THRESHOLD_MW
    mode = committed ? 1 : Int(start_mode)
    elapsed = committed ? 0.0 : Float64(time_in_mode)
    left = Float64(interval_minutes)
    since = nothing
    for k in 1:3
        mode == k || continue
        remaining = fast_start_mode_length(profile, k) - elapsed
        remaining < left || continue
        left -= remaining
        mode = k + 1
        elapsed = 0.0
        k == 2 && (since = left)
    end
    end_time = mode == 0 ? 0.0 : elapsed + left
    mode == 4 && (end_time = min(end_time, profile.t4))
    return FastStartEndState(mode, end_time, since)
end


"""
    fast_start_next_state(end_state::FastStartEndState, profile, target_mw) -> Tuple{Int, Float64}

The dispatch mode and time in mode a fast-start unit leaves an interval with, from the state the commitment run
gave it and its energy target of the dispatch run. A unit that has spent `T4` in mode 4 goes to mode 0 when its
target is at most [`FAST_START_THRESHOLD_MW`](@ref).

# Arguments
- `end_state`: the unit's [`FastStartEndState`](@ref).
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval.
- `target_mw`: the unit's energy target of the dispatch run, MW, on its offer side's axis.

# Returns
`(mode, time_in_mode)`.
"""
function fast_start_next_state(end_state::FastStartEndState, profile::FastStartProfile, target_mw::Real)
    offline = end_state.mode == 4 && end_state.time_in_mode >= profile.t4 && target_mw <= FAST_START_THRESHOLD_MW
    return offline ? (0, 0.0) : (end_state.mode, end_state.time_in_mode)
end


"""
    FastStartEnvelope(lower, upper, ramp, ramp_base, ramp_minutes)

The bounds a fast-start unit's energy target takes in NEMDE's dispatch run, from [`fast_start_envelope`](@ref),
on the offer side's axis, and the treatment of its energy ramp rows.

# Fields
- `lower`: the profile's lower bound on the target, MW.
- `upper`: the profile's upper bound on the target, MW, `Inf` where the profile sets none.
- `ramp`: `:none` when the unit has no energy ramp rows, `:from_minimum_load` when its ramp-up row starts at
  `ramp_base` and runs for `ramp_minutes` (its ramp-down row is unchanged), `:standard` when both rows are the
  unit's usual rows about its initial output.
- `ramp_base`: the minimum loading for `:from_minimum_load`, MW, `NaN` otherwise.
- `ramp_minutes`: the time since the end of mode 2 for `:from_minimum_load`, minutes, `NaN` otherwise.
"""
struct FastStartEnvelope
    lower::Float64
    upper::Float64
    ramp::Symbol
    ramp_base::Float64
    ramp_minutes::Float64
end


"""
    fast_start_envelope(end_state::FastStartEndState, profile::FastStartProfile, minimum_load) -> FastStartEnvelope

Computes the energy bounds and ramp mode of a fast-start unit in NEMDE's dispatch run from its
`end_state`, `profile`, and `minimum_load`. Modes 0 and 1 fix output to `0`, mode 2 fixes output
to `minimum_load * t / T2` (`minimum_load` if `T2 == 0`), mode 3 bounds output below by
`minimum_load`, and mode 4 bounds output below by `minimum_load * (1 - t / T4)` (`0` if `T4 == 0`).

# Arguments
- `end_state`: the unit's [`FastStartEndState`](@ref).
- `profile`: the offer's [`FastStartProfile`](@ref) at the interval.
- `minimum_load`: the offer's `MINIMUMLOAD`, MW.

# Returns
A [`FastStartEnvelope`](@ref).
"""
function fast_start_envelope(end_state::FastStartEndState, profile::FastStartProfile, minimum_load::Real)
    m = Float64(minimum_load)
    t = end_state.time_in_mode
    lower, upper = if end_state.mode <= 1
        (0.0, 0.0)
    elseif end_state.mode == 2
        target = profile.t2 > 0.0 ? m * t / profile.t2 : m
        (target, target)
    elseif end_state.mode == 3
        (m, Inf)
    else
        (profile.t4 > 0.0 ? m * (1.0 - t / profile.t4) : 0.0, Inf)
    end
    end_state.mode <= 2 && return FastStartEnvelope(lower, upper, :none, NaN, NaN)
    since = end_state.time_since_end_of_mode_two
    isnothing(since) && return FastStartEnvelope(lower, upper, :standard, NaN, NaN)
    return FastStartEnvelope(lower, upper, :from_minimum_load, m, since)
end


"""
    fast_start_ramp_up_limit(envelope::FastStartEnvelope, initial_mw, ramp_up_rate; interval_minutes = 5.0) -> Float64

The upper limit of a fast-start unit's ramp-up row in NEMDE's dispatch run: `Inf` without ramp rows,
`ramp_base + ramp_up_rate x ramp_minutes` for a unit that left mode 2 during the interval, and
`initial_mw + ramp_up_rate x interval_minutes` otherwise.

# Arguments
- `envelope`: the unit's [`FastStartEnvelope`](@ref).
- `initial_mw`: the unit's output at the start of the interval, MW.
- `ramp_up_rate`: the effective ramp-up rate, the lesser of the bid and telemetered rates, MW per minute.
- `interval_minutes`: the interval length in minutes.

# Returns
A `Float64` in MW.
"""
function fast_start_ramp_up_limit(
        envelope::FastStartEnvelope, initial_mw::Real, ramp_up_rate::Real; interval_minutes::Real = 5.0,
    )
    envelope.ramp == :none && return Inf
    envelope.ramp == :from_minimum_load && return envelope.ramp_base + ramp_up_rate * envelope.ramp_minutes
    return Float64(initial_mw + ramp_up_rate * interval_minutes)
end


"""
    fast_start_ramp_exempt(state::NEMUnitState, fast_start::Bool) -> Bool

Whether a unit's energy ramp rows, and its joint energy and regulation ramping limits, are left out of NEMDE's
commitment run: it is fast-start and starts the interval in dispatch mode 0, 1 or 2.

# Arguments
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.
- `fast_start`: whether the unit's offer is fast-start in the interval ([`is_fast_start`](@ref)).

# Returns
`Bool`.
"""
function fast_start_ramp_exempt(state::NEMUnitState, fast_start::Bool)
    return fast_start && state.dispatch_mode in (0, 1, 2)
end
