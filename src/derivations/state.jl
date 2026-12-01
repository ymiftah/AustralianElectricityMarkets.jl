"""
    in_fast_start_profile(state::NEMUnitState) -> Bool

Whether the unit is in the part of its fast-start inflexibility profile that fixes its dispatch,
modes 1 (synchronising) and 2 (start-up). Modes 3 and 4 may generate above the profile and mode 0 is
offline.

# Arguments
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
`Bool`.
"""
function in_fast_start_profile(state::NEMUnitState)
    return state.dispatch_mode in (1, 2)
end


"""
    fixed_load_invoked(fixed_load, state::NEMUnitState) -> Bool

Whether a fixed loading applies in the interval: `fixed_load` is finite and positive and the unit
is not in its fast-start profile ([`in_fast_start_profile`](@ref)).

# Arguments
- `fixed_load`: the energy bid's `FIXEDLOAD` at the interval, MW, `NaN` where unpublished.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
`Bool`.
"""
function fixed_load_invoked(fixed_load::Real, state::NEMUnitState)
    return isfinite(fixed_load) && fixed_load > 0.0 && !in_fast_start_profile(state)
end


"""
    effective_fixed_load(fixed_load, state::NEMUnitState) -> Float64

The fixed-loading target of one bid side in the interval in MW: `fixed_load` when
[`fixed_load_invoked`](@ref) holds, and `0.0` otherwise.

# Arguments
- `fixed_load`: the energy bid's `FIXEDLOAD` at the interval, MW, `NaN` where unpublished.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
A `Float64` in MW.
"""
function effective_fixed_load(fixed_load::Real, state::NEMUnitState)
    return fixed_load_invoked(fixed_load, state) ? Float64(fixed_load) : 0.0
end


"""
    fcas_state_stranded_ok(trap::FCASTrapezium, state::NEMUnitState, storage::Bool) -> Bool

Whether the unit's starting output lies within the enablement span of `trap` (AEMO *FCAS Model
in NEMDE* §5). Returns `false` when `state.initial_mw` is `NaN`.

# Arguments
- `trap`: the FCAS trapezium.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.
- `storage`: whether the device is a `PowerSystems.Storage`; uses net `initial_mw` when `true`
  and `max(initial_mw, 0.0)` otherwise.

# Returns
`Bool`.
"""
function fcas_state_stranded_ok(trap::FCASTrapezium, state::NEMUnitState, storage::Bool)
    point = storage ? state.initial_mw : max(state.initial_mw, 0.0)
    return get_enablement_min(trap) <= point <= get_enablement_max(trap)
end


"""
    fcas_both_sides_stranded_ok(gen_trap, load_trap, gen_ok, load_ok, state::NEMUnitState) -> (Bool, Bool)

Evaluates AEMO *FCAS Model in NEMDE* §5's stranded pre-condition for a bidirectional unit's
regulation offers. When both `gen_ok` and `load_ok` hold, checks `state.initial_mw` against the
combined span `[load_trap.enablement_min, gen_trap.enablement_max]`; otherwise checks each
passing side against its own enablement span.

# Arguments
- `gen_trap`, `load_trap`: the generation-side and load-side FCAS trapeziums.
- `gen_ok`, `load_ok`: whether each side passes its other enablement pre-conditions.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
`(gen_enabled, load_enabled)` as `Bool`s (`(false, false)` when `state.initial_mw` is `NaN`).
"""
function fcas_both_sides_stranded_ok(
        gen_trap::FCASTrapezium, load_trap::FCASTrapezium, gen_ok::Bool, load_ok::Bool, state::NEMUnitState,
    )
    mw = state.initial_mw
    combined = get_enablement_min(load_trap) <= mw <= get_enablement_max(gen_trap)
    gen_ok && load_ok && return (combined, combined)
    within(trap) = get_enablement_min(trap) <= mw <= get_enablement_max(trap)
    return (gen_ok && within(gen_trap), load_ok && within(load_trap))
end


"""
    fcas_ramping_active(capability, state::NEMUnitState) -> Bool

Whether a regulation market's joint ramping limit is active: `capability` is finite and non-zero,
and `state.initial_mw` is not `NaN`.

# Arguments
- `capability`: the AGC ramping capability over the interval, `0.0` where absent.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
`Bool`.
"""
function fcas_ramping_active(capability::Real, state::NEMUnitState)
    return isfinite(capability) && !iszero(capability) && !isnan(state.initial_mw)
end


"""
    fcas_ramping_limit(capability, upper::Bool, state::NEMUnitState) -> Float64

The joint energy and regulation ramping limit in the units of `state.initial_mw`:
`state.initial_mw + capability` when `upper` is `true`, and `state.initial_mw - capability`
otherwise.

# Arguments
- `capability`: the AGC ramping capability over the interval, in the units of `state.initial_mw`.
- `upper`: whether to compute the upper (`+`) or lower (`-`) limit.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
A `Float64`.
"""
function fcas_ramping_limit(capability::Real, upper::Bool, state::NEMUnitState)
    return upper ? state.initial_mw + capability : state.initial_mw - capability
end


"""
    composite_ramp_rates(gen_up, gen_down, load_up, load_down, period_minutes, state::NEMUnitState) -> (Float64, Float64)

Computes the net-generation `(up, down)` ramp rates in MW/min over `period_minutes` from
generation-side and load-side bid rates, blending the two sides when the unit crosses zero within
the interval. When only one side is present (the other's rates are `NaN`), returns
`(gen_up, gen_down)` for generation-only or `(load_down, load_up)` for load-only.

# Arguments
- `gen_up`, `gen_down`: the generation bid's `ROCUP` and `ROCDOWN`, MW/min, `NaN` when absent.
- `load_up`, `load_down`: the load bid's `ROCUP` and `ROCDOWN`, MW/min, `NaN` when absent.
- `period_minutes`: the interval length in minutes.
- `state`: the [`NEMUnitState`](@ref) at the start of the interval.

# Returns
`(up, down)` as `Float64`s in MW/min on the net-generation axis.
"""
function composite_ramp_rates(
        gen_up::Real, gen_down::Real, load_up::Real, load_down::Real, period_minutes::Real,
        state::NEMUnitState,
    )
    has_gen = !isnan(gen_up) || !isnan(gen_down)
    has_load = !isnan(load_up) || !isnan(load_down)
    up = if !has_load
        Float64(gen_up)
    elseif !has_gen
        Float64(load_down)
    else
        _composite_up_ramp(state.initial_mw, gen_up, load_down, period_minutes)
    end
    down = if !has_load
        Float64(gen_down)
    elseif !has_gen
        Float64(load_up)
    else
        _composite_down_ramp(state.initial_mw, gen_down, load_up, period_minutes)
    end
    return (up, down)
end


# The composite increase: the generation rate from a non-negative start, zero when the load side
# cannot ramp down, the load rate when it reaches zero only past the interval, else the blend.
function _composite_up_ramp(initial_mw::Real, gen_up::Real, load_down::Real, period::Real)
    initial_mw >= 0 && return Float64(gen_up)
    iszero(load_down) && return 0.0
    abs(initial_mw / load_down) >= period && return Float64(load_down)
    return ((period - abs(initial_mw / load_down)) * gen_up - initial_mw) / period
end


# The composite decrease: the load rate from a non-positive start, zero when the generation side
# cannot ramp down, the generation rate when it reaches zero only past the interval, else the blend.
function _composite_down_ramp(initial_mw::Real, gen_down::Real, load_up::Real, period::Real)
    initial_mw <= 0 && return Float64(load_up)
    iszero(gen_down) && return 0.0
    abs(initial_mw / gen_down) >= period && return Float64(gen_down)
    return ((period - abs(initial_mw / gen_down)) * load_up + initial_mw) / period
end


"""
    mnsp_fixed_load(raw::Float64) -> NTuple{2, Float64}

The fixed-loading value and invocation flag of an MNSP link direction in one interval, from the bid's
`FIXEDLOAD` in MW: `(0.0, 0.0)` where AEMO publishes NULL (`NaN`), otherwise `(raw, 1.0)`.

# Arguments
- `raw`: the bid's `FIXEDLOAD` at the interval, MW, `NaN` where unpublished.

# Returns
`(value, invoked)`: the loading in MW and the invocation flag.
"""
function mnsp_fixed_load(raw::Float64)::NTuple{2, Float64}
    isnan(raw) && return (0.0, 0.0)
    return (raw, 1.0)
end
