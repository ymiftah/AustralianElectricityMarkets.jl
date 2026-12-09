# The NEMDE input stage: each family's writer is called from `set_nemde_inputs!` in a fixed order.
include("nemde_inputs/common.jl")
include("nemde_inputs/energy_offers.jl")
include("nemde_inputs/dispatch_limits.jl")
include("nemde_inputs/state_inputs.jl")
include("nemde_inputs/fast_start.jl")
include("nemde_inputs/fcas_effective.jl")
include("nemde_inputs/tie_break.jl")
include("nemde_inputs/loss_demand.jl")
include("nemde_inputs/constraints.jl")
include("nemde_inputs/prices.jl")
include("nemde_inputs/availability.jl")
include("nemde_inputs/closed_loop.jl")


"""
    _set_mnsp_fixed_loads!(sys::PSY.System, grid = _nemde_grid(sys)) -> Nothing

Adds, for each MNSP link direction of `sys` with a bid, the four series named by
[`NEM_MNSP_FIXED_LOAD_SERIES`](@ref): the loading in MW given by [`mnsp_fixed_load`](@ref) and its
invocation flag, on `grid`. A bid without a fixed loading writes zeros.

# Arguments
- `sys`: the system whose MNSP bids [`nem_system`](@ref) attached.
- `grid`: the timestamps the single time series of `sys` share; read from `sys` by default.

# Returns
`nothing`.
"""
function _set_mnsp_fixed_loads!(sys::PSY.System, grid = _nemde_grid(sys))
    stamps = collect(grid)
    for device in PSY.get_components(PSY.AreaInterchange, sys)
        for direction in (MNSPDirection.FORWARD, MNSPDirection.REVERSE)
            bid = mnsp_bid(device, direction)
            isnothing(bid) && continue
            loads = mnsp_fixed_load.(_values_on_grid(device, bid.fixed_load, grid))
            for (kind, data) in ((:value, first.(loads)), (:invoked, last.(loads)))
                name = _mnsp_fixed_load_series_name(direction, kind)
                PSY.add_time_series!(sys, device, single_series(name, stamps, data, step(grid)))
            end
        end
    end
    return
end


"""
    _set_nemde_forecasts!(sys::PSY.System) -> Nothing

Transforms the single time series of `sys` into single-interval five-minute forecast windows at
[`DISPATCH_INTERVAL`](@ref) resolution.

# Arguments
- `sys`: the `System` to transform, whose single time series hold every stamp of its half-open
  `date_range` (excluding the exclusive end stamp).

# Returns
`nothing`.
"""
function _set_nemde_forecasts!(sys::PSY.System)
    PSY.transform_single_time_series!(sys, DISPATCH_INTERVAL, DISPATCH_INTERVAL)
    return
end


"""
    dispatch_intervals(sys::PSY.System) -> Vector{DateTime}

The interval-ending stamps of the dispatch intervals of `sys`: the initial times of its forecast windows
without the last one, five minutes apart.

# Arguments
- `sys`: the system built by [`nem_system`](@ref).

# Returns
A `Vector{DateTime}` of the dispatch intervals. Throws `ArgumentError` when `sys` has no forecasts.
"""
function dispatch_intervals(sys::PSY.System)
    PSY.get_time_series_counts(sys).forecast_count > 0 || throw(
        ArgumentError("dispatch_intervals: the system has no forecasts; build it with nem_system(db, NEMDEConfiguration(); date_range)."),
    )
    return collect(PSY.get_forecast_initial_times(sys)[1:(end - 1)])
end


# Single-time-series NEMDE input writers, safe to run inside a single `PSY.begin_time_series_update` transaction.
function _set_nemde_single_time_series!(sys::PSY.System)
    _check_nemde_resolution(sys)
    _check_fcas_bid_sides(sys)
    grid = _nemde_grid(sys)
    observed_cache = Dict{Base.UUID, Vector{NEMUnitState}}()
    _set_referred_energy_offers!(sys, grid)
    _set_mnsp_fixed_loads!(sys, grid)
    _set_dispatch_limits!(sys, grid)
    _set_observed_state_inputs!(sys, grid; observed_cache)
    _set_fast_start_inputs!(sys, grid; observed_cache)
    index = _contributing_device_index(sys)
    _set_fcas_effective_offers!(sys, grid; index, observed_cache)
    _set_tie_break!(sys, grid)
    _set_loss_demand_coefficients!(sys, grid)
    _set_constraint_availability!(sys; index)
    _set_band_prices!(sys, grid)
    return
end


"""
    set_nemde_inputs!(sys::PSY.System) -> Nothing

Derives and attaches the NEMDE input time series, tie-break service, constraint availability,
bid band prices, five-minute forecast windows, and availability fingerprint on `sys`.
Intended to run once as the final stage of system assembly ([`nem_system`](@ref) runs the same
stages itself); calling it again on a `System` that already holds derived series or
forecasts replaces the derived series and forecasts.

# Arguments
- `sys`: the `PowerSystems.System` carrying raw NEM offers, telemetry, observed state, and constraints.

# Returns
`nothing`. Throws `ArgumentError` when a single time series of `sys` is not at the dispatch interval.
"""
function set_nemde_inputs!(sys::PSY.System)
    _set_nemde_single_time_series!(sys)
    _set_nemde_forecasts!(sys)
    _set_nemde_availability!(sys)
    return
end
