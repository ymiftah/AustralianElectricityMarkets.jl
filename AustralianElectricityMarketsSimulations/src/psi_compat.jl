# Every override of, and call into, a private PowerSimulations.jl internal. Re-check this file
# whenever the PowerSimulations version changes.

# The service models of this package, none of which folds anything into device models or carries
# initial-condition state.
const _NEM_SERVICE_MODELS = Union{
    PSI.ServiceModel{GenericConstraint, LinearFactorLimit},
    PSI.ServiceModel{FCASService, FCASMarket},
    PSI.ServiceModel{EnergyTieBreak, TieBreakMarket},
}


"""
    PSI._modify_device_model!(devices_template, service_model::_NEM_SERVICE_MODELS, contributing_devices)

No-op override of `PowerSimulations._modify_device_model!` for [`LinearFactorLimit`](@ref),
[`FCASMarket`](@ref) and [`TieBreakMarket`](@ref).

# Returns
`nothing`.
"""
function PSI._modify_device_model!(::Dict{Symbol, PSI.DeviceModel}, ::_NEM_SERVICE_MODELS, ::Vector)
    return nothing
end


"""
    PSI.get_initial_conditions_service_model(model, service_model::_NEM_SERVICE_MODELS)

Returns a default `PSI.ServiceModel` for [`GenericConstraint`](@ref), [`FCASService`](@ref) and
[`EnergyTieBreak`](@ref) service models.

# Returns
A `PSI.ServiceModel` with the same service and formulation types and default settings.
"""
function PSI.get_initial_conditions_service_model(::PSI.OperationModel, service_model::_NEM_SERVICE_MODELS)
    return PSI.ServiceModel(PSI.get_component_type(service_model), PSI.get_formulation(service_model))
end


# --- Parameter element unwrapping for AEMSim's structured series ---

# An FCAS effective offer `(max_avail, enablement_min, enablement_max, upper_slope, lower_slope,
# band widths...)` split across its parameters.
function PSI._unwrap_for_param(::FCASOfferLimitParameter, v::NTuple{15, Float64}, _)
    return [v[1], v[2], v[3]]
end
function PSI._unwrap_for_param(::FCASUpperSlopeParameter, v::NTuple{15, Float64}, _)
    return v[4]
end
function PSI._unwrap_for_param(::FCASLowerSlopeParameter, v::NTuple{15, Float64}, _)
    return v[5]
end
function PSI._unwrap_for_param(::FCASBandWidthParameter, v::NTuple{15, Float64}, _)
    return collect(v[6:15])
end
function PSI._unwrap_for_param(::FCASRampingLimitParameter, v::NTuple{2, Float64}, _)
    return [v[1], v[2]]
end

# An offer curve's band widths in MW, padded with zero-width bands to the band axis.
function PSI._unwrap_for_param(::MNSPBandWidthParameter, curve::IS.PiecewiseStepData, expected_axs)
    widths = diff(PSY.get_x_coords(curve))
    n = length(only(expected_axs))
    length(widths) <= n || throw(ArgumentError("MNSP offer has $(length(widths)) bands, more than the band axis' $n."))
    return vcat(widths, zeros(n - length(widths)))
end

# An offer curve's band widths in MW, padded with zero-width bands to the band axis.
function PSI._unwrap_for_param(::EnergyBandWidthParameter, curve::IS.PiecewiseStepData, expected_axs)
    x = PSY.get_x_coords(curve)
    iszero(first(x)) || throw(ArgumentError("energy offer curves must start at 0 MW, got $(first(x))."))
    widths = diff(x)
    n = length(only(expected_axs))
    length(widths) <= n || throw(ArgumentError("energy offer has $(length(widths)) bands, more than the band axis' $n."))
    return vcat(widths, zeros(n - length(widths)))
end


# The invariant objective expression of `container`, for adding many terms in place with
# `JuMP.add_to_expression!` instead of one `add_to_objective_invariant_expression!` call per term.
function _invariant_objective(container::PSI.OptimizationContainer)
    return PSI.get_invariant_terms(PSI.get_objective_expression(container))
end


# The shared generic constraint containers (`formulations/generic_constraints.jl`) call these private PSI
# internals: `_get_time_series_name`, `_to_is_interval`, `_set_parameter_at!`, `_set_multiplier_at!` and
# `_update_parameter_values!`. The float parameter containers call `_add_param_container!` (below), `_get_ts_uuid`,
# `ParameterContainer` and `_assign_container!` (`formulations/parameter_targets.jl`).

# The fast-start runs (`formulations/fast_start.jl`) call the private `_update_parameter_values!` to read the
# commitment run's targets into the dispatch run's `FixValueParameter`, and override `update_parameter_values!` for
# that parameter, whose stock update asserts that it fixes a variable. They also extend the interface method
# `get_parameter_multiplier` for the `FixValueParameter` of a NEM dispatch device.

# Float64 storage for the constraint-coefficient and constraint-bound parameters in every build mode. PSI's own
# method takes `T <: TimeSeriesParameter` and stores JuMP parameter variables for recurrent solves; this one is more specific.
function PSI._add_param_container!(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, attribute::PSI.TimeSeriesAttributes{V},
        param_axs, multiplier_axs, additional_axs, time_steps::UnitRange{Int}; sparse = false,
    ) where {T <: NEMFloatTimeSeriesParameter, U <: PSY.Component, V <: PSY.TimeSeriesData}
    sparse && error("$T does not support sparse parameter containers")
    param_array = JuMP.Containers.DenseAxisArray{Float64}(undef, param_axs, additional_axs..., time_steps)
    multiplier_array = fill!(JuMP.Containers.DenseAxisArray{Float64}(undef, multiplier_axs, additional_axs..., time_steps), NaN)
    param_container = PSI.ParameterContainer(attribute, param_array, multiplier_array)
    PSI._assign_container!(PSI.get_parameters(container), key, param_container)
    _clear_targets!(container, key)
    return param_container
end


# --- Time-series parameters keyed by a meta and read from a named series ---

# `PSI.add_parameters!` reads the one series a device model names per parameter type and keys the container with the
# empty meta. This follows PSI's private `_add_time_series_parameters!` with both chosen by the caller, so one device
# type carries several parameters of one type. Devices without the series are left out of the container.
function _add_time_series_parameters!(
        container::PSI.OptimizationContainer, ::Type{T}, devices, model::PSI.DeviceModel{D, W};
        time_series_name::String, meta::String = PSI.ISOPT.CONTAINER_KEY_EMPTY_META,
    ) where {T <: PSI.TimeSeriesParameter, D <: PSY.Component, W <: PSI.AbstractDeviceFormulation}
    settings = PSI.get_settings(container)
    PSI.get_rebuild_model(settings) && PSI.has_container_key(container, T, D, meta) && return
    ts_type = PSI.get_default_time_series_type(container)
    ts_type <: Union{PSY.AbstractDeterministic, PSY.StaticTimeSeries} ||
        error("time-series parameters are not compatible with $ts_type")
    interval = PSI.get_interval(settings)
    resolution = PSI.get_resolution(settings)

    names = String[]
    with_series = D[]
    uuids = String[]
    initial_values = Dict{String, AbstractArray}()
    for device in devices
        PSY.has_time_series(device, ts_type, time_series_name) || continue
        uuid = string(
            IS.get_time_series_uuid(
                ts_type, device, time_series_name;
                resolution = PSI._to_is_resolution(resolution), interval = PSI._to_is_interval(interval),
            ),
        )
        push!(names, PSY.get_name(device))
        push!(with_series, device)
        push!(uuids, uuid)
        haskey(initial_values, uuid) && continue
        initial_values[uuid] =
            PSI.get_time_series_initial_values!(container, ts_type, device, time_series_name; interval, resolution)
    end
    isempty(names) && return

    param = T()
    time_steps = PSI.get_time_steps(container)
    additional_axes = PSI.calc_additional_axes(container, param, with_series, model)
    # The first axis follows the iteration order of `initial_values`, which the fill loop below repeats.
    param_container = PSI.add_param_container!(
        container, param, D, ts_type, time_series_name, collect(keys(initial_values)), names, additional_axes, time_steps; meta,
    )
    attributes = PSI.get_attributes(param_container)
    PSI.set_subsystem!(attributes, PSI.get_subsystem(model))

    jump_model = PSI.get_jump_model(container)
    values = PSI.get_parameter_array_data(param_container)
    for (i, raw) in enumerate(Base.values(initial_values))
        unwrapped = PSI._unwrap_for_param.(Ref(param), raw, Ref(additional_axes))
        all(PSI._size_wrapper.(unwrapped) .== Ref(length.(additional_axes))) ||
            error("the values of \"$time_series_name\" do not match the additional axis lengths $(length.(additional_axes)) of $T")
        for t in time_steps
            PSI._set_parameter_at!(values, jump_model, unwrapped[t], i, t)
        end
    end

    multipliers = PSI.get_multiplier_array_data(param_container)
    for (i, device) in enumerate(with_series)
        PSI._set_multiplier_at!(multipliers, Float64(PSI.get_multiplier_value(param, device, W())), i)
        PSI.add_component_name!(attributes, names[i], uuids[i])
    end
    return
end
