# Sets runchecks without the Info line PowerSystems logs on each call.
function _set_runchecks_quietly!(sys::PSY.System, value::Bool)
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        PSY.set_runchecks!(sys, value)
    end
    return
end

# Adds a NEM service whose type has no PowerSystems validation entry, without the per-component
# "does not exist in validation configuration" warning; runchecks is restored afterwards.
function _add_nem_service!(sys::PSY.System, service::PSY.Service, devices)
    runchecks = PSY.get_runchecks(sys)
    _set_runchecks_quietly!(sys, false)
    try
        PSY.add_service!(sys, service, devices)
    finally
        _set_runchecks_quietly!(sys, runchecks)
    end
    return
end


function table_requirements(configuration::NetworkConfiguration)
    throw(ArgumentError("table_requirements is not implemented for $(typeof(configuration))"))
end


"""
    nem_system(db, network_configuration; date_range, kwargs...)

Builds a regional NEM system from cached market data according to `network_configuration`.

# Arguments
- `db`: an `AEMDB` connection.
- `network_configuration`: a [`RegionalNetworkConfiguration`](@ref) or
  [`NEMDEConfiguration`](@ref).
- `date_range`: half-open range of interval-ending stamps over which units and interconnectors are
  resolved.
- `kwargs`: configuration-specific options and `PowerSystems.System` storage keywords.

# Returns
A `PowerSystems.System` populated according to `network_configuration`.

# Example
```julia
sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2))
```
"""
function nem_system(db, network_configuration::NetworkConfiguration; kwargs...)
    throw(ArgumentError("nem_system is not implemented for $(typeof(network_configuration))"))
end

"""
    _dispatch_grid(date_range, resolution = step(date_range)) -> Vector{DateTime}

The interval-ending stamps the run setters write: from the first stamp of `date_range` up to its
last stamp less `resolution`, the exclusive end of the range.
"""
function _dispatch_grid(date_range, resolution = step(date_range))
    return collect(DateTime(first(date_range)):resolution:(DateTime(last(date_range)) - resolution))
end


"""
    single_series(name, start_date, values, resolution; kwargs...) -> SingleTimeSeries

Builds a `SingleTimeSeries` named `name` holding `values`, one per interval of `resolution`
starting at `start_date`.

# Arguments
- `name`: The series name.
- `start_date`: The timestamp of the first value.
- `values`: The per-interval values, one element per interval.
- `resolution`: The spacing between consecutive timestamps.
- `kwargs`: Passed to `SingleTimeSeries`, e.g. `scaling_factor_multiplier`.

# Returns
A `SingleTimeSeries`.
"""
function single_series(name::AbstractString, start_date, values, resolution; kwargs...)
    timestamps = collect(range(start_date; step = resolution, length = length(values)))
    return single_series(name, timestamps, values, resolution; kwargs...)
end

function single_series(name::AbstractString, timestamps::AbstractVector, values, resolution; kwargs...)
    if length(timestamps) == 1
        # InfrastructureSystems rejects 1-point SingleTimeSeries; duplicate the sole point one step ahead.
        timestamps = [timestamps[1], timestamps[1] + resolution]
        values = [values[1], values[1]]
    end
    return SingleTimeSeries(; name = name, data = TimeArray(timestamps, values), resolution = resolution, kwargs...)
end


"""
    single_series(name, timestamps, values; kwargs...) -> SingleTimeSeries

Builds a `SingleTimeSeries` named `name` holding `values` on `timestamps`, its resolution inferred
from their spacing.

# Arguments
- `name`: The series name.
- `timestamps`: One timestamp per value.
- `values`: The values.
- `kwargs`: Passed to `SingleTimeSeries`, e.g. `scaling_factor_multiplier`.

# Returns
A `SingleTimeSeries`.
"""
function single_series(name::AbstractString, timestamps::AbstractVector, values; kwargs...)
    return SingleTimeSeries(; name = name, data = TimeArray(timestamps, values), kwargs...)
end


"""
    remove_single_series!(sys, component, name)

Removes `component`'s `SingleTimeSeries` named `name` from `sys`, if it has one.

# Arguments
- `sys`: The `System` holding `component`.
- `component`: The component.
- `name`: The series name.

# Returns
`nothing`.
"""
function remove_single_series!(sys::PSY.System, component, name::AbstractString)
    has_time_series(component, SingleTimeSeries, name) && remove_time_series!(sys, SingleTimeSeries, component, name)
    return
end


"""
    replace_single_series!(sys, component, ts::SingleTimeSeries)

Attaches `ts` to `component`, first removing an existing `SingleTimeSeries` of the same name.

# Arguments
- `sys`: The `System` holding `component`.
- `component`: The component.
- `ts`: The series to attach.

# Returns
The `StaticTimeSeriesKey` of the attached series.
"""
function replace_single_series!(sys::PSY.System, component, ts::SingleTimeSeries)
    remove_single_series!(sys, component, get_name(ts))
    return add_time_series!(sys, component, ts)::IS.StaticTimeSeriesKey
end


"""
    _is_registered(registration::NEMRegistration, t) -> Bool

Whether the unit is registered at the interval-ending stamp `t`, that is `registered_from < t <=
registered_until`.
"""
function _is_registered(registration::NEMRegistration, t)
    return registration.registered_from < t <= registration.registered_until
end
