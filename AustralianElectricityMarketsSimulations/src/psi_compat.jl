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
    return Float64[v[6], v[7], v[8], v[9], v[10], v[11], v[12], v[13], v[14], v[15]]
end
function PSI._unwrap_for_param(::FCASRampingLimitParameter, v::NTuple{2, Float64}, _)
    return Float64[v[1], v[2]]
end

# An offer curve's band widths in MW, padded with zero-width bands to the band axis.
function _unwrap_band_widths(curve::IS.PiecewiseStepData, expected_axs, kind::AbstractString; require_zero_origin::Bool = false)
    x = PSY.get_x_coords(curve)
    require_zero_origin && !iszero(first(x)) &&
        throw(ArgumentError("$kind offer curves must start at 0 MW, got $(first(x))."))
    m = length(x) - 1
    n = length(only(expected_axs))
    m <= n || throw(ArgumentError("$kind offer has $m bands, more than the band axis' $n."))
    widths = zeros(Float64, n)
    for i in 1:m
        widths[i] = x[i + 1] - x[i]
    end
    return widths
end

function PSI._unwrap_for_param(::MNSPBandWidthParameter, curve::IS.PiecewiseStepData, expected_axs)
    return _unwrap_band_widths(curve, expected_axs, "MNSP")
end

# A starting flow of zero counts as leaving the from area, as in AEMO's dispatch.
function PSI._unwrap_for_param(::MNSPLossAreaParameter, initial_flow::Float64, _)
    return Float64(initial_flow >= 0.0)
end

function PSI._unwrap_for_param(::EnergyBandWidthParameter, curve::IS.PiecewiseStepData, expected_axs)
    return _unwrap_band_widths(curve, expected_axs, "energy"; require_zero_origin = true)
end


# The invariant objective expression of `container`, for adding many terms in place with
# `JuMP.add_to_expression!` instead of one `add_to_objective_invariant_expression!` call per term.
function _invariant_objective(container::PSI.OptimizationContainer)
    return PSI.get_invariant_terms(PSI.get_objective_expression(container))
end


# --- Wrappers around private PowerSimulations internals ---
# Every call into a private `PSI._*` helper goes through these wrappers so a PowerSimulations upgrade
# has a single audit surface.
_psi_get_ts_uuid(attributes, name::String) = PSI._get_ts_uuid(attributes, name)
_psi_get_time_series_name(param, component, model) = PSI._get_time_series_name(param, component, model)
_psi_to_is_interval(interval) = PSI._to_is_interval(interval)
_psi_set_parameter_at!(arr, jm, val, i, t) = PSI._set_parameter_at!(arr, jm, val, i, t)
_psi_set_multiplier_at!(arr, val, i) = PSI._set_multiplier_at!(arr, val, i)
_psi_set_param_value_at!(arr, val, i, t) = PSI._set_param_value_at!(arr, val, i, t)
_psi_unwrap_for_param(param, val, axes) = PSI._unwrap_for_param(param, val, axes)
function _psi_update_parameter_values!(array, param, attributes, target, model, input)
    return PSI._update_parameter_values!(array, param, attributes, target, model, input)
end
_psi_jump_model_filename() = PSI._JUMP_MODEL_FILENAME
function _psi_set_use_slacks!(network_model::PSI.NetworkModel, use_slacks::Bool)
    network_model.use_slacks = use_slacks
    return
end

# Float64 storage for the constraint-coefficient, constraint-bound, and variable-upper-bound parameters in every build
# mode. PSI's own method takes `T <: TimeSeriesParameter` and stores JuMP parameter variables for recurrent solves.
function PSI._add_param_container!(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, attribute::PSI.TimeSeriesAttributes{V},
        param_axs, multiplier_axs, additional_axs, time_steps::UnitRange{Int}; sparse = false,
    ) where {T <: AbstractNEMFloatTimeSeriesParameter, U <: PSY.Component, V <: PSY.TimeSeriesData}
    sparse && throw(ArgumentError("$T does not support sparse parameter containers"))
    param_array = fill!(
        JuMP.Containers.DenseAxisArray{Float64}(undef, param_axs, additional_axs..., time_steps),
        NaN,
    )
    multiplier_array = fill!(
        JuMP.Containers.DenseAxisArray{Float64}(undef, multiplier_axs, additional_axs..., time_steps),
        NaN,
    )
    param_container = PSI.ParameterContainer(attribute, param_array, multiplier_array)
    PSI._assign_container!(PSI.get_parameters(container), key, param_container)
    _clear_targets!(container, key)
    return param_container
end

# Float64 storage for the fast-start commitment target feedforward parameter (no JuMP parameter variables),
# mirroring PSI's `FixValueParameter` overload of `add_param_container!`.
function PSI.add_param_container!(
        container::PSI.OptimizationContainer,
        ::FastStartCommitmentTargetParameter,
        ::Type{U},
        source_key::V,
        axs...;
        sparse = false,
        meta = IS.Optimization.CONTAINER_KEY_EMPTY_META,
    ) where {U <: PSY.Component, V <: PSI.OptimizationContainerKey}
    param_key = PSI.ParameterKey(FastStartCommitmentTargetParameter, U, meta)
    attributes = PSI.VariableValueAttributes(source_key)
    return PSI._add_param_container!(container, param_key, attributes, Float64, axs...; sparse = sparse)
end


# --- Time-series parameters keyed by a meta and read from a named series ---

# `PSI.add_parameters!` reads the one series a device model names per parameter type and keys the container with the
# empty meta. This follows PSI's private `_add_time_series_parameters!` with both chosen by the caller, so one device
# type carries several parameters of one type. Devices without the series are left out of the container.
function _add_time_series_parameters!(
        container::PSI.OptimizationContainer, ::Type{T}, devices, model::PSI.DeviceModel{D, W};
        time_series_name::String, meta::String = IS.Optimization.CONTAINER_KEY_EMPTY_META,
    ) where {T <: PSI.TimeSeriesParameter, D <: PSY.Component, W <: PSI.AbstractDeviceFormulation}
    settings = PSI.get_settings(container)
    PSI.get_rebuild_model(settings) && PSI.has_container_key(container, T, D, meta) && return
    ts_type = PSI.get_default_time_series_type(container)
    ts_type <: Union{PSY.AbstractDeterministic, PSY.StaticTimeSeries} ||
        throw(ArgumentError("time-series parameters are not compatible with $ts_type"))
    interval = PSI.get_interval(settings)
    resolution = PSI.get_resolution(settings)

    names = String[]
    with_series = D[]
    uuids = String[]
    initial_values = Dict{String, AbstractArray}()
    for d in devices
        device = d::PSY.Component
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
        all(PSI._size_wrapper.(unwrapped) .== Ref(length.(additional_axes))) || throw(
            ArgumentError(
                "the values of \"$time_series_name\" do not match the additional axis lengths " *
                    "$(length.(additional_axes)) of $T",
            ),
        )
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


# --- Primal values cache and optimizer stats of a container ---

# The solved values of the variables keyed `key`: those kept before a pricing run, else the JuMP model's.
function _solved_values(container::PSI.OptimizationContainer, key::PSI.VariableKey)
    cached = container.primal_values_cache.variables_cache
    return haskey(cached, key) ? cached[key] : PSI.jump_value.(PSI.get_variable(container, key))
end

# The dispatch outcome of `container`'s last solve, held apart from the re-runs that follow it.
struct _DispatchOutcome
    variables::Dict{PSI.VariableKey, AbstractArray}
    expressions::Dict{PSI.ExpressionKey, AbstractArray}
    aux_variables::Dict{PSI.AuxVarKey, AbstractArray}
    duals::Dict{PSI.ConstraintKey, AbstractArray}
    stats::PSI.OptimizerStats
end

function _DispatchOutcome(container::PSI.OptimizationContainer)
    cache = container.primal_values_cache
    solved(cached, all) = isempty(cached) ? Dict(k => PSI.jump_value.(v) for (k, v) in all) : copy(cached)
    return _DispatchOutcome(
        solved(cache.variables_cache, PSI.get_variables(container)),
        solved(cache.expressions_cache, PSI.get_expressions(container)),
        Dict(k => deepcopy(v) for (k, v) in PSI.get_aux_variables(container)),
        Dict(k => deepcopy(v) for (k, v) in PSI.get_duals(container)),
        deepcopy(PSI.get_optimizer_stats(container)),
    )
end

# Puts the dispatch of `outcome` back as `container`'s solution, with its prices when `prices` is true. PSI writes
# results and simulation state from the primal cache whenever it holds values.
function _restore_dispatch!(container::PSI.OptimizationContainer, outcome::_DispatchOutcome; prices::Bool)
    _clear_primal_cache!(container)
    merge!(container.primal_values_cache.variables_cache, outcome.variables)
    merge!(container.primal_values_cache.expressions_cache, outcome.expressions)
    for (key, values) in outcome.aux_variables
        copyto!(PSI.get_aux_variables(container)[key].data, values.data)
    end
    if prices
        for (key, values) in outcome.duals
            copyto!(PSI.get_duals(container)[key].data, values.data)
        end
    end
    container.optimizer_stats = outcome.stats
    return
end

function _clear_primal_cache!(container::PSI.OptimizationContainer)
    empty!(container.primal_values_cache.variables_cache)
    empty!(container.primal_values_cache.expressions_cache)
    return
end
