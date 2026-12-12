# The `(meta, side)` pairs whose slacks sit on the energy offer rows, in variable-build order.
const _ENERGY_OFFER_SLACKS = (
    ("energy_offer|surplus", OfferSide.GEN),
    ("energy_offer|deficit", OfferSide.GEN),
    ("energy_offer|decremental_surplus", OfferSide.LOAD),
    ("energy_offer|decremental_deficit", OfferSide.LOAD),
)

# The (above, below) slack metas of an energy offer side.
function _energy_offer_slacks(side::OfferSide)
    if side == OfferSide.GEN
        return ("energy_offer|surplus", "energy_offer|deficit")
    end
    return ("energy_offer|decremental_surplus", "energy_offer|decremental_deficit")
end

# The sides of the energy offer a device type bids: a scheduled load bids only its consumption.
_energy_offer_sides(::Type{<:PSY.StaticInjection}) = (OfferSide.GEN,)
_energy_offer_sides(::Type{<:PSY.ControllableLoad}) = (OfferSide.LOAD,)
_energy_offer_sides(::Type{<:PSY.Storage}) = (OfferSide.GEN, OfferSide.LOAD)

# The dispatch variable an energy offer side prices.
_energy_offer_power_variable(::Type{<:PSY.StaticInjection}, ::OfferSide) = PSI.ActivePowerVariable
function _energy_offer_power_variable(::Type{<:PSY.Storage}, side::OfferSide)
    return side == OfferSide.GEN ? PSI.ActivePowerOutVariable : PSI.ActivePowerInVariable
end

_side_label(side::OfferSide) = side == OfferSide.GEN ? "GEN" : "LOAD"

_energy_offer_meta(side::OfferSide) = side == OfferSide.GEN ? "gen" : "load"

# The devices bidding energy on `side`: those carrying its `energy_offer` series.
function _energy_offer_devices(devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}}, side::OfferSide) where {T}
    name = energy_offer_series_name(side)
    return T[d for d in devices if PSY.has_time_series(d, PSY.SingleTimeSeries, name)]
end

"""
    _add_energy_offer_slack_variables!(container, devices)

Allocates the total-offer violation variables for devices in `devices` carrying each corresponding
energy offer direction.

# Returns
`nothing`.
"""
function _add_energy_offer_slack_variables!(
        container::PSI.OptimizationContainer,
        devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}},
    ) where {T <: PSY.StaticInjection}
    for (meta, side) in _ENERGY_OFFER_SLACKS
        _add_device_unit_slacks!(container, meta, _energy_offer_devices(devices, side))
    end
    return
end

"""
    _add_energy_offer_slack_costs!(container, devices)

Prices each total-offer mismatch slack for `devices` at [`ENERGY_OFFER_CVP_FACTOR`](@ref) times the
container's Market Price Cap at the initial interval, scaled by system base power and interval duration.

# Returns
`nothing`.
"""
function _add_energy_offer_slack_costs!(
        container::PSI.OptimizationContainer,
        devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}},
    ) where {T <: PSY.StaticInjection}
    for (meta, side) in _ENERGY_OFFER_SLACKS
        _add_device_unit_slack_costs!(container, meta, _energy_offer_devices(devices, side))
    end
    return
end


"""
    _check_energy_offer_sides(devices)

Validates that each device in `devices` carries energy offer series only on the sides allowed for
its type, and that `PSY.Storage` devices carry either both sides or neither. Throws `ArgumentError`
otherwise.

# Returns
`nothing`.
"""
function _check_energy_offer_sides(devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}}) where {T}
    sides = _energy_offer_sides(T)
    for d in devices
        has = Dict(side => PSY.has_time_series(d, PSY.SingleTimeSeries, energy_offer_series_name(side)) for side in (OfferSide.GEN, OfferSide.LOAD))
        stray = [side for side in (OfferSide.GEN, OfferSide.LOAD) if has[side] && !(side in sides)]
        missing_sides = [side for side in sides if !has[side]]
        isempty(stray) && !(T <: PSY.Storage && length(missing_sides) == 1 && any(values(has))) && continue
        problem = if isempty(stray)
            "the device has an energy offer on the other side but no " *
                "$(_side_label(only(missing_sides))) energy offer series, so this side would be priced at zero"
        else
            "the device carries an unpriced $(_side_label(only(stray))) energy offer series; " *
                "a $(nameof(T)) bids only the $(join(_side_label.(sides), ", ")) side"
        end
        throw(ArgumentError("$(PSY.get_name(d)): $problem."))
    end
    return
end


"""
    _energy_band_count(devices) -> Int

The most bands any offer of `devices` has, on either side, over the whole of its `energy_offer`
series; at least 1.

# Returns
`Int`.
"""
function _energy_band_count(devices)
    n = 1
    for d in devices, side in (OfferSide.GEN, OfferSide.LOAD)
        name = energy_offer_series_name(side)
        PSY.has_time_series(d, PSY.SingleTimeSeries, name) || continue
        n = max(n, maximum(c -> length(PSY.get_y_coords(c)), (PSY.get_time_series_values(PSY.SingleTimeSeries, d, name)::Vector{IS.PiecewiseStepData})))
    end
    return n
end

function PSI.get_multiplier_value(::EnergyBandWidthParameter, ::PSY.StaticInjection, ::AbstractNEMDispatch)
    return 1.0
end

# The band axis of the energy offer parameters.
function PSI.calc_additional_axes(
        container::PSI.OptimizationContainer, ::EnergyBandWidthParameter,
        devices::Union{Vector{D}, IS.FlattenIteratorWrapper{D}}, ::PSI.DeviceModel{D, <:AbstractNEMDispatch},
    ) where {D <: PSY.StaticInjection}
    n = _build_stage_state(container).energy_band_count
    n > 0 || (n = _energy_band_count(devices))
    return (string.(1:n),)
end

# The day band prices of `device`'s energy bid on `side`; throws when the NEMDE inputs have not set them.
function _energy_band_prices(device::PSY.Component, side::OfferSide)
    bid = energy_bid(nem_offer_cost(device), side)
    isnothing(bid) && throw(ArgumentError("$(PSY.get_name(device)) has an energy offer series but no NEMEnergyBid on the $(side) side."))
    prices = bid.band_prices
    isnothing(prices) && throw(ArgumentError("$(PSY.get_name(device)) has no energy band prices; run the NEMDE input stage."))
    return prices
end

"""
    _add_energy_offer_arguments!(container, devices, model)

Validates energy offer sides and adds [`EnergyOfferBandVariable`](@ref)s and
[`EnergyBandWidthParameter`](@ref)s (with variable upper bounds) for every side of `devices` during
`ArgumentConstructStage`.

# Returns
`nothing`.
"""
function _add_energy_offer_arguments!(
        container::PSI.OptimizationContainer, devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}},
        model::PSI.DeviceModel{T, <:AbstractNEMDispatch},
    ) where {T <: PSY.StaticInjection}
    _check_energy_offer_sides(devices)
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)
    inv_base = 1.0 / PSI.get_base_power(container)
    scratch = _build_stage_state(container)
    for side in _energy_offer_sides(T)
        selected = _energy_offer_devices(devices, side)
        isempty(selected) && continue
        names = [PSY.get_name(d) for d in selected]
        meta = _energy_offer_meta(side)
        count = _energy_band_count(selected)
        labels = string.(1:count)
        bands = PSI.add_variable_container!(container, EnergyOfferBandVariable(), T, names, labels, time_steps; meta)
        series = energy_offer_series_name(side)
        scratch.energy_band_count = count
        try
            _add_time_series_parameters!(container, EnergyBandWidthParameter, selected, model; meta, time_series_name = series)
        finally
            scratch.energy_band_count = 0
        end
        widths_key = PSI.ParameterKey(EnergyBandWidthParameter, T, meta)
        ctx = _upper_bound_target_context(container, widths_key)
        label_indices = Int[ctx.label_lookup[label] for label in labels]
        for name in names
            param_row = ctx.param_lookup[_psi_get_ts_uuid(ctx.attributes, name)]
            mult_row = ctx.mult_lookup[name]
            for t in time_steps, (label, additional_index) in zip(labels, label_indices)
                var = JuMP.@variable(
                    jm, lower_bound = 0.0, base_name = "EnergyOfferBandVariable_$(meta)_{$name,$label,$t}",
                )
                bands[name, label, t] = var
                _register_upper_bound_target!(ctx, param_row, mult_row, additional_index, t, var, inv_base)
            end
        end
    end
    return
end

"""
    _add_energy_offer_bands!(container, devices, model, side)

Adds offer-balance [`NEMUnitConstraint`](@ref) rows and invariant objective band costs for the
devices in `devices` carrying an energy offer series on `side`. Devices without that series are
skipped.

# Returns
`nothing`.
"""
function _add_energy_offer_bands!(
        container::PSI.OptimizationContainer, devices::Union{Vector{T}, IS.FlattenIteratorWrapper{T}},
        ::PSI.DeviceModel{T, <:AbstractNEMDispatch}, side::OfferSide,
    ) where {T <: PSY.StaticInjection}
    selected = _energy_offer_devices(devices, side)
    isempty(selected) && return
    names = [PSY.get_name(d) for d in selected]
    meta = _energy_offer_meta(side)
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)
    bands = PSI.get_variable(container, EnergyOfferBandVariable(), T, meta)
    labels = axes(bands, 2)
    power = PSI.get_variable(container, _energy_offer_power_variable(T, side)(), T)
    above_meta, below_meta = _energy_offer_slacks(side)
    above = PSI.get_variable(container, NEMUnitSlack(), T, above_meta)
    below = PSI.get_variable(container, NEMUnitSlack(), T, below_meta)
    rows = PSI.add_constraints_container!(container, NEMUnitConstraint(), T, names, time_steps; meta = "offer_band|" * meta)
    base_power = PSI.get_base_power(container)
    direction = side == OfferSide.GEN ? 1.0 : -1.0
    scale = direction * base_power * interval_hours(PSI.get_resolution(container))
    invariant = _invariant_objective(container)
    for (name, device) in zip(names, selected)
        prices = _energy_band_prices(device, side)
        for t in time_steps
            rows[name, t] = JuMP.@constraint(
                jm, power[name, t] == sum(bands[name, label, t] for label in labels) + above[name, t] - below[name, t]
            )
            for (b, label) in enumerate(labels)
                JuMP.add_to_expression!(invariant, scale * prices[b], bands[name, label, t])
            end
        end
    end
    return
end
