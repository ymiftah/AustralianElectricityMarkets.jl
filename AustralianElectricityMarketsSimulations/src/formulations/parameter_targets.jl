# Targets per container and parameter key, held in `_RuntimeContainerState`.
function _targets(::Type{<:AbstractNEMConstraintCoefficientParameter}, container::PSI.OptimizationContainer, key::PSI.ParameterKey)
    return get!(() -> _CoefficientTarget[], _runtime_state(container).coefficient_targets, key)
end
function _targets(::Type{<:AbstractNEMConstraintBoundParameter}, container::PSI.OptimizationContainer, key::PSI.ParameterKey)
    return get!(() -> _BoundTarget[], _runtime_state(container).bound_targets, key)
end
function _targets(::Type{<:AbstractNEMVariableUpperBoundParameter}, container::PSI.OptimizationContainer, key::PSI.ParameterKey)
    return get!(() -> _UpperBoundTarget[], _runtime_state(container).upper_bound_targets, key)
end

function _clear_targets!(container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}) where {T <: AbstractNEMFloatTimeSeriesParameter, U}
    empty!(_targets(T, container, key))
    return
end

# Storage type of a time-series parameter: JuMP parameter variables for recurrent solves, `Float64` otherwise and for the float parameters.
function _parameter_eltype(container::PSI.OptimizationContainer, ::Type{T}) where {T <: PSI.TimeSeriesParameter}
    float = T <: AbstractNEMFloatTimeSeriesParameter || !PSI.built_for_recurrent_solves(container) || PSI.get_rebuild_model(PSI.get_settings(container))
    return float ? Float64 : JuMP.VariableRef
end

# Checks the parameter array of `key` and returns it with the rows of `name` and time step `t`.
function _target_rows(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, name::String, t::Int;
        expected_dims::Int = 2,
    ) where {T, U}
    if !(T <: AbstractNEMVariableUpperBoundParameter) && PSI.get_rebuild_model(PSI.get_settings(container))
        throw(
            ArgumentError("$T does not support models built with rebuild_model = true: its coefficients and bounds are set in place between steps."),
        )
    end
    param_container = PSI.get_parameter(container, key)
    param_array = PSI.get_parameter_array(param_container)
    (param_array isa JuMP.Containers.DenseAxisArray && ndims(param_array) == expected_dims) ||
        throw(ArgumentError("$T requires a dense $(expected_dims)D parameter array"))
    1 <= t <= size(param_array, expected_dims) ||
        throw(ArgumentError("Time step $t is outside the time steps of $T"))
    param_row = param_array.lookup[1][_psi_get_ts_uuid(PSI.get_attributes(param_container), name)]
    multiplier_row = PSI.get_multiplier_array(param_container).lookup[1][name]
    return param_container, param_row, multiplier_row
end

"""
    _add_coefficient_target!(container, key, name, t, constraint, variable, scale)

Register the coefficient of `variable` in `constraint` as driven by cell `(name, t)` of the
constraint-coefficient parameter under `key`, and set it to `scale * value * multiplier` from the
current parameter values. Each call adds a target, so repeated calls for one cell duplicate it.

# Arguments
  - `container::PSI.OptimizationContainer`: container holding the parameter.
  - `key::PSI.ParameterKey`: key of a parameter with `T <: AbstractNEMConstraintCoefficientParameter`.
  - `name::String`: component name on the parameter's first axis.
  - `t::Int`: time step.
  - `constraint::JuMP.ConstraintRef`: constraint whose coefficient is set.
  - `variable::JuMP.VariableRef`: variable whose coefficient is set.
  - `scale::Float64`: factor applied to the parameter value.

# Returns
`nothing`.
"""
function _add_coefficient_target!(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, name::String, t::Int,
        constraint::_CoeffCRef, variable::JuMP.VariableRef, scale::Float64,
    ) where {T <: AbstractNEMConstraintCoefficientParameter, U}
    param_container, param_row, multiplier_row = _target_rows(container, key, name, t)
    target = _CoefficientTarget(constraint, variable, scale, param_row, multiplier_row, t, NaN)
    push!(_targets(T, container, key), target)
    _apply_target!(PSI.get_parameter_array_data(param_container), PSI.get_multiplier_array_data(param_container), target)
    return
end

"""
    _add_bound_target!(container, key, name, t, constraint, active)

Register the interval bounds `active` of `constraint` as driven by cell `(name, t)` of the
constraint-bound parameter under `key`: the row is free where the parameter value times its multiplier
is zero and has bounds `active` elsewhere. Each call adds a target, so repeated calls for one cell duplicate it.

# Arguments
  - `container::PSI.OptimizationContainer`: container holding the parameter.
  - `key::PSI.ParameterKey`: key of a parameter with `T <: AbstractNEMConstraintBoundParameter`.
  - `name::String`: component name on the parameter's first axis.
  - `t::Int`: time step.
  - `constraint::JuMP.ConstraintRef`: constraint built as a `MOI.Interval` row.
  - `active::NTuple{2, Float64}`: lower and upper bound of the row when it is active.

# Returns
`nothing`.
"""
function _add_bound_target!(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, name::String, t::Int,
        constraint::_IntervalCRef, active::NTuple{2, Float64},
    ) where {T <: AbstractNEMConstraintBoundParameter, U}
    param_container, param_row, multiplier_row = _target_rows(container, key, name, t)
    target = _BoundTarget(constraint, active[1], active[2], param_row, multiplier_row, t, Int8(-1))
    push!(_targets(T, container, key), target)
    _apply_target!(PSI.get_parameter_array_data(param_container), PSI.get_multiplier_array_data(param_container), target)
    return
end

# Hoists per-key lookups once before registering upper-bound targets across a device's bands and time steps.
function _upper_bound_target_context(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U},
    ) where {T <: AbstractNEMVariableUpperBoundParameter, U}
    param_container = PSI.get_parameter(container, key)
    param_array = PSI.get_parameter_array(param_container)
    (param_array isa JuMP.Containers.DenseAxisArray && ndims(param_array) == 3) ||
        throw(ArgumentError("$T requires a dense 3D parameter array"))
    rebuild = PSI.get_rebuild_model(PSI.get_settings(container))
    targets = rebuild ? nothing : _targets(T, container, key)
    return (
        attributes = PSI.get_attributes(param_container),
        param_lookup = param_array.lookup[1],
        label_lookup = param_array.lookup[2],
        mult_lookup = PSI.get_multiplier_array(param_container).lookup[1],
        param_data = PSI.get_parameter_array_data(param_container)::Array{Float64, 3},
        mult_data = PSI.get_multiplier_array_data(param_container)::Array{Float64, 3},
        n_steps = size(param_array, 3),
        targets = targets,
    )
end

function _register_upper_bound_target!(
        ctx, param_row::Int, mult_row::Int, additional_index::Int, t::Int,
        variable::JuMP.VariableRef, scale::Float64,
    )
    1 <= t <= ctx.n_steps ||
        throw(ArgumentError("Time step $t is outside the time steps of variable upper-bound parameter"))
    if isnothing(ctx.targets)
        # Under `rebuild_model = true`, PSI updates `param_data` before rebuilding the JuMP model each step,
        # so registering a target would retain stale `VariableRef`s across rebuilds.
        bound = scale *
            ctx.param_data[param_row, additional_index, t] *
            ctx.mult_data[mult_row, additional_index, t]
        JuMP.set_upper_bound(variable, bound)
        return
    end
    target = _UpperBoundTarget(variable, scale, param_row, mult_row, additional_index, t, NaN)
    push!(ctx.targets, target)
    _apply_target!(ctx.param_data, ctx.mult_data, target)
    return
end

"""
    _add_upper_bound_target!(container, key, name, label, t, variable, scale)

Register the upper bound of `variable` as driven by cell `(name, label, t)` of the 3D variable-bound
parameter under `key`, setting it to `scale * value * multiplier` from the current parameter values.

# Returns
`nothing`.
"""
function _add_upper_bound_target!(
        container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}, name::String, label::String, t::Int,
        variable::JuMP.VariableRef, scale::Float64,
    ) where {T <: AbstractNEMVariableUpperBoundParameter, U}
    ctx = _upper_bound_target_context(container, key)
    param_row = ctx.param_lookup[_psi_get_ts_uuid(ctx.attributes, name)]
    mult_row = ctx.mult_lookup[name]
    additional_index = ctx.label_lookup[label]
    _register_upper_bound_target!(ctx, param_row, mult_row, additional_index, t, variable, scale)
    return
end

function _apply_target!(param::Matrix{Float64}, mult::Matrix{Float64}, target::_CoefficientTarget)
    value = target.scale * param[target.param_row, target.time_step] * mult[target.multiplier_row, target.time_step]
    value == target.last_value && return
    JuMP.set_normalized_coefficient(target.constraint, target.variable, value)
    target.last_value = value
    return
end

function _apply_target!(param::Matrix{Float64}, mult::Matrix{Float64}, target::_BoundTarget)
    value = param[target.param_row, target.time_step] * mult[target.multiplier_row, target.time_step]
    active = Int8(value != 0.0)
    active == target.last_active && return
    bounds = active == 0 ? JuMP.MOI.Interval(-Inf, Inf) : JuMP.MOI.Interval(target.active_lo, target.active_hi)
    JuMP.MOI.set(JuMP.owner_model(target.constraint), JuMP.MOI.ConstraintSet(), target.constraint, bounds)
    target.last_active = active
    return
end

function _apply_target!(param::Array{Float64, 3}, mult::Array{Float64, 3}, target::_UpperBoundTarget)
    bound = target.scale *
        param[target.param_row, target.additional_index, target.time_step] *
        mult[target.multiplier_row, target.additional_index, target.time_step]
    bound == target.last_bound && return
    JuMP.set_upper_bound(target.variable, bound)
    target.last_bound = bound
    return
end

# Applies every target of `key` to the current parameter values; a no-op for parameters without targets.
function _apply_targets!(container::PSI.OptimizationContainer, key::PSI.ParameterKey{T, U}) where {T, U}
    T <: AbstractNEMFloatTimeSeriesParameter || return
    param_container = PSI.get_parameter(container, key)
    param = PSI.get_parameter_array_data(param_container)
    mult = PSI.get_multiplier_array_data(param_container)
    for target in _targets(T, container, key)
        _apply_target!(param, mult, target)
    end
    return
end

function PSI.update_container_parameter_values!(
        container::PSI.OptimizationContainer, model::PSI.OperationModel,
        key::PSI.ParameterKey{T, U}, input::PSI.DatasetContainer{PSI.InMemoryDataset},
    ) where {T <: AbstractNEMFloatTimeSeriesParameter, U <: PSY.Device}
    param_container = PSI.get_parameter(container, key)
    _psi_update_parameter_values!(
        PSI.get_parameter_array(param_container), T(), PSI.get_attributes(param_container), U, model, input,
    )
    _apply_targets!(container, key)
    return
end
