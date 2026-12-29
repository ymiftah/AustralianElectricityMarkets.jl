# The observed starting state of each NEMDE unit and its fixed loading, read per interval.


"""
    has_fixed_load_bid(device) -> Bool

Whether `device` has an energy bid carrying a fixed loading on either side.

# Arguments
- `device`: the NEM device.

# Returns
`Bool`.
"""
function has_fixed_load_bid(device)
    cost = nem_offer_cost(device)
    isnothing(cost) && return false
    return any(b -> !isnothing(b.fixed_load), get_energy_bids(cost))
end


# Whether the build observes no dispatched state for `device` at each of `stamps`: the stamp is outside
# the device's registration span, where AEMO publishes no DISPATCHLOAD row, or the device is a pinned
# non-scheduled unit. A device without a registration is always observed.
function _unobserved_stamp_mask(device, stamps::AbstractVector{DateTime})
    n = length(stamps)
    is_non_scheduled(device) && return fill(true, n)
    unit = nem_unit_data(device)
    registration = isnothing(unit) ? nothing : unit.registration
    isnothing(registration) && return fill(false, n)
    return [!_is_registered(registration, t) for t in stamps]
end


"""
    observed_unit_states(device, stamps::AbstractVector{DateTime}) -> Vector{NEMUnitState}

Returns the starting [`NEMUnitState`](@ref) of `device` at each stamp of `stamps` from its
[`NEMObservedState`](@ref), applying [`fast_start_time_in_mode`](@ref) and
[`fast_start_reset_state`](@ref) where a finite dispatch mode is present. Unobserved stamps
(outside registration or pinned non-scheduled units) return `NEMUnitState(0.0, 0)`, and a first
registered interval after an unobserved stamp returns its observed output in mode `0`.

# Arguments
- `device`: the NEM device.
- `stamps`: consecutive interval start timestamps at the series resolution.

# Returns
A `Vector{NEMUnitState}` of the same length as `stamps`. Throws `ArgumentError` when `device` has
no observed state, or when a required dispatch mode or mode time is non-finite.
"""
function observed_unit_states(device, stamps::AbstractVector{DateTime})::Vector{NEMUnitState}
    observed = get_observed_state(device)
    initial = _values_on_grid(device, observed.initial_mw, stamps)
    mode = _values_on_grid(device, observed.dispatch_mode, stamps)
    mode_time = _values_on_grid(device, observed.dispatch_mode_time, stamps)
    profiles = _fast_start_profile_window(device, stamps)
    previous_target = _values_on_grid(device, observed.previous_target, stamps)
    max_avail = _fast_start_max_avail(device, stamps)
    unobserved = _unobserved_stamp_mask(device, stamps)
    previous = _unobserved_stamp_mask(device, stamps .- DISPATCH_INTERVAL)
    states = Vector{NEMUnitState}(undef, length(stamps))
    for i in eachindex(stamps)
        if isfinite(mode[i])
            m = Int(mode[i])
            time = fast_start_time_in_mode(m, mode_time[i], profiles[i])
            isfinite(time) || throw(
                ArgumentError(
                    "The dispatch mode time of \"$(PSY.get_name(device))\" at $(stamps[i]) is not finite in mode $m. " *
                        "Check that DISPATCHLOAD publishes DISPATCHMODETIME at the previous interval (t - 5 minutes).",
                ),
            )
            m, time = fast_start_reset_state(m, time, profiles[i], initial[i], previous_target[i], max_avail[i])
            states[i] = NEMUnitState(initial[i], m, time)
        elseif unobserved[i]
            states[i] = NEMUnitState(0.0, 0)
        elseif previous[i]
            states[i] = NEMUnitState(initial[i], 0)
        else
            t = stamps[i]
            throw(
                ArgumentError(
                    "The dispatch mode of \"$(PSY.get_name(device))\" at $(t) is not finite. " *
                        "Check that the unit has a DISPATCHLOAD row at the previous interval (t - 5 minutes), " *
                        "which holds its dispatch mode.",
                ),
            )
        end
    end
    return states
end


# The energy `MAXAVAIL` of the bid carrying `device`'s fast-start profile at each of `stamps`, `NaN` without one.
function _fast_start_max_avail(device, stamps::AbstractVector{DateTime})
    bid = _fast_start_bid(device)
    isnothing(bid) && return fill(NaN, length(stamps))
    return _values_on_grid(device, bid.max_avail, stamps)
end


# The starting output in MW at each of `stamps`, zero where the build does not observe the unit. It needs
# only the output, so a stamp with a non-finite dispatch mode still gives its observed output.
function _initial_mw_series(device, stamps::AbstractVector{DateTime})
    initial = _values_on_grid(device, get_observed_state(device).initial_mw, stamps)
    unobserved = _unobserved_stamp_mask(device, stamps)
    return [unobserved[i] ? 0.0 : initial[i] for i in eachindex(stamps)]
end


"""
    _fixed_load_step_series(device, stamps::AbstractVector{DateTime}; states) -> Vector{NamedTuple}

Computes the net-injection fixed-loading target (MW) and invocation flag of `device` at each
stamp of `stamps` from its energy bids and `states`. For a `PSY.Storage` device, the load side's
effective fixed loading is subtracted from the generation side's.

# Arguments
- `device`: the NEM device.
- `stamps`: consecutive interval start timestamps at the series resolution.
- `states`: vector of [`NEMUnitState`](@ref) values (for example from [`observed_unit_states`](@ref))
  aligned with `stamps`.

# Returns
A `Vector` of `(; target, invoked)` named tuples of the same length as `stamps`.
"""
function _fixed_load_step_series(device, stamps::AbstractVector{DateTime}; states)
    gens = _energy_bid_values(device, OfferSide.GEN, :fixed_load, stamps)
    loads = _energy_bid_values(device, OfferSide.LOAD, :fixed_load, stamps)
    storage = device isa PSY.Storage
    return _fixed_load_step_at.(gens, loads, states, storage)
end


# The fixed-loading target (MW, net injection axis) and invocation of one interval from each side's raw loading.
function _fixed_load_step_at(gen::Real, load::Real, state::NEMUnitState, storage::Bool)
    target = if storage
        effective_fixed_load(gen, state) - effective_fixed_load(load, state)
    else
        effective_fixed_load(gen, state) + effective_fixed_load(load, state)
    end
    return (; target, invoked = fixed_load_invoked(gen, state) || fixed_load_invoked(load, state))
end


# The observed states of `device` on `grid`, read once per device when `observed_cache` is given.
function _cached_observed_states(device, grid, observed_cache::Union{Nothing, Dict{Base.UUID, Vector{NEMUnitState}}})
    isnothing(observed_cache) && return observed_unit_states(device, grid)
    return get!(observed_cache, IS.get_uuid(device)) do
        return observed_unit_states(device, grid)
    end
end

"""
    _set_observed_state_inputs!(sys::PSY.System, grid = _nemde_grid(sys); observed_cache = nothing) -> Nothing

Attaches the [`NEM_STATE_INPUT_SERIES`](@ref) time series on `grid` to each NEM dispatch device
of `sys` with a time-series observed starting output: `initial_mw` (MW), plus per-unit
`fixed_load` and `fixed_load_invoked` when the device carries a fixed-loading bid.

# Arguments
- `sys`: the `System` to update.
- `grid`: the shared single-time-series timestamps; read from `sys` by default.
- `observed_cache`: an optional per-device store of observed states shared with the other input writers.

# Returns
`nothing`.
"""
function _set_observed_state_inputs!(sys::PSY.System, grid = _nemde_grid(sys); observed_cache = nothing)
    base = PSY.get_base_power(sys)
    stamps = collect(grid)
    res = step(grid)
    _foreach_nem_dispatch_device(sys) do device
        observed = get_observed_state(device)
        observed.initial_mw isa IS.StaticTimeSeriesKey || return
        initial = _initial_mw_series(device, grid)
        PSY.add_time_series!(sys, device, single_series(NEM_STATE_INPUT_SERIES.initial_mw, stamps, initial, res))
        has_fixed_load_bid(device) || return
        states = _cached_observed_states(device, grid, observed_cache)
        steps = _fixed_load_step_series(device, grid; states)
        fixed = [s.target / base for s in steps]
        invoked = [s.invoked ? 1.0 : 0.0 for s in steps]
        PSY.add_time_series!(sys, device, single_series(NEM_STATE_INPUT_SERIES.fixed_load, stamps, fixed, res))
        PSY.add_time_series!(sys, device, single_series(NEM_STATE_INPUT_SERIES.fixed_load_invoked, stamps, invoked, res))
        return
    end
    return
end
