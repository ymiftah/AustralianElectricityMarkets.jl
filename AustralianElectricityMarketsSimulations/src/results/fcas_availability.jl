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

# The solved MW of each unit by `(name, interval)`: `net` as `DISPATCHLOAD` reports it, with consumption positive for a
# load, and the output `out` and charge `in` of a battery.
function _solved_energy(frames)
    net, out, charge = ntuple(_ -> Dict{Tuple{String, DateTime}, Float64}(), 3)
    sides = Dict(PSI.ActivePowerOutVariable => out, PSI.ActivePowerInVariable => charge)
    for (key, frame) in frames
        entry = IS.Optimization.get_entry_type(key)
        for r in eachrow(frame)
            id = (String(r.name), r.DateTime)
            net[id] = get(net, id, 0.0) + _DISPATCH_SIGNS[entry] * r.value
            haskey(sides, entry) && (sides[entry][id] = r.value)
        end
    end
    return (; net, out, charge)
end

# The mode and time in mode each fast-start unit ended an interval of the closed-loop run `results` in, by `(name, interval)`.
function _solved_end_modes(results)
    ended(A) = [k for k in PSI.list_aux_variable_keys(results) if IS.Optimization.get_entry_type(k) == A]
    values = map((FastStartEndMode, FastStartEndTime)) do A
        found = Dict{Tuple{String, DateTime}, Float64}()
        for key in ended(A)
            frame = PSI.read_realized_aux_variable(results, IS.Optimization.encode_key_as_string(key))
            foreach(r -> found[(String(r.name), r.DateTime)] = r.value, eachrow(frame))
        end
        return found
    end
    mode, time = values
    return Dict(id => (Int(m), time[id]) for (id, m) in mode)
end

# The effective offers and regulation limits `device` had in each market at `t`, per-unit, read from the System's series.
function _written_fcas_values(device, service::BidType, sides, t::DateTime)
    at(name) = only(PSY.get_time_series_values(PSY.SingleTimeSeries, device, name; start_time = t, len = 1))
    offers = Dict(decremental => at(fcas_effective_series_name(service, decremental)) for decremental in sides)
    ramping = service in FCAS_REGULATION_MARKETS ? at(fcas_ramping_series_name(service)) : nothing
    return offers, ramping
end

# The same for an interval that starts from the unit's solved `state`.
function _carried_fcas_values(inputs, service::BidType, sides, t::DateTime, state::NEMUnitState)
    (gen, load), ramping = AustralianElectricityMarkets.closed_loop_fcas_values(inputs, service, t, state)
    return Dict(decremental => decremental ? load : gen for decremental in sides), ramping
end


"""
    read_solved_fcas_dispatch(results, sys::PSY.System; closed_loop = false) -> DataFrame

Reads the FCAS enablement of each unit and its actual availability, the most the unit could have been enabled
for in each market at its solved energy target
([`fcas_actual_availability`](@ref AustralianElectricityMarkets.fcas_actual_availability)), for every FCAS
market `results` models.

# Arguments
- `results`: `PSI.OptimizationProblemResults` of a model, or `PSI.SimulationProblemResults` of a simulation
  (its realized values).
- `sys`: the `System` the model was built from.
- `closed_loop`: `true` for the results of a [`NEMClosedLoopDispatchProblem`](@ref) simulation, whose intervals
  after the first take their FCAS offers from the solved state.

# Returns
A `DataFrame` with `SETTLEMENTDATE`, `DUID`, `BIDTYPE`, `TARGET` and `ACTUALAVAILABILITY` (MW), named as in
[`read_fcas_dispatch`](@ref AustralianElectricityMarkets.read_fcas_dispatch). It is empty when `results` model
no FCAS market.
"""
function read_solved_fcas_dispatch(
        results::Union{PSI.OptimizationProblemResults, PSI.SimulationProblemResults}, sys::PSY.System;
        closed_loop::Bool = false,
    )
    keys_of(types) = [k for k in PSI.list_variable_keys(results) if IS.Optimization.get_entry_type(k) in types]
    targets = keys_of((FCASCapacityVariable, FCASSideCapacityVariable))
    table = DataFrame(
        SETTLEMENTDATE = DateTime[], DUID = String[], BIDTYPE = BidType[], TARGET = Float64[], ACTUALAVAILABILITY = Float64[],
    )
    isempty(targets) && return table
    dispatched = keys_of(keys(_DISPATCH_SIGNS))
    frames = _read_variable_frames(results, [targets; dispatched])
    devices = Dict{String, PSY.Device}(PSY.get_name(d) => d for d in nem_dispatch_devices(sys))
    offers = _enabled_offers((k => frames[k] for k in targets), sys, devices)
    energy = _solved_energy((k => frames[k] for k in dispatched))
    ended = closed_loop ? _solved_end_modes(results) : Dict{Tuple{String, DateTime}, Tuple{Int, Float64}}()
    base = PSY.get_base_power(sys)
    for (name, unit) in offers
        device = devices[name]
        stamps = sort!(collect(keys(first(unit).target)))
        inputs = closed_loop ? AustralianElectricityMarkets.closed_loop_inputs(device, base) : nothing
        sides = Dict{BidType, Vector{Bool}}()
        foreach(o -> push!(get!(() -> Bool[], sides, o.service), o.decremental), unit)
        for (i, t) in enumerate(stamps)
            values = if closed_loop && i > 1
                id = (name, stamps[i - 1])
                state = AustralianElectricityMarkets.closed_loop_unit_state(inputs, t, energy.net[id], get(ended, id, ())...)
                Dict(service => _carried_fcas_values(inputs, service, s, t, state) for (service, s) in sides)
            else
                Dict(service => _written_fcas_values(device, service, s, t) for (service, s) in sides)
            end
            outcomes = [
                FCASOutcome(;
                    o.service, target = o.target[t],
                    offer = _offer_mw(values[o.service][1][o.decremental], base),
                    energy = _offer_energy(device, o, energy, (name, t)),
                ) for o in unit
            ]
            for service in keys(sides)
                joint, bdu = something(values[service][2], (NaN, Inf)) .* base
                available = fcas_actual_availability(
                    service, outcomes, energy.net[(name, t)], fcas_upper_regulation_service(device);
                    joint_ramping = joint, bdu_ramping = bdu,
                )
                target = sum(o.target for o in outcomes if o.service == service)
                push!(table, (t, name, service, target, available))
            end
        end
    end
    return sort!(table, [:SETTLEMENTDATE, :DUID, order(:BIDTYPE; by = string)])
end

# The trapezium of an effective offer in MW.
_offer_mw(offer::NTuple{15, Float64}, base::Real) = (offer[1] * base, offer[2] * base, offer[3] * base, offer[4], offer[5])

# The energy target on the axis of `offer`, as `_fcas_energy_terms` models it.
_offer_energy(::PSY.Device, ::_EnabledOffer, energy, id) = energy.net[id]
function _offer_energy(::PSY.Storage, offer::_EnabledOffer, energy, id)
    offer.service in FCAS_REGULATION_MARKETS || return energy.net[id]
    return offer.decremental ? -energy.charge[id] : energy.out[id]
end
