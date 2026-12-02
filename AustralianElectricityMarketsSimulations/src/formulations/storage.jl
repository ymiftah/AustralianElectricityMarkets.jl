#! format: off
PSI.get_variable_binary(::PSI.ActivePowerOutVariable, ::Type{<:PSY.Storage}, ::AbstractNEMDispatch) = false

PSI.get_variable_binary(::PSI.ActivePowerInVariable, ::Type{<:PSY.Storage}, ::AbstractNEMDispatch) = false

PSI.get_variable_multiplier(::PSI.ActivePowerOutVariable, ::Type{<:PSY.Storage}, ::AbstractNEMDispatch) = 1.0

PSI.get_variable_multiplier(::PSI.ActivePowerInVariable, ::Type{<:PSY.Storage}, ::AbstractNEMDispatch) = -1.0

PSI.get_variable_lower_bound(::PSI.ActivePowerOutVariable, ::PSY.Storage, ::AbstractNEMDispatch) = 0.0

PSI.get_variable_lower_bound(::PSI.ActivePowerInVariable, ::PSY.Storage, ::AbstractNEMDispatch) = 0.0

PSI.get_variable_upper_bound(::PSI.ActivePowerOutVariable, ::PSY.Storage, ::AbstractNEMDispatch) = nothing

PSI.get_variable_upper_bound(::PSI.ActivePowerInVariable, ::PSY.Storage, ::AbstractNEMDispatch) = nothing

# The energy bid MAXAVAIL series are stored in MW.
PSI.get_multiplier_value(::PSI.ActivePowerOutTimeSeriesParameter, d::PSY.Storage, ::AbstractNEMDispatch) = 1 / PSY.get_system_base_power(d)

PSI.get_multiplier_value(::PSI.ActivePowerInTimeSeriesParameter, d::PSY.Storage, ::AbstractNEMDispatch) = 1 / PSY.get_system_base_power(d)

#! format: on

"""
    PSI.get_default_time_series_names(::Type{<:PSY.Storage}, ::Type{<:AbstractNEMDispatch})

Returns the default time-series names for [`RampRateTimeSeriesParameter`](@ref),
`PowerSimulations.ActivePowerOutTimeSeriesParameter`, and
`PowerSimulations.ActivePowerInTimeSeriesParameter` for `PowerSystems.Storage` under
[`AbstractNEMDispatch`](@ref).

# Returns
A `Dict{Type{<:PSI.TimeSeriesParameter}, String}` mapping parameter types to series names.
"""
function PSI.get_default_time_series_names(
        ::Type{<:PSY.Storage},
        ::Type{<:AbstractNEMDispatch},
    )
    return Dict{Type{<:PSI.TimeSeriesParameter}, String}(
        RampRateTimeSeriesParameter => NEM_SERIES.ramp_up_rate,
        PSI.ActivePowerOutTimeSeriesParameter => _max_avail_series_name(OfferSide.GEN),
        PSI.ActivePowerInTimeSeriesParameter => _max_avail_series_name(OfferSide.LOAD),
    )
end


function _add_dispatch_power_variables!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T}, ::PSI.DeviceModel{T, D},
    ) where {T <: PSY.Storage, D <: AbstractNEMDispatch}
    PSI.add_variables!(container, PSI.ActivePowerOutVariable, devices, D())
    PSI.add_variables!(container, PSI.ActivePowerInVariable, devices, D())
    _add_device_unit_slacks!(container, "energy_limit|max_avail_out", devices)
    _add_device_unit_slacks!(container, "energy_limit|max_avail_in", devices)
    return
end

function _add_energy_limit_parameters!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T}, model::PSI.DeviceModel{T, <:AbstractNEMDispatch},
    ) where {T <: PSY.Storage}
    for param in (PSI.ActivePowerOutTimeSeriesParameter, PSI.ActivePowerInTimeSeriesParameter)
        haskey(PSI.get_time_series_names(model), param) || continue
        PSI.add_parameters!(container, param, devices, model)
    end
    return
end

function _add_dispatch_balance_terms!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T},
        model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model::PSI.NetworkModel,
    ) where {T <: PSY.Storage}
    PSI.add_to_expression!(container, PSI.ActivePowerBalance, PSI.ActivePowerOutVariable, devices, model, network_model)
    PSI.add_to_expression!(container, PSI.ActivePowerBalance, PSI.ActivePowerInVariable, devices, model, network_model)
    return
end

function _add_dispatch_limit_constraints!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T},
        model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model::PSI.NetworkModel,
    ) where {T <: PSY.Storage}
    _add_energy_limit_rows!(container, "energy_limit|max_avail_out", PSI.ActivePowerOutVariable, devices, model, network_model)
    _add_energy_limit_rows!(container, "energy_limit|max_avail_in", PSI.ActivePowerInVariable, devices, model, network_model)
    PSI.add_constraints!(container, PSI.RampConstraint, PSI.ActivePowerOutVariable, devices, model, network_model)
    PSI.add_constraints!(container, NEMUnitConstraint, devices, model, network_model)
    return
end

function _add_energy_limit_slack_costs!(container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{<:PSY.Storage})
    _add_device_unit_slack_costs!(container, "energy_limit|max_avail_out", devices)
    _add_device_unit_slack_costs!(container, "energy_limit|max_avail_in", devices)
    return
end


"""
    PSI.add_constraints!(container, ::Type{PSI.RampConstraint}, ::Type{PSI.ActivePowerOutVariable}, devices, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model) where {T <: PSY.Storage}

Adds elastic up and down `PowerSimulations.RampConstraint` rows bounding each storage device's net
output (`ActivePowerOutVariable - ActivePowerInVariable`) within its per-interval ramp rates around
its initial output.

# Returns
`nothing`.
"""
function PSI.add_constraints!(
        container::PSI.OptimizationContainer,
        ::Type{PSI.RampConstraint},
        ::Type{PSI.ActivePowerOutVariable},
        devices::IS.FlattenIteratorWrapper{T},
        ::PSI.DeviceModel{T, D},
        ::PSI.NetworkModel{<:PM.AbstractPowerModel},
    ) where {T <: PSY.Storage, D <: AbstractNEMDispatch}
    out = PSI.get_variable(container, PSI.ActivePowerOutVariable(), T)
    in_ = PSI.get_variable(container, PSI.ActivePowerInVariable(), T)
    _add_nem_ramp_constraints!(
        container, T, devices, (name, t) -> out[name, t] - in_[name, t],
        names -> _ramp_base_accessor(container, T, names),
    )
    return
end
