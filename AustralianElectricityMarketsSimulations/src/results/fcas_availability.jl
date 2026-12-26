# One FCAS offer of a unit in a run: its market and side, and its solved enablement in MW by interval.
struct _EnabledOffer
    service::BidType
    decremental::Bool
    target::Dict{DateTime, Float64}
end

# The FCAS offers of each unit that `frames`, the frames of the capacity variables of `results`, hold.
function _enabled_offers(frames, sys::PSY.System, devices::Dict{String, PSY.Device})
    services = Dict{String, Tuple{BidType, Union{Nothing, Bool}}}()
    for service in PSY.get_components(FCASService, sys)
        name, bid_type = PSY.get_name(service), get_bid_type(service)
        services[name] = (bid_type, nothing)
        for decremental in (false, true)
            services[_fcas_side_meta(name, decremental)] = (bid_type, decremental)
        end
    end
    offers = Dict{String, Vector{_EnabledOffer}}()
    for (key, frame) in frames, (group, rows) in pairs(groupby(frame, :name))
        service, side = services[key.meta]
        name = String(group.name)
        decremental = @something side fcas_bid_direction(devices[name], service) == FCASBidDirection.DECREMENTAL
        target = Dict{DateTime, Float64}(zip(rows.DateTime, rows.value))
        push!(get!(() -> _EnabledOffer[], offers, name), _EnabledOffer(service, decremental, target))
    end
    return offers
end

function _accumulate_energy!(
        net::Dict{Tuple{String, DateTime}, Float64}, side::Union{Nothing, Dict{Tuple{String, DateTime}, Float64}},
        names, stamps, values, sign::Float64,
    )
    for (name, t, value) in zip(names, stamps, values)
        id = (String(name), t)
        net[id] = get(net, id, 0.0) + sign * value
        isnothing(side) || (side[id] = value)
    end
    return
end

# The solved MW of each unit by `(name, interval)`: `net` as `DISPATCHLOAD` reports it, with consumption positive for a
# load, and the output `out` and charge `in` of a battery.
function _solved_energy(frames)
    net, out, charge = ntuple(_ -> Dict{Tuple{String, DateTime}, Float64}(), 3)
    sides = Dict(PSI.ActivePowerOutVariable => out, PSI.ActivePowerInVariable => charge)
    for (key, frame) in frames
        entry = IS.Optimization.get_entry_type(key)
        sign = _DISPATCH_SIGNS[entry]
        side = get(sides, entry, nothing)
        _accumulate_energy!(net, side, frame.name, frame.DateTime, frame.value, sign)
    end
    return (; net, out, charge)
end

# The FCAS parameters the model used, by `(name, meta, field, interval)`: offer and ramping limits in MW, slopes per-unit.
const _FCAS_PARAMETER_TYPES = (FCASOfferLimitParameter, FCASUpperSlopeParameter, FCASLowerSlopeParameter, FCASRampingLimitParameter)
const _FCAS_SLOPE_FIELDS = Dict{DataType, String}(FCASUpperSlopeParameter => "upper_slope", FCASLowerSlopeParameter => "lower_slope")

# The frame of each key of `results`, the parameters of a solved model or the realized ones of a simulation.
function _read_parameter_frames(results::PSI.OptimizationProblemResults, keys)
    return Dict{PSI.ParameterKey, DataFrame}(key => PSI.read_parameter(results, key) for key in keys)
end
function _read_parameter_frames(results::PSI.SimulationProblemResults, keys)
    isempty(keys) && return Dict{PSI.ParameterKey, DataFrame}()
    names = Dict(key => IS.Optimization.encode_key_as_string(key) for key in keys)
    vals = PSI.read_realized_parameters(results, collect(values(names)))
    return Dict{PSI.ParameterKey, DataFrame}(key => vals[name] for (key, name) in names)
end

# The long-format (`DateTime`, `name`, `name2`, `value`) frame of each FCAS parameter of `results`, flattened into one lookup.
function _fcas_parameter_values(results)
    params = [k for k in PSI.list_parameter_keys(results) if IS.Optimization.get_entry_type(k) in _FCAS_PARAMETER_TYPES]
    lookup = Dict{Tuple{String, String, String, DateTime}, Float64}()
    for (key, frame) in _read_parameter_frames(results, params)
        slope = get(_FCAS_SLOPE_FIELDS, IS.Optimization.get_entry_type(key), nothing)
        fields = isnothing(slope) ? frame.name2 : Iterators.repeated(slope)
        for (name, field, t, value) in zip(frame.name, fields, frame.DateTime, frame.value)
            lookup[(String(name), String(key.meta), String(field), t)] = value
        end
    end
    return lookup
end

# The effective offer of `name` in `service` on one side at `t`, as `FCASOutcome` takes it.
function _offer_tuple(lookup, name::String, service::BidType, decremental::Bool, t::DateTime)
    meta = _fcas_offer_meta(service, decremental)::String
    return (
        lookup[(name, meta, "max_avail", t)], lookup[(name, meta, "enablement_min", t)], lookup[(name, meta, "enablement_max", t)],
        lookup[(name, meta, "upper_slope", t)], lookup[(name, meta, "lower_slope", t)],
    )
end

# The regulation ramping limits of `service` for `name` at `t`, in MW; `(NaN, Inf)` in a market without them.
function _ramping_limits(lookup, name::String, service::BidType, t::DateTime)
    service in FCAS_REGULATION_MARKETS || return (NaN, Inf)
    meta = string(service)::String
    return (lookup[(name, meta, "joint_ramping", t)], lookup[(name, meta, "bdu_ramping", t)])
end

# The energy target on the axis of `offer`, as `_fcas_energy_terms` models it.
_offer_energy(::PSY.Device, ::_EnabledOffer, energy, id) = energy.net[id]
function _offer_energy(::PSY.Storage, offer::_EnabledOffer, energy, id)
    offer.service in FCAS_REGULATION_MARKETS || return energy.net[id]
    return offer.decremental ? -energy.charge[id] : energy.out[id]
end


"""
    read_solved_fcas_dispatch(results, sys::PSY.System) -> DataFrame

Reads the FCAS enablement of each unit and its actual availability, the most the unit could have been enabled
for in each market at its solved energy target
([`fcas_actual_availability`](@ref AustralianElectricityMarkets.fcas_actual_availability)), for every FCAS
market `results` models. The offers and ramping limits are the values the model read from its parameters.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a simulation
  (its realized values).
- `sys`: the `System` the model was built from.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `DUID`, `BIDTYPE`, `TARGET` and `ACTUALAVAILABILITY` (MW), named as in
[`read_fcas_dispatch`](@ref AustralianElectricityMarkets.read_fcas_dispatch). It is empty when `results` model
no FCAS market.
"""
function read_solved_fcas_dispatch(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System,
    )
    keys_of(types) = [k for k in PSI.list_variable_keys(results) if IS.Optimization.get_entry_type(k) in types]
    targets = keys_of((FCASCapacityVariable, FCASSideCapacityVariable))
    out_stamps = DateTime[]
    out_duids = String[]
    out_services = BidType[]
    out_targets = Float64[]
    out_avail = Float64[]
    if isempty(targets)
        return DataFrame(;
            SETTLEMENTDATE = out_stamps, DUID = out_duids, BIDTYPE = out_services,
            TARGET = out_targets, ACTUALAVAILABILITY = out_avail,
        )
    end
    dispatched = keys_of(keys(_DISPATCH_SIGNS))
    frames = _read_variable_frames(results, [targets; dispatched])
    parameters = _fcas_parameter_values(results)
    devices = Dict{String, PSY.Device}(PSY.get_name(d) => d for d in nem_dispatch_devices(sys))
    offers = _enabled_offers((k => frames[k] for k in targets), sys, devices)
    energy = _solved_energy((k => frames[k] for k in dispatched))
    for (name, unit) in offers
        device = devices[name]
        upper_service = fcas_upper_regulation_service(device)
        unit_services = unique(o.service for o in unit)
        for t in sort!(collect(keys(first(unit).target)))
            outcomes = [
                FCASOutcome(;
                    o.service, target = o.target[t],
                    offer = _offer_tuple(parameters, name, o.service, o.decremental, t),
                    energy = _offer_energy(device, o, energy, (name, t)),
                ) for o in unit
            ]
            for service in unit_services
                joint, bdu = _ramping_limits(parameters, name, service, t)
                available = fcas_actual_availability(
                    service, outcomes, energy.net[(name, t)], upper_service;
                    joint_ramping = joint, bdu_ramping = bdu,
                )
                target = sum(o.target for o in outcomes if o.service == service)
                push!(out_stamps, t)
                push!(out_duids, name)
                push!(out_services, service)
                push!(out_targets, target)
                push!(out_avail, available)
            end
        end
    end
    table = DataFrame(;
        SETTLEMENTDATE = out_stamps, DUID = out_duids, BIDTYPE = out_services,
        TARGET = out_targets, ACTUALAVAILABILITY = out_avail,
    )
    return sort!(table, [:SETTLEMENTDATE, :DUID, order(:BIDTYPE; by = string)])
end
