"""
    _max_avail_series_name(side::OfferSide) -> String

Name of the energy bid `MAXAVAIL` series on `side`, the series the dispatch parameters register for
their availability (MW).

# Arguments
- `side`: the [`OfferSide`](@ref) of the energy bid.

# Returns
A `String`.
"""
function _max_avail_series_name(side::OfferSide)
    direction = side == OfferSide.LOAD ? AustralianElectricityMarkets.BidDirection.LOAD : AustralianElectricityMarkets.BidDirection.GEN
    return AustralianElectricityMarkets.bid_series_name(BidType.ENERGY, :max_avail, direction)
end


#! format: off
PSI.requires_initialization(::NEMDispatch) = false


PSI.get_variable_binary(::PSI.ActivePowerVariable, ::Type{<:PSY.StaticInjection}, ::AbstractNEMDispatch) = false

PSI.get_variable_multiplier(::PSI.ActivePowerVariable, ::Type{<:PSY.StaticInjection}, ::AbstractNEMDispatch) = 1.0

# A scheduled load's ActivePowerVariable is its consumed MW (as DISPATCHLOAD and constraint terms
# report it); it enters the area balance as a withdrawal.
PSI.get_variable_multiplier(::PSI.ActivePowerVariable, ::Type{<:PSY.ControllableLoad}, ::AbstractNEMDispatch) = -1.0

PSI.get_variable_lower_bound(::PSI.ActivePowerVariable, ::PSY.StaticInjection, ::AbstractNEMDispatch) = 0.0

PSI.get_variable_upper_bound(::PSI.ActivePowerVariable, ::PSY.StaticInjection, ::AbstractNEMDispatch) = nothing


# The dispatch-limit series are stored as absolute system-base per-unit.
PSI.get_multiplier_value(::RampRateTimeSeriesParameter, ::PSY.StaticInjection, ::AbstractNEMDispatch) = 1.0

PSI.get_multiplier_value(::InitialPowerTimeSeriesParameter, d::PSY.StaticInjection, ::AbstractNEMDispatch) = 1 / PSY.get_system_base_power(d)

PSI.get_multiplier_value(::EnergyLimitTimeSeriesParameter, d::PSY.StaticInjection, ::AbstractNEMDispatch) = 1 / PSY.get_system_base_power(d)


PSI.objective_function_multiplier(::PSI.ActivePowerVariable, ::AbstractNEMDispatch) = PSI.OBJECTIVE_FUNCTION_POSITIVE

#! format: on

"""
    PSI.get_default_time_series_names(::Type{<:PSY.StaticInjection}, ::Type{<:AbstractNEMDispatch})

Returns the default time-series names for [`RampRateTimeSeriesParameter`](@ref) and
[`EnergyLimitTimeSeriesParameter`](@ref) under [`AbstractNEMDispatch`](@ref).

# Returns
A `Dict{Type{<:PSI.TimeSeriesParameter}, String}` mapping parameter types to series names.
"""
function PSI.get_default_time_series_names(
        ::Type{<:PSY.StaticInjection},
        ::Type{<:AbstractNEMDispatch},
    )
    return Dict{Type{<:PSI.TimeSeriesParameter}, String}(
        RampRateTimeSeriesParameter => NEM_SERIES.ramp_up_rate,
        EnergyLimitTimeSeriesParameter => _max_avail_series_name(OfferSide.GEN),
    )
end


"""
    PSI.get_default_attributes(::Type{<:PSY.StaticInjection}, ::Type{<:AbstractNEMDispatch})

[`AbstractNEMDispatch`](@ref) takes no device-model attributes by default.

# Returns
An empty `Dict{String, Any}`.
"""
function PSI.get_default_attributes(
        ::Type{<:PSY.StaticInjection},
        ::Type{<:AbstractNEMDispatch},
    )
    return Dict{String, Any}()
end


"""
    _has_nem_dispatch_limits(device) -> Bool

Returns whether `device` has the registration, observed initial MW, ramp-rate, availability, and
(for semi-scheduled units) UIGF time series required by [`NEMDispatch`](@ref).

# Arguments
- `device`: the `PowerSystems.Component` to inspect.

# Returns
`true` when all required metadata and time series are attached, `false` otherwise.
"""
function _has_nem_dispatch_limits(device)
    if !(device isa PSY.Storage)
        has_registration(device) || return false
    end
    observed = _unit_observed(device)
    telemetry = _unit_telemetry(device)
    (isnothing(observed) || isnothing(telemetry)) && return false
    observed.initial_mw isa IS.StaticTimeSeriesKey || return false
    PSY.has_time_series(
        device,
        PSY.SingleTimeSeries,
        PSY.get_name(observed.initial_mw),
    ) || return false
    names = PSI.get_default_time_series_names(typeof(device), NEMDispatch)
    if haskey(names, RampRateTimeSeriesParameter)
        for (_, series) in _RAMP_RATE_SERIES
            PSY.has_time_series(device, PSY.SingleTimeSeries, series) || return false
        end
    end
    for param in _AVAILABILITY_PARAMETERS
        haskey(names, param) || continue
        PSY.has_time_series(device, PSY.SingleTimeSeries, _availability_series_name(device, param)) || return false
    end
    uigf_required = haskey(names, EnergyLimitTimeSeriesParameter) && is_semi_scheduled(device)
    if uigf_required
        telemetry.uigf isa IS.StaticTimeSeriesKey || return false
        PSY.has_time_series(device, PSY.SingleTimeSeries, NEM_TELEMETRY_SERIES.uigf) || return false
    end
    return true
end


# The energy availability parameters; PowerSimulations.jl reads each from one series name per device type.
const _AVAILABILITY_PARAMETERS = (
    EnergyLimitTimeSeriesParameter, PSI.ActivePowerOutTimeSeriesParameter, PSI.ActivePowerInTimeSeriesParameter,
)

# The energy bid side `param` reads for a device type, as `energy_offer_sides` gives it: per direction for storage.
_availability_side(::Type{<:PSY.Device}, _) = OfferSide.GEN
_availability_side(::Type{<:PSY.ControllableLoad}, _) = OfferSide.LOAD
_availability_side(::Type{<:PSY.Storage}, param) = param === PSI.ActivePowerInTimeSeriesParameter ? OfferSide.LOAD : OfferSide.GEN

# The `MAXAVAIL` series name `param` reads on devices of type `T`: the name depends on the type alone.
function _availability_series_name(::Type{T}, param) where {T <: PSY.Device}
    return _max_avail_series_name(_availability_side(T, param))
end
_availability_series_name(device::PSY.Device, param) = _availability_series_name(typeof(device), param)


const _RAMP_RATE_SERIES = (
    ("up", NEM_SERIES.ramp_up_rate),
    ("down", NEM_SERIES.ramp_down_rate),
)

# Adds both ramp-rate parameters when the model registers them.
function _add_ramp_rate_parameters!(container, devices, model)
    haskey(PSI.get_time_series_names(model), RampRateTimeSeriesParameter) || return
    for (meta, time_series_name) in _RAMP_RATE_SERIES
        _add_time_series_parameters!(container, RampRateTimeSeriesParameter, devices, model; meta, time_series_name)
    end
    return
end


# Throws an `ArgumentError` naming `device` unless the series behind `key` is named `expected`.
function _require_key_name(device, key::IS.TimeSeriesKey, expected::AbstractString)
    name = PSY.get_name(key)
    name == expected || throw(
        ArgumentError("\"$(PSY.get_name(device))\": its unit data holds the series \"$name\", expected \"$expected\""),
    )
    return
end


"""
    PSI.get_initial_conditions_device_model(::PSI.OperationModel, ::PSI.DeviceModel{T, <:AbstractNEMDispatch})

Returns a `PowerSimulations.DeviceModel` for component type `T` with [`NEMDispatch`](@ref).

# Returns
A `PowerSimulations.DeviceModel{T, NEMDispatch}`.
"""
function PSI.get_initial_conditions_device_model(
        ::PSI.OperationModel,
        ::PSI.DeviceModel{T, <:AbstractNEMDispatch},
    ) where {T <: PSY.StaticInjection}
    return PSI.DeviceModel(T, NEMDispatch)
end


# Device-type hooks for `construct_device!` and `objective_function!`; overridden for `PSY.Storage` in `storage.jl`.
function _add_dispatch_power_variables!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T}, ::PSI.DeviceModel{T, D},
    ) where {T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    PSI.add_variables!(container, PSI.ActivePowerVariable, devices, D())
    # A non-scheduled unit has no energy offer and is never dispatched for energy (it only offers
    # FCAS), so its energy is held at 0 MW rather than left to the elastic MaxAvail row.
    for d in devices
        is_non_scheduled(d) || continue
        for t in PSI.get_time_steps(container)
            JuMP.fix(PSI.get_variable(container, PSI.ActivePowerVariable(), T)[PSY.get_name(d), t], 0.0; force = true)
        end
    end
    _add_device_unit_slacks!(container, "energy_limit|max_avail", devices)
    _add_device_unit_slacks!(container, "energy_limit|uigf", _semi_scheduled_devices(devices))
    return
end

function _add_energy_limit_parameters!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T}, model::PSI.DeviceModel{T, <:AbstractNEMDispatch},
    ) where {T <: PSY.StaticInjection}
    haskey(PSI.get_time_series_names(model), EnergyLimitTimeSeriesParameter) && _add_time_series_parameters!(
        container, EnergyLimitTimeSeriesParameter, devices, model;
        meta = "max_avail",
        time_series_name = _availability_series_name(T, EnergyLimitTimeSeriesParameter),
    )
    any(is_semi_scheduled, devices) && _add_time_series_parameters!(
        container, EnergyLimitTimeSeriesParameter, devices, model;
        meta = "uigf",
        time_series_name = NEM_TELEMETRY_SERIES.uigf,
    )
    return
end

function _add_dispatch_balance_terms!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T},
        model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model::PSI.NetworkModel,
    ) where {T <: PSY.StaticInjection}
    PSI.add_to_expression!(container, PSI.ActivePowerBalance, PSI.ActivePowerVariable, devices, model, network_model)
    return
end

function _add_dispatch_limit_constraints!(
        container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{T},
        model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model::PSI.NetworkModel,
    ) where {T <: PSY.StaticInjection}
    _add_energy_limit_rows!(container, "energy_limit|max_avail", PSI.ActivePowerVariable, devices, model, network_model)
    _add_energy_limit_rows!(container, "energy_limit|uigf", PSI.ActivePowerVariable, _semi_scheduled_devices(devices), model, network_model)
    PSI.add_constraints!(container, NEMUnitConstraint, devices, model, network_model)
    PSI.add_constraints!(container, PSI.RampConstraint, PSI.ActivePowerVariable, devices, model, network_model)
    _add_fast_start_rows!(container, devices, model)
    return
end

function _add_energy_limit_slack_costs!(container::PSI.OptimizationContainer, devices::IS.FlattenIteratorWrapper{<:PSY.StaticInjection})
    _add_device_unit_slack_costs!(container, "energy_limit|max_avail", devices)
    _add_device_unit_slack_costs!(container, "energy_limit|uigf", _semi_scheduled_devices(devices))
    return
end


"""
    PSI.construct_device!(container, sys, ::PSI.ArgumentConstructStage, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model)

Argument stage for [`AbstractNEMDispatch`](@ref). Adds area-balance slacks, active power variables
(fixed to zero for non-scheduled units; out/in variables for storage), energy-limit, fixed-loading
and energy-offer slacks, ramp-rate, availability, UIGF, initial-power and fixed-loading parameters,
`ActivePowerBalance` terms, and feedforward arguments.

# Returns
`nothing`.
"""
function PSI.construct_device!(
        container::PSI.OptimizationContainer,
        sys::PSY.System,
        ::PSI.ArgumentConstructStage,
        model::PSI.DeviceModel{T, D},
        network_model::PSI.NetworkModel{<:PM.AbstractActivePowerModel},
    ) where {T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    devices = PSI.get_available_components(model, sys)
    _add_area_balance_slacks!(container, sys, network_model)
    _add_dispatch_power_variables!(container, devices, model)
    _add_ramp_rate_parameters!(container, devices, model)
    _add_energy_limit_parameters!(container, devices, model)
    _add_initial_power!(container, devices, model)
    _add_fixed_load_arguments!(container, devices, model)
    _add_energy_offer_slack_variables!(container, devices)
    _add_dispatch_balance_terms!(container, devices, model, network_model)
    PSI.add_feedforward_arguments!(container, model, devices)
    return
end


"""
    PSI.construct_device!(container, sys, ::PSI.ModelConstructStage, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model)

Model stage for [`AbstractNEMDispatch`](@ref). Adds elastic energy availability and UIGF limits,
fixed-loading constraints, ramp constraints, fast-start rows when applicable, feedforward
constraints, the objective function, and requested dual containers.

# Returns
`nothing`.
"""
function PSI.construct_device!(
        container::PSI.OptimizationContainer,
        sys::PSY.System,
        ::PSI.ModelConstructStage,
        model::PSI.DeviceModel{T, D},
        network_model::PSI.NetworkModel{<:PM.AbstractActivePowerModel},
    ) where {T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    devices = PSI.get_available_components(model, sys)
    _add_dispatch_limit_constraints!(container, devices, model, network_model)
    PSI.add_feedforward_constraints!(container, model, devices)
    PSI.objective_function!(container, devices, model, PSI.get_network_formulation(network_model))
    PSI.add_constraint_dual!(container, sys, model)
    return
end


const _SETTER_REMEDY = "Build the System with nem_system(db, NEMDEConfiguration(); date_range) over the model's date range first."


"""
    PSI.add_constraints!(container, ::Type{PSI.RampConstraint}, ::Type{PSI.ActivePowerVariable}, devices, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_model)

Adds elastic up and down `PowerSimulations.RampConstraint` rows bounding each device's active power
within its per-interval ramp rates around its initial output.

# Returns
`nothing`.
"""
function PSI.add_constraints!(
        container::PSI.OptimizationContainer,
        ::Type{PSI.RampConstraint},
        ::Type{PSI.ActivePowerVariable},
        devices::IS.FlattenIteratorWrapper{T},
        ::PSI.DeviceModel{T, D},
        ::PSI.NetworkModel{<:PM.AbstractPowerModel},
    ) where {T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    power = PSI.get_variable(container, PSI.ActivePowerVariable(), T)
    _add_nem_ramp_constraints!(
        container, T, devices, (name, t) -> power[name, t],
        names -> _ramp_base_accessor(container, T, names),
    )
    return
end


"""
    _add_nem_ramp_constraints!(container, T, devices, net_at, base_accessor)

Holds each device's dispatch `net_at(name, t)` within its per-interval ramp rates of its base.
Rates are read from the `"ramp_up_rate"` and `"ramp_down_rate"` parameters in system-base per-unit
per minute and multiplied by the interval length in minutes. Each `PSI.RampConstraint` row carries a
[`NEMUnitSlack`](@ref) of the `unit_ramp|up` or `unit_ramp|down` variant, priced at [`UNIT_RAMP_CVP_FACTOR`](@ref)
times the Market Price Cap.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `T`: the component type of `devices`.
- `devices`: the devices whose rows are added.
- `net_at`: `(name, t) ->` the device's dispatch expression at interval `t`.
- `base_accessor`: `names ->` a `(name, t) ->` accessor of the base each row measures against.

# Returns
`nothing`.
"""
function _add_nem_ramp_constraints!(container::PSI.OptimizationContainer, ::Type{T}, devices, net_at, base_accessor) where {T}
    time_steps = PSI.get_time_steps(container)
    jump_model = PSI.get_jump_model(container)
    minutes = 60 * interval_hours(PSI.get_resolution(container))

    names = [PSY.get_name(d) for d in devices]
    isempty(names) && return

    up_rate, up_covered = _ts_parameter_accessor(container, RampRateTimeSeriesParameter, T, "up")
    down_rate, down_covered = _ts_parameter_accessor(container, RampRateTimeSeriesParameter, T, "down")
    _require_coverage(
        names, "no ramp rate time series", _SETTER_REMEDY, up_covered, down_covered,
    )

    con_up = PSI.add_constraints_container!(
        container, PSI.RampConstraint(), T, names, time_steps; meta = "up",
    )
    con_dn = PSI.add_constraints_container!(
        container, PSI.RampConstraint(), T, names, time_steps; meta = "dn",
    )

    slack_up = _add_ramp_slack!(container, "unit_ramp|up", T, names, time_steps)
    slack_dn = _add_ramp_slack!(container, "unit_ramp|down", T, names, time_steps)

    base_at = base_accessor(names)
    for name in names, t in time_steps
        base = base_at(name, t)
        net = net_at(name, t)
        con_up[name, t] = JuMP.@constraint(jump_model, net - base - slack_up[name, t] <= up_rate(name, t) * minutes)
        con_dn[name, t] = JuMP.@constraint(jump_model, base - net - slack_dn[name, t] <= down_rate(name, t) * minutes)
    end
    return
end


# The elastic slack of a ramp row, built and priced at its variant's CVP factor.
function _add_ramp_slack!(container::PSI.OptimizationContainer, meta::AbstractString, ::Type{T}, names, time_steps) where {T}
    spec = _nem_unit_slack_spec(meta)
    return _add_cvp_slack!(container, NEMUnitSlack, T, names, time_steps, spec.cvp; meta, label = spec.label)
end


# Parameter arrays are keyed by time-series UUID, not device name.
function _ts_parameter_accessor(container, ::Type{P}, ::Type{T}, meta::String = "") where {P <: PSI.TimeSeriesParameter, T}
    param_container = PSI.get_parameter(container, P(), T, meta)
    multiplier = PSI.get_multiplier_array(param_container)
    covered = Set(PSI.get_component_names(PSI.get_attributes(param_container)))
    function accessor(name, t)
        return PSI.get_parameter_column_refs(param_container, name)[t] * multiplier[name, t]
    end
    return accessor, covered
end


# Whether the model runs closed loop, from its `"closed_loop"` setting; `false` for a model without one.
function _closed_loop(container::PSI.OptimizationContainer)
    return get(PSI.get_ext(PSI.get_settings(container)), "closed_loop", false)::Bool
end


"""
    _initial_mw_accessor(container, T, closed_loop) -> (accessor, covered)

The unit initial MW of a dispatch interval, as `accessor(name, t) -> JuMP.AffExpr` in system-base per-unit:
the observed initial MW parameter in an open-loop run, the [`NEMInitialPower`](@ref) initial condition in a
closed-loop run.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `T`: the component type.
- `closed_loop`: whether the model runs closed loop.

# Returns
The accessor and the `Set` of device names it covers.
"""
function _initial_mw_accessor(container::PSI.OptimizationContainer, ::Type{T}, closed_loop::Bool) where {T}
    closed_loop && return _closed_loop_initial_mw(container, T)
    initial, covered = _ts_parameter_accessor(container, InitialPowerTimeSeriesParameter, T)
    accessor(name, t) = convert(JuMP.AffExpr, initial(name, t))
    return accessor, covered
end


function _ramp_base_accessor(container, ::Type{T}, names) where {T}
    _closed_loop(container) || PSI.has_container_key(container, InitialPowerTimeSeriesParameter, T) || throw(
        ArgumentError(
            "NEMDispatch: the device model registers no initial-power parameter, so the " *
                "ramp has no base to measure against",
        ),
    )
    initial, covered = _initial_mw_accessor(container, T, _closed_loop(container))
    _require_coverage(names, "no initial-power time series", _SETTER_REMEDY, covered)
    return initial
end


# Names every uncovered device up front, before the constraint loop reaches an internal key.
function _require_coverage(names, problem, remedy, covered...)
    missing_names = [n for n in names if any(!in(n, c) for c in covered)]
    isempty(missing_names) && return
    throw(
        ArgumentError(
            "NEMDispatch: $problem for $(join(missing_names, ", ")). $remedy",
        ),
    )
end


"""
    PSI.objective_function!(container, devices, model::PSI.DeviceModel{T, <:AbstractNEMDispatch}, network_formulation)

Adds energy offer band variables, constraints, and costs for `devices`, and prices their
availability, UIGF, fixed-loading, and offer-mismatch slacks in the objective.

# Returns
`nothing`.
"""
function PSI.objective_function!(
        container::PSI.OptimizationContainer,
        devices::IS.FlattenIteratorWrapper{T},
        model::PSI.DeviceModel{T, D},
        ::Type{<:PM.AbstractPowerModel},
    ) where {T <: PSY.StaticInjection, D <: AbstractNEMDispatch}
    _check_energy_offer_sides(devices)
    foreach(side -> _add_energy_offer_bands!(container, devices, model, side), _energy_offer_sides(T))
    _add_energy_limit_slack_costs!(container, devices)
    _add_fixed_load_costs!(container, devices, T)
    _add_energy_offer_slack_costs!(container, devices)
    return
end


"""
    nem_dispatch_participants(sys; has_limits)

Returns the `PowerSystems.StaticInjection` component types in `sys` that have at least one component
carrying the dispatch-limit time series required by [`NEMDispatch`](@ref).

# Arguments
- `sys`: the `PowerSystems.System` to inspect.
- `has_limits`: optional predicate `device -> Bool` testing whether a component carries its required
  dispatch-limit series.

# Returns
A sorted `Vector` of component types.
"""
function nem_dispatch_participants(sys; has_limits = _has_nem_dispatch_limits)
    types = Set{DataType}()
    for device in PSY.get_components(PSY.StaticInjection, sys)
        has_limits(device) || continue
        push!(types, typeof(device))
    end
    return sort!(collect(types); by = string)
end


"""
    set_nem_dispatch_models!(template, sys; tie_breaks = true)

Sets [`NEMDispatch`](@ref) as the device model for every dispatch participant in `sys` and, when
`tie_breaks` is `true` and `sys` carries an [`EnergyTieBreak`](@ref) service from
[`nem_system`](@ref AustralianElectricityMarkets.nem_system), sets its [`TieBreakMarket`](@ref)
service model.

# Arguments
- `template`: the `PowerSimulations.ProblemTemplate` to mutate.
- `sys`: the `PowerSystems.System` whose participants are found via [`nem_dispatch_participants`](@ref).
- `tie_breaks`: when `false`, no tie-break service model is set.

# Returns
A `Vector` of component types configured with [`NEMDispatch`](@ref).
"""
function set_nem_dispatch_models!(template, sys; tie_breaks::Bool = true)
    types = nem_dispatch_participants(sys)
    isempty(types) && throw(
        ArgumentError(
            "no dispatch participants in this System: build it with nem_system(db, NEMDEConfiguration(); date_range) over the " *
                "model's date range first",
        ),
    )
    foreach(T -> PSI.set_device_model!(template, T, NEMDispatch), types)
    if tie_breaks && !isnothing(PSY.get_component(EnergyTieBreak, sys, TIE_BREAK_SERVICE_NAME))
        PSI.set_service_model!(
            template, TIE_BREAK_SERVICE_NAME, PSI.ServiceModel(EnergyTieBreak, TieBreakMarket, TIE_BREAK_SERVICE_NAME),
        )
    end
    return types
end
