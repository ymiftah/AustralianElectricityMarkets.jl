function PSI.get_default_time_series_names(::Type{FCASService}, ::Type{FCASMarket})
    return Dict{Type{<:PSI.TimeSeriesParameter}, String}()
end


function PSI.get_default_attributes(::Type{FCASService}, ::Type{FCASMarket})
    return Dict{String, Any}()
end


"""
    _fcas_direction_problem(device, bid_type, direction) -> Union{Nothing, String}

Why [`FCASMarket`](@ref) cannot model `device`'s `bid_type` bid in `direction` (as returned by
`fcas_bid_direction`), or `nothing` when it can. Modeled directions
are an incremental bid on any device but a `PSY.ControllableLoad`, a decremental bid on a
`PSY.Storage` device or a `PSY.ControllableLoad`, and both directions on a `PSY.Storage` device's
regulation bid.

# Returns
`Union{Nothing, String}`, the reason phrased to follow the device name.
"""
function _fcas_direction_problem(device::PSY.Device, bid_type::BidType, direction::FCASBidDirection)
    bid = string(bid_type)
    direction === FCASBidDirection.NONE && return "carries neither an incremental nor a decremental $bid bid; call set_market_bids! first"
    direction === FCASBidDirection.BOTH && !(device isa PSY.Storage && bid_type in FCAS_REGULATION_MARKETS) &&
        return "carries both an incremental and a decremental $bid bid; bidirectional FCAS capacity is modeled " *
        "only for a `PSY.Storage` device's regulation markets"
    direction === FCASBidDirection.DECREMENTAL && !(device isa PSY.Storage || device isa PSY.ControllableLoad) &&
        return "($(typeof(device))) has only a decremental $bid bid; that direction is modeled only for a " *
        "`PSY.Storage` device or a `PSY.ControllableLoad`"
    direction === FCASBidDirection.INCREMENTAL && device isa PSY.ControllableLoad &&
        return "is a load with an incremental $bid bid; a load offers FCAS on its decremental " *
        "(`LOAD`-direction) series only"
    return nothing
end


"""
    _fcas_direction(device, bid_type) -> FCASBidDirection

Which of `bid_type`'s FCAS bid sides `device` carries (see `fcas_bid_direction`). Throws
an `ArgumentError` when [`FCASMarket`](@ref) does not model that direction
([`_fcas_direction_problem`](@ref)).

# Returns
`FCASBidDirection.INCREMENTAL`, `DECREMENTAL` or `BOTH`.
"""
function _fcas_direction(device::PSY.Device, bid_type::BidType)
    direction = fcas_bid_direction(device, bid_type)
    problem = _fcas_direction_problem(device, bid_type, direction)
    isnothing(problem) || throw(ArgumentError("FCASMarket: \"$(PSY.get_name(device))\" $problem."))
    return direction
end


"""
    _fcas_energy_terms(device, is_regulation, decremental)

The `(PSI.VariableType, multiplier)` pairs making up `device`'s FCAS "Energy Dispatch Target": its
net energy ([`_energy_variables`](@ref)), except a `PSY.Storage` device's regulation bid, which
reads its bid side's own energy (`ActivePowerOutVariable` for a generation-side bid,
`-ActivePowerInVariable` for a load-side one). A `PSY.ControllableLoad`'s energy is its consumed MW.

# Returns
A tuple of `(VariableType, multiplier)` pairs.
"""
_fcas_energy_terms(device::PSY.Device, ::Bool, ::Bool) = _energy_variables(device)
function _fcas_energy_terms(device::PSY.Storage, is_regulation::Bool, decremental::Bool)
    is_regulation || return _energy_variables(device)
    return decremental ? ((PSI.ActivePowerInVariable, -1.0),) : ((PSI.ActivePowerOutVariable, 1.0),)
end


"""
    _add_fcas_energy_terms!(container, expr, device, is_regulation, decremental, dname, t)

Adds `device`'s FCAS energy terms ([`_fcas_energy_terms`](@ref)) into `expr` at `(dname, t)`.
Throws `ArgumentError` if `device`'s formulation defines no such energy variable.
"""
function _add_fcas_energy_terms!(
        container, expr, device::PSY.Device, is_regulation::Bool, decremental::Bool, dname::AbstractString, t::Int,
    )
    _add_fcas_variable_terms!(container, expr, device, _fcas_energy_terms(device, is_regulation, decremental), dname, t)
    return
end


"""
    _add_fcas_variable_terms!(container, expr, device, terms, dname, t)

Adds each `(VariableType, multiplier)` of `terms` for `device` into `expr` at `(dname, t)`.
Throws `ArgumentError` if `device`'s formulation defines no such variable.
"""
function _add_fcas_variable_terms!(container, expr, device::PSY.Device, terms, dname::AbstractString, t::Int)
    for (var_type, multiplier) in terms
        PSI.has_container_key(container, var_type, typeof(device)) || throw(
            ArgumentError(
                "FCASMarket: \"$dname\" ($(typeof(device))) contributes to an FCASService, but its " *
                    "device formulation defines no $(nameof(var_type)) for the FCAS energy term.",
            ),
        )
        var = PSI.get_variable(container, var_type(), typeof(device))
        JuMP.add_to_expression!(expr, multiplier, var[dname, t])
    end
    return
end


"The meta of an FCAS offer's parameters: `\"<BIDTYPE>\"`, or `\"<BIDTYPE>_decremental\"` for a decremental offer."
function _fcas_offer_meta(bid_type::BidType, decremental::Bool)::String
    return (string(bid_type)::String) * side_suffix(offer_side(decremental))
end


# Field axes of the FCAS time-series parameters and the slices of a series element each reads.
const _FCAS_LIMIT_FIELDS = ["max_avail", "enablement_min", "enablement_max"]
const _FCAS_RAMPING_FIELDS = ["joint_ramping", "bdu_ramping"]
const _FCAS_BAND_LABELS = string.(1:FCAS_BAND_COUNT)

function _fcas_parameter_axes(::FCASOfferLimitParameter)
    return (_FCAS_LIMIT_FIELDS,)
end
function _fcas_parameter_axes(::FCASBandWidthParameter)
    return (_FCAS_BAND_LABELS,)
end
function _fcas_parameter_axes(::FCASRampingLimitParameter)
    return (_FCAS_RAMPING_FIELDS,)
end

"`devices_template`'s `PSI.DeviceModel` for component type `D`."
function _fcas_device_model(devices_template, ::Type{D}) where {D <: PSY.Device}
    for model in values(devices_template)
        PSI.get_component_type(model) == D && return model
    end
    throw(ArgumentError("FCASMarket: the template has no device model for $D."))
end


"""
    _add_fcas_parameter!(container, param, model, sys, ts_name, meta)

Adds `param`, keyed by `model`'s component type and `meta`, unless it exists, through PowerSimulations'
time-series parameter `add_parameters!` for the available components of `model` carrying a `ts_name`
forecast, on the axes of `_fcas_parameter_axes`.

# Returns
`nothing`.
"""
function _add_fcas_parameter!(
        container::PSI.OptimizationContainer, param::T, model::PSI.DeviceModel{D}, sys::PSY.System,
        ts_name::String, meta::String,
    ) where {T <: PSI.TimeSeriesParameter, D <: PSY.Device}
    PSI.has_container_key(container, T, D, meta) && return
    ts_type = PSI.get_default_time_series_type(container)
    devices = D[d for d in PSI.get_available_components(model, sys) if PSY.has_time_series(d, ts_type, ts_name)]
    isempty(devices) && return
    _add_time_series_parameters!(container, T, devices, model; meta = meta, time_series_name = ts_name)
    return
end


# PowerSimulations adds the FCAS offer and ramping parameters on the axes of `_fcas_parameter_axes`.
# Every FCAS parameter is read at unit multiplier.
function PSI.calc_additional_axes(
        ::PSI.OptimizationContainer,
        param::Union{FCASOfferLimitParameter, FCASBandWidthParameter, FCASRampingLimitParameter},
        ::Union{Vector{D}, IS.FlattenIteratorWrapper{D}}, ::PSI.DeviceModel{D, W},
    ) where {D <: PSY.Device, W <: PSI.AbstractDeviceFormulation}
    return _fcas_parameter_axes(param)
end

function PSI.get_multiplier_value(
        ::Union{
            FCASOfferLimitParameter, FCASBandWidthParameter, FCASRampingLimitParameter,
            FCASUpperSlopeParameter, FCASLowerSlopeParameter,
        },
        ::PSY.StaticInjection, ::AbstractNEMDispatch,
    )
    return 1.0
end


"""
    _check_fcas_effective_series(container, devices, bid_type, directions)

Throws `ArgumentError` naming every device in `devices` without a series of its
[`fcas_effective_series_name`](@ref) offer for `bid_type`, or without its [`fcas_ramping_series_name`](@ref)
limits in a regulation market.

# Returns
`nothing`.
"""
function _check_fcas_effective_series(container::PSI.OptimizationContainer, devices, bid_type::BidType, directions)
    ts_type = PSI.get_default_time_series_type(container)
    uncovered = String[]
    for d in devices
        dname = PSY.get_name(d)
        names = [fcas_effective_series_name(bid_type, dec) for dec in fcas_offer_sides(directions[dname])]
        bid_type in FCAS_REGULATION_MARKETS && push!(names, fcas_ramping_series_name(bid_type))
        all(n -> PSY.has_time_series(d, ts_type, n), names) || push!(uncovered, dname)
    end
    isempty(uncovered) || throw(
        ArgumentError(
            "FCASMarket: $(length(uncovered)) device(s) carry no effective $(string(bid_type)) offer forecast: " *
                "$(join(uncovered, ", ")). Build the System with nem_system(db, NEMDEConfiguration(); date_range) first.",
        ),
    )
    return
end


"""
    _add_fcas_offer_parameters!(container, sys, devices_template, devices, bid_type, directions)

Adds the [`FCASOfferLimitParameter`](@ref), [`FCASBandWidthParameter`](@ref),
[`FCASUpperSlopeParameter`](@ref) and [`FCASLowerSlopeParameter`](@ref) of every offer of `devices`
in `bid_type`, and the [`FCASRampingLimitParameter`](@ref) of a regulation market, each keyed by
device type and shared by every service of that market.

# Returns
`nothing`.
"""
function _add_fcas_offer_parameters!(
        container::PSI.OptimizationContainer, sys::PSY.System, devices_template, devices, bid_type::BidType, directions,
    )
    regulation = bid_type in FCAS_REGULATION_MARKETS
    seen_sides = Set{Tuple{DataType, Bool}}()
    seen_reg = Set{DataType}()
    for device in devices
        D = typeof(device)
        model = _fcas_device_model(devices_template, D)
        for decremental in fcas_offer_sides(directions[PSY.get_name(device)])
            (D, decremental) in seen_sides && continue
            push!(seen_sides, (D, decremental))
            name, meta = fcas_effective_series_name(bid_type, decremental), _fcas_offer_meta(bid_type, decremental)
            _add_fcas_parameter!(container, FCASOfferLimitParameter(), model, sys, name, meta)
            _add_fcas_parameter!(container, FCASBandWidthParameter(), model, sys, name, meta)
            _add_fcas_parameter!(container, FCASUpperSlopeParameter(), model, sys, name, meta)
            _add_fcas_parameter!(container, FCASLowerSlopeParameter(), model, sys, name, meta)
        end
        if regulation && !(D in seen_reg)
            push!(seen_reg, D)
            _add_fcas_parameter!(
                container, FCASRampingLimitParameter(), model, sys, fcas_ramping_series_name(bid_type), string(bid_type),
            )
        end
    end
    return
end


"`device`'s column of the `P` parameter keyed `(typeof(device), meta)`, and that parameter's multiplier array."
function _fcas_parameter_refs(container::PSI.OptimizationContainer, ::Type{P}, device::PSY.Device, meta::String) where {P}
    param_container = PSI.get_parameter(container, P(), typeof(device), meta)
    return PSI.get_parameter_column_refs(param_container, PSY.get_name(device)), PSI.get_multiplier_array(param_container)
end


"""
    _fcas_capacity_bound(device, bid_type, decremental) -> Float64

The largest effective `MaxAvail` of `device`'s `bid_type` offer on one side, per-unit: over its whole
`"fcas_effective_..."` series.

# Returns
`Float64`.
"""
function _fcas_capacity_bound(device::PSY.Device, bid_type::BidType, decremental::Bool; use_slacks::Bool = false)
    series = PSY.get_time_series_values(PSY.SingleTimeSeries, device, fcas_effective_series_name(bid_type, decremental))
    if use_slacks
        return any(x -> !iszero(first(x)), series) ? 1.0 : 0.0
    end
    return maximum(first, series)
end


# A capacity variable's static upper bound: the largest effective MaxAvail without slacks, where the
# MaxAvail row is hard; with slacks only a zero bound, for an offer never enabled.
function _set_fcas_capacity_bound!(model::PSI.ServiceModel, variable, bound::Float64)
    PSI.get_use_slacks(model) && !iszero(bound) && return
    JuMP.set_upper_bound(variable, bound)
    return
end


"""
    _fcas_unit_meta(row, meta) -> String

The key meta of an [`FCASUnitConstraint`](@ref) row: `row` (`"joint_ramping"`, `"max_avail"`, `"offer_band"` or
`"bdu_ramping"`) joined to the row's own container `meta` with `|`.
"""
_fcas_unit_meta(row::AbstractString, meta::AbstractString) = string(row, "|", meta)


"""
    _add_fcas_slack!(container, model, variant, meta, names, time_steps, cvp_factor; label)

Allocates and prices an [`FCASSlack`](@ref) container of `variant` over `(names, time_steps)` when
`PSI.get_use_slacks(model)` is `true`, returning `nothing` otherwise.

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `model`: the `PSI.ServiceModel` controlling whether slacks are enabled.
- `variant`: the slack variant head string (e.g. `"max_avail"`).
- `meta`: the base container meta string before the variant prefix.
- `names`: component names indexing the first axis.
- `time_steps`: time steps indexing the second axis.
- `cvp_factor`: CVP factor multiplying the container's Market Price Cap.
- `label`: base name prefix for the created JuMP variables.

# Returns
The slack variable container, or `nothing` when `use_slacks` is `false`.
"""
function _add_fcas_slack!(
        container::PSI.OptimizationContainer, model::PSI.ServiceModel, variant::AbstractString, meta::AbstractString,
        names, time_steps, cvp_factor::Real; label::AbstractString,
    )
    PSI.get_use_slacks(model) || return nothing
    return _add_cvp_slack!(
        container, FCASSlack, FCASService, names, time_steps, cvp_factor;
        meta = "$variant|$meta", label = label,
    )
end


"""
    _add_fcas_max_avail_row!(jm, variable, slack, con, dname, t, max_avail)

Stores `variable - slack <= max_avail` in `con[dname, t]`, omitting the slack term when `slack` is
`nothing`.

# Arguments
- `jm`: the JuMP model.
- `variable`: the capacity variable at `(dname, t)`.
- `slack`: the MaxAvail [`FCASSlack`](@ref) container, or `nothing`.
- `con`: the [`FCASUnitConstraint`](@ref) container receiving the row.
- `dname`: device name indexing `con` and `slack`.
- `t`: time-step index.
- `max_avail`: effective `MaxAvail` bound in system-base per-unit.

# Returns
`nothing`.
"""
function _add_fcas_max_avail_row!(jm, variable, slack, con, dname, t, max_avail)
    con[dname, t] = JuMP.@constraint(jm, variable - _fcas_slack_term(slack, dname, t) <= max_avail)
    return
end


"""
    _fcas_slack_term(slack, name, t)

The slack variable of `slack` at `(name, t)`, or `0.0` when `slack` is `nothing` (`use_slacks = false`).
"""
function _fcas_slack_term(slack, name, t)
    return isnothing(slack) ? 0.0 : slack[name, t]
end


"""
    _add_fcas_capacity_rows!(container, device, meta, capacity, upper_lhs, lower_lhs, slacks, cons, dname, t)

Adds `device`'s `MaxAvail` and upper/lower joint-capacity rows at `(dname, t)` using
[`FCASOfferLimitParameter`](@ref), [`FCASUpperSlopeParameter`](@ref), and
[`FCASLowerSlopeParameter`](@ref).

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `device`: the contributing `PSY.Device`.
- `meta`: the offer parameter meta string ([`_fcas_offer_meta`](@ref)).
- `capacity`: the device's FCAS capacity variable at `t`.
- `upper_lhs`: upper joint-capacity LHS expression at `(dname, t)`.
- `lower_lhs`: lower joint-capacity LHS expression at `(dname, t)`.
- `slacks`: `(max, upper, lower)` slack containers, each `nothing` when slacks are disabled.
- `cons`: `(max, upper, lower)` constraint containers receiving the rows.
- `dname`: device name indexing `slacks` and `cons`.
- `t`: time-step index.

# Returns
`nothing`.
"""
function _add_fcas_capacity_rows!(
        container::PSI.OptimizationContainer, device::PSY.Device, meta::String, capacity, upper_lhs, lower_lhs,
        slacks, cons, dname::String, t::Int,
    )
    jm = PSI.get_jump_model(container)
    limits, multiplier = _fcas_parameter_refs(container, FCASOfferLimitParameter, device, meta)
    limit(field) = multiplier[dname, field, t] * limits[field, t]
    _add_fcas_max_avail_row!(jm, capacity, slacks.max, cons.max, dname, t, limit("max_avail"))
    cons.upper[dname, t] = JuMP.@constraint(
        jm, upper_lhs + capacity - _fcas_slack_term(slacks.upper, dname, t) <= limit("enablement_max"),
    )
    _add_coefficient_target!(
        container, PSI.ParameterKey(FCASUpperSlopeParameter, typeof(device), meta), dname, t, cons.upper[dname, t], capacity, 1.0,
    )
    cons.lower[dname, t] = JuMP.@constraint(
        jm, lower_lhs - capacity + _fcas_slack_term(slacks.lower, dname, t) >= limit("enablement_min"),
    )
    _add_coefficient_target!(
        container, PSI.ParameterKey(FCASLowerSlopeParameter, typeof(device), meta), dname, t, cons.lower[dname, t], capacity, -1.0,
    )
    return
end


"""
    _add_fcas_capacity_constraints!(container, model, devices, label, capacity, metas)

Creates the [`FCASUnitConstraint`](@ref) `MaxAvail` container, upper and lower
[`FCASJointCapacityConstraint`](@ref) containers, and optional [`FCASSlack`](@ref) variables for
`devices`, populating their rows from [`FCASJointCapacityLHS`](@ref) via
[`_add_fcas_capacity_rows!`](@ref).

# Arguments
- `container`: the `PSI.OptimizationContainer` being built.
- `model`: the `PSI.ServiceModel` for the FCAS service.
- `devices`: the devices sharing `capacity`.
- `label`: base meta label (the service name, or side-suffixed for bidirectional storage).
- `capacity`: capacity variable container indexed `[dname, t]`.
- `metas`: offer parameter meta strings ([`_fcas_offer_meta`](@ref)), parallel to `devices`.

# Returns
`nothing`.
"""
function _add_fcas_capacity_constraints!(
        container::PSI.OptimizationContainer, model::PSI.ServiceModel, devices, label::String, capacity,
        metas::Vector{String},
    )
    names = PSY.get_name.(devices)
    time_steps = PSI.get_time_steps(container)
    upper_lhs = PSI.get_expression(container, FCASJointCapacityLHS(), FCASService, "$(label)_upper")
    lower_lhs = PSI.get_expression(container, FCASJointCapacityLHS(), FCASService, "$(label)_lower")
    max_meta = "$(label)_maxavail"
    upper_meta = "$(label)_upper"
    lower_meta = "$(label)_lower"
    slacks = (
        max = _add_fcas_slack!(
            container, model, "max_avail", max_meta, names, time_steps, FCAS_MAXAVAIL_CVP_FACTOR;
            label = "FCASMaxAvailSlack_$max_meta",
        ),
        upper = _add_fcas_slack!(
            container, model, "joint_capacity", upper_meta, names, time_steps, FCAS_CAPACITY_CVP_FACTOR;
            label = "FCASJointCapacitySlack_$upper_meta",
        ),
        lower = _add_fcas_slack!(
            container, model, "joint_capacity", lower_meta, names, time_steps, FCAS_CAPACITY_CVP_FACTOR;
            label = "FCASJointCapacitySlack_$lower_meta",
        ),
    )
    cons = (
        max = PSI.add_constraints_container!(
            container, FCASUnitConstraint(), FCASService, names, time_steps; meta = _fcas_unit_meta("max_avail", max_meta),
        ),
        upper = PSI.add_constraints_container!(
            container, FCASJointCapacityConstraint(), FCASService, names, time_steps; meta = upper_meta,
        ),
        lower = PSI.add_constraints_container!(
            container, FCASJointCapacityConstraint(), FCASService, names, time_steps; meta = lower_meta,
        ),
    )
    for (device, dname, meta) in zip(devices, names, metas), t in time_steps
        _add_fcas_capacity_rows!(
            container, device, meta, capacity[dname, t], upper_lhs[dname, t], lower_lhs[dname, t], slacks, cons, dname, t,
        )
    end
    return
end


"""
    _add_fcas_joint_ramping_constraints!(container, model, jm, devices, bid_type, name, time_steps)

Builds AEMO *FCAS Model in NEMDE* §6.1's joint ramping rows of [`FCASUnitConstraint`](@ref) for every
contributing `device` of a regulation `FCASService` named `name`: the unit's net energy
([`_energy_variables`](@ref)) combined with its [`FCASUnitRegulationTarget`](@ref) against
the `"joint_ramping"` field of its [`FCASRampingLimitParameter`](@ref), in the upper or lower form
depending on `bid_type` ([`fcas_upper_regulation_service`](@ref)). Where §6.1 does not apply, the
parameter holds [`FCAS_INACTIVE_LIMIT_MW`](@ref) and the row never binds.

# Returns
`nothing`.
"""
function _add_fcas_joint_ramping_constraints!(
        container::PSI.OptimizationContainer, model::PSI.ServiceModel, jm, devices, bid_type::BidType,
        name::AbstractString, time_steps,
    )
    names = PSY.get_name.(devices)
    con = PSI.add_constraints_container!(
        container, FCASUnitConstraint(), FCASService, names, time_steps; meta = _fcas_unit_meta("joint_ramping", name),
    )
    target = PSI.get_expression(container, FCASUnitRegulationTarget(), FCASService, name)
    slack = _add_fcas_slack!(
        container, model, "joint_ramping", name, names, time_steps, FCAS_RAMPING_CVP_FACTOR;
        label = "FCASJointRampingSlack_$name",
    )
    for device in devices
        dname = PSY.get_name(device)
        ramping, multiplier = _fcas_parameter_refs(container, FCASRampingLimitParameter, device, string(bid_type))
        upper = bid_type == fcas_upper_regulation_service(device)
        for t in time_steps
            lhs = JuMP.AffExpr(0.0)
            _add_fcas_variable_terms!(container, lhs, device, _energy_variables(device), dname, t)
            limit = multiplier[dname, "joint_ramping", t] * ramping["joint_ramping", t]
            deficit = _fcas_slack_term(slack, dname, t)
            con[dname, t] = if upper
                JuMP.@constraint(jm, lhs + target[dname, t] - deficit <= limit)
            else
                JuMP.@constraint(jm, lhs - target[dname, t] + deficit >= limit)
            end
        end
    end
    return
end


"""
    _device_regulation_target(container, device, reg_bid_type) -> Union{Nothing, Any}

`device`'s [`FCASUnitRegulationTarget`](@ref) expression container for the `reg_bid_type` regulation
market it belongs to, found via `PSY.get_services(device)`. Returns `nothing` when `device` carries
no such service, or that service was not built under [`FCASMarket`](@ref) this run. Throws
`ArgumentError` if `device` belongs to more than one such service.

# Returns
The expression container, or `nothing`.
"""
function _device_regulation_target(container::PSI.OptimizationContainer, device::PSY.Device, reg_bid_type::BidType)
    dname = PSY.get_name(device)
    found = nothing
    count = 0
    for svc in PSY.get_services(device)
        svc isa FCASService || continue
        get_bid_type(svc) == reg_bid_type || continue
        name = PSY.get_name(svc)
        PSI.has_container_key(container, FCASUnitRegulationTarget, FCASService, name) || continue
        expr = PSI.get_expression(container, FCASUnitRegulationTarget(), FCASService, name)
        haskey(expr.lookup[1].data, dname) || continue
        found = expr
        count += 1
    end
    count > 1 && throw(
        ArgumentError(
            "FCASMarket: \"$dname\" contributes to $count $(string(reg_bid_type)) " *
                "FCASServices; a device can offer each FCAS market through only one.",
        ),
    )
    return found
end


# --- Offer groups and band variables/constraints/costs ---

# The capacity-variable meta of one side of a `PSY.Storage` device's two-sided regulation offer.
_fcas_side_meta(name::AbstractString, decremental::Bool) = decremental ? "$(name)_load" : "$(name)_gen"


"""
    _FCASOfferGroup

One capacity variable container of an `FCASService` and the offers summing to it: the container's
`meta`, its capacity `variable` type and `offers`, a vector of `(device, decremental)`.
"""
struct _FCASOfferGroup{D, V <: PSI.VariableType}
    meta::String
    variable::V
    offers::Vector{Tuple{D, Bool}}
end


"""
    _fcas_offer_groups(name, devices, directions) -> Vector{_FCASOfferGroup}

The offers of an `FCASService` named `name`, grouped by the capacity variable container they sum
to: [`_FCASOfferGroup`](@ref)s of `(meta, variable, offers)` with `offers` a vector of `(device, decremental)`. Single-sided
devices form the group `meta = name` on [`FCASCapacityVariable`](@ref); a `PSY.Storage` device
bidding both sides of a regulation market has one offer in each of `"<name>_gen"` and
`"<name>_load"` on [`FCASSideCapacityVariable`](@ref). `directions` maps each device name to its
[`_fcas_direction`](@ref).

# Returns
`Vector{_FCASOfferGroup}`.
"""
function _fcas_offer_groups(name::AbstractString, devices, directions::AbstractDict)
    D = eltype(devices)
    both = D[d for d in devices if directions[PSY.get_name(d)] == FCASBidDirection.BOTH]
    single = Tuple{D, Bool}[
        (d, directions[PSY.get_name(d)] == FCASBidDirection.DECREMENTAL) for d in devices if directions[PSY.get_name(d)] != FCASBidDirection.BOTH
    ]
    groups = Union{_FCASOfferGroup{D, FCASCapacityVariable}, _FCASOfferGroup{D, FCASSideCapacityVariable}}[]
    isempty(single) || push!(groups, _FCASOfferGroup{D, FCASCapacityVariable}(String(name), FCASCapacityVariable(), single))
    if !isempty(both)
        for decremental in (false, true)
            push!(
                groups,
                _FCASOfferGroup{D, FCASSideCapacityVariable}(
                    _fcas_side_meta(name, decremental), FCASSideCapacityVariable(), Tuple{D, Bool}[(d, decremental) for d in both],
                ),
            )
        end
    end
    return groups
end


"""
    _fcas_band_labels(offers, svc::FCASService) -> Vector{String}

Band labels `"1"` to `"n"`, `n` the most bands any offer in `offers` has over the whole of its
offer curve series (the `offer_curves` series of its bid, see `fcas_offer_key`), at least 1.

# Returns
`Vector{String}`.
"""
function _fcas_band_labels(offers, svc::FCASService)
    n = 1
    for (device, decremental) in offers
        key = AustralianElectricityMarkets.fcas_offer_key(device, get_bid_type(svc), offer_side(decremental))
        curves::Vector{IS.PiecewiseStepData} = PSY.get_time_series_values(PSY.SingleTimeSeries, device, IS.get_name(key))
        n = max(n, maximum(c -> length(PSY.get_y_coords(c)), curves))
    end
    return string.(1:n)
end


"""
    _add_fcas_band_variables!(container, group, svc)

For an [`_fcas_offer_groups`](@ref) `group`, adds one [`FCASOfferBandVariable`](@ref) per offer,
band and time step, of meta `group.meta`.

# Returns
`nothing`.
"""
function _add_fcas_band_variables!(container::PSI.OptimizationContainer, group, svc::FCASService)
    names = [PSY.get_name(d) for (d, _) in group.offers]
    labels = _fcas_band_labels(group.offers, svc)
    jm = PSI.get_jump_model(container)
    bands = PSI.add_variable_container!(
        container, FCASOfferBandVariable(), FCASService, names, labels, PSI.get_time_steps(container); meta = group.meta,
    )
    for name in names, label in labels, t in PSI.get_time_steps(container)
        bands[name, label, t] = JuMP.@variable(
            jm, lower_bound = 0.0, base_name = "FCASOfferBandVariable_$(group.meta)_{$name,$label,$t}",
        )
    end
    return
end


"""
    _add_fcas_band_constraints!(container, group, bid_type)

For an [`_fcas_offer_groups`](@ref) `group`, sets each [`FCASOfferBandVariable`](@ref)'s upper bound
from [`FCASBandWidthParameter`](@ref) and ties the bands' sum to the group's capacity variable
([`FCASUnitConstraint`](@ref) offer band rows, meta `"offer_band|<group.meta>"`). Widths are
per-unit of the system base.

# Returns
`nothing`.
"""
function _add_fcas_band_constraints!(container::PSI.OptimizationContainer, group, bid_type::BidType)
    names = [PSY.get_name(d) for (d, _) in group.offers]
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)
    capacity = PSI.get_variable(container, group.variable, FCASService, group.meta)
    bands = PSI.get_variable(container, FCASOfferBandVariable(), FCASService, group.meta)
    labels = axes(bands)[2]
    con = PSI.add_constraints_container!(
        container, FCASUnitConstraint(), FCASService, names, time_steps; meta = _fcas_unit_meta("offer_band", group.meta),
    )
    ctxs = Dict{Tuple{DataType, Bool}, Any}()
    for (device, decremental) in group.offers
        dname = PSY.get_name(device)
        D = typeof(device)
        ctx, label_indices = get!(ctxs, (D, decremental)) do
            widths_key = PSI.ParameterKey(FCASBandWidthParameter, D, _fcas_offer_meta(bid_type, decremental))
            c = _upper_bound_target_context(container, widths_key)
            return c, Int[c.label_lookup[label] for label in labels]
        end
        param_row = ctx.param_lookup[_psi_get_ts_uuid(ctx.attributes, dname)]
        mult_row = ctx.mult_lookup[dname]
        for t in time_steps
            for (label, additional_index) in zip(labels, label_indices)
                _register_upper_bound_target!(ctx, param_row, mult_row, additional_index, t, bands[dname, label, t], 1.0)
            end
            con[dname, t] = JuMP.@constraint(jm, sum(bands[dname, label, t] for label in labels) == capacity[dname, t])
        end
    end
    return
end


"""
    _add_fcas_band_costs!(container, group, svc)

Prices the [`FCASOfferBandVariable`](@ref)s of an [`_fcas_offer_groups`](@ref) `group` in the invariant objective
expression. Each band's cost is its `band_prices` entry (`\$/MWh`, the day price of the device's bid on that side)
times the system base power and the interval length in hours.

# Arguments
- `container`: the optimization container of the model being built.
- `group`: the offer group.
- `svc`: the `FCASService` of the group.

# Returns
`nothing`.
"""
function _add_fcas_band_costs!(container::PSI.OptimizationContainer, group, svc::FCASService)
    bands = PSI.get_variable(container, FCASOfferBandVariable(), FCASService, group.meta)
    labels = axes(bands)[2]
    scale = PSI.get_base_power(container) * interval_hours(PSI.get_resolution(container))
    invariant = _invariant_objective(container)
    for (device, decremental) in group.offers
        dname = PSY.get_name(device)
        bid = AustralianElectricityMarkets.fcas_side_bid(device, get_bid_type(svc), offer_side(decremental))
        prices = isnothing(bid) ? nothing : bid.band_prices
        isnothing(prices) && throw(
            ArgumentError("$dname has no $(get_bid_type(svc)) band prices; run the NEMDE input stage."),
        )
        for t in PSI.get_time_steps(container), (b, label) in enumerate(labels)
            JuMP.add_to_expression!(invariant, scale * prices[b], bands[dname, label, t])
        end
    end
    return
end


# Adds the regulation targets (`RaiseReg` upper, `LowerReg` lower, swapped for a load) into contingency
# joint-capacity LHS expressions.
function _add_fcas_contingency_regulation_terms!(
        container::PSI.OptimizationContainer, groups, name::AbstractString, time_steps,
    )
    upper_lhs = PSI.get_expression(container, FCASJointCapacityLHS(), FCASService, "$(name)_upper")
    lower_lhs = PSI.get_expression(container, FCASJointCapacityLHS(), FCASService, "$(name)_lower")
    for group in groups, (device, _) in group.offers
        dname = PSY.get_name(device)
        upper_service = fcas_upper_regulation_service(device)
        lower_service = other_regulation(upper_service)
        upper_reg = _device_regulation_target(container, device, upper_service)
        lower_reg = _device_regulation_target(container, device, lower_service)
        for t in time_steps
            isnothing(upper_reg) || JuMP.add_to_expression!(upper_lhs[dname, t], 1.0, upper_reg[dname, t])
            isnothing(lower_reg) || JuMP.add_to_expression!(lower_lhs[dname, t], -1.0, lower_reg[dname, t])
        end
    end
    return
end


# Adds AEMO §6.4 BDU regulation ramping rows for two-sided `PSY.Storage` offers.
function _add_fcas_bdu_ramping_constraints!(
        container::PSI.OptimizationContainer, model::PSI.ServiceModel, jm::JuMP.Model,
        groups, bid_type::BidType, name::AbstractString, time_steps,
    )
    both_devices = [d for group in groups if group.meta == _fcas_side_meta(name, false) for (d, _) in group.offers]
    isempty(both_devices) && return
    both_names = PSY.get_name.(both_devices)
    target = PSI.get_expression(container, FCASUnitRegulationTarget(), FCASService, name)
    con_ramp = PSI.add_constraints_container!(
        container, FCASUnitConstraint(), FCASService, both_names, time_steps; meta = _fcas_unit_meta("bdu_ramping", name),
    )
    slack_ramp = _add_fcas_slack!(
        container, model, "bdu_ramping", name, both_names, time_steps, FCAS_BDU_RAMPING_CVP_FACTOR;
        label = "FCASBDURampingSlack_$name",
    )
    for device in both_devices
        dname = PSY.get_name(device)
        ramping, multiplier = _fcas_parameter_refs(container, FCASRampingLimitParameter, device, string(bid_type))
        for t in time_steps
            con_ramp[dname, t] = JuMP.@constraint(
                jm, target[dname, t] - _fcas_slack_term(slack_ramp, dname, t) <=
                    multiplier[dname, "bdu_ramping", t] * ramping["bdu_ramping", t],
            )
        end
    end
    return
end


# --- construct_service!: argument + model stages ---

function PSI.construct_service!(
        container::PSI.OptimizationContainer,
        sys::PSY.System,
        ::PSI.ArgumentConstructStage,
        model::PSI.ServiceModel{FCASService, FCASMarket},
        devices_template::Dict{Symbol, PSI.DeviceModel},
        incompatible_device_types::Set{<:DataType},
        network_model::PSI.NetworkModel,
    )
    _add_area_balance_slacks!(container, sys, network_model)
    unsupported = filter(!in((FCASJointCapacityConstraint, FCASUnitConstraint)), PSI.get_duals(model))
    isempty(unsupported) || throw(
        ArgumentError(
            "FCASMarket records duals for FCASJointCapacityConstraint and " *
                "FCASUnitConstraint only (its joint ramping rows); got $(unsupported).",
        ),
    )
    name = PSI.get_service_name(model)
    svc = _required_component(FCASService, sys, name)
    PSY.get_available(svc) || return
    devices = PSI.get_contributing_devices(model)
    isempty(devices) && return
    bid_type = get_bid_type(svc)
    is_regulation = bid_type in FCAS_REGULATION_MARKETS
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)

    directions = Dict(PSY.get_name(d) => _fcas_direction(d, bid_type) for d in devices)
    _check_fcas_effective_series(container, devices, bid_type, directions)
    _add_fcas_offer_parameters!(container, sys, devices_template, devices, bid_type, directions)
    target = is_regulation ? PSI.add_expression_container!(
            container, FCASUnitRegulationTarget(), FCASService, PSY.get_name.(devices), time_steps; meta = name,
        ) : nothing

    groups = _fcas_offer_groups(name, devices, directions)
    _build_stage_state(container).fcas_offer_groups[String(name)] = groups
    for group in groups
        names = [PSY.get_name(d) for (d, _) in group.offers]
        var = PSI.add_variable_container!(container, group.variable, FCASService, names, time_steps; meta = group.meta)
        lhs = [
            PSI.lazy_container_addition!(
                container, FCASJointCapacityLHS(), FCASService, names, time_steps; meta = "$(group.meta)_$side",
            ) for side in ("upper", "lower")
        ]
        label = "$(nameof(typeof(group.variable)))_FCASService_$(group.meta)"
        for (device, decremental) in group.offers
            dname = PSY.get_name(device)
            bound = _fcas_capacity_bound(device, bid_type, decremental; use_slacks = PSI.get_use_slacks(model))
            for t in time_steps
                var[dname, t] = JuMP.@variable(jm; base_name = "$(label)_{$dname, $t}", lower_bound = 0.0)
                _set_fcas_capacity_bound!(model, var[dname, t], bound)
                for expr in lhs
                    _add_fcas_energy_terms!(container, expr[dname, t], device, is_regulation, decremental, dname, t)
                end
                isnothing(target) || JuMP.add_to_expression!(target[dname, t], var[dname, t])
            end
        end
        _add_fcas_band_variables!(container, group, svc)
    end
    return
end


function PSI.construct_service!(
        container::PSI.OptimizationContainer,
        sys::PSY.System,
        ::PSI.ModelConstructStage,
        model::PSI.ServiceModel{FCASService, FCASMarket},
        devices_template::Dict{Symbol, PSI.DeviceModel},
        incompatible_device_types::Set{<:DataType},
        network_model::PSI.NetworkModel,
    )
    name = PSI.get_service_name(model)
    svc = _required_component(FCASService, sys, name)
    PSY.get_available(svc) || return
    devices = PSI.get_contributing_devices(model)
    isempty(devices) && return
    bid_type = get_bid_type(svc)
    is_regulation = bid_type in FCAS_REGULATION_MARKETS
    time_steps = PSI.get_time_steps(container)
    jm = PSI.get_jump_model(container)

    groups = _build_stage_state(container).fcas_offer_groups[String(name)]

    is_regulation || _add_fcas_contingency_regulation_terms!(container, groups, name, time_steps)

    for group in groups
        capacity = PSI.get_variable(container, group.variable, FCASService, group.meta)
        metas = [_fcas_offer_meta(bid_type, decremental) for (_, decremental) in group.offers]
        _add_fcas_capacity_constraints!(container, model, first.(group.offers), group.meta, capacity, metas)
        _add_fcas_band_constraints!(container, group, bid_type)
    end

    _add_fcas_bdu_ramping_constraints!(container, model, jm, groups, bid_type, name, time_steps)

    if is_regulation
        _add_fcas_joint_ramping_constraints!(container, model, jm, devices, bid_type, name, time_steps)
    end

    if FCASJointCapacityConstraint in PSI.get_duals(model)
        for group in groups, side in ("upper", "lower")
            PSI.add_dual_container!(
                container, FCASJointCapacityConstraint, FCASService, [PSY.get_name(d) for (d, _) in group.offers],
                time_steps; meta = "$(group.meta)_$side",
            )
        end
    end

    if is_regulation && FCASUnitConstraint in PSI.get_duals(model)
        names = PSY.get_name.(devices)
        PSI.add_dual_container!(
            container, FCASUnitConstraint, FCASService, names, time_steps; meta = _fcas_unit_meta("joint_ramping", name),
        )
    end

    for group in groups
        _add_fcas_band_costs!(container, group, svc)
    end
    return
end
