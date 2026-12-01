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
