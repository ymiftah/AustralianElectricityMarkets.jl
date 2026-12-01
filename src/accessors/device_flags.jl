"""
    is_non_scheduled(device) -> Bool

Whether `device` is a non-scheduled unit, a generator or a load: it has no energy bid, and takes part in
the market only through FCAS offers, with its energy held at zero MW. It reads the schedule type of the
device's [`NEMRegistration`](@ref) when it has one, and otherwise `ext["non_scheduled"]`, which a
regional build writes for its loads since they carry no registration.

# Arguments
- `device`: any component.

# Returns
`Bool`.
"""
function is_non_scheduled(device)
    has_registration(device) && return get_registration(device).schedule_type == ScheduleType.NON_SCHEDULED
    return get(get_ext(device), "non_scheduled", nothing) === true
end


"""
    is_non_scheduled_load(device) -> Bool

Whether `device` is a `ControllableLoad` for which [`is_non_scheduled`](@ref) holds.

# Arguments
- `device`: any component.

# Returns
`Bool`.
"""
is_non_scheduled_load(device) = device isa ControllableLoad && is_non_scheduled(device)


"""
    is_wholesale_demand_response(dispatch_type, dispatch_subtype) -> Bool

Whether a unit registered with `DISPATCHTYPE = dispatch_type` and `DISPATCHSUBTYPE = dispatch_subtype`
(`DUDETAILSUMMARY`) is a wholesale demand response unit: a `LOAD` with subtype `WDR`. Its dispatch target is
load reduction below a baseline, offered on the `GEN` side, so it is built as a generator.

# Returns
`Bool`; `false` when either value is `missing`.
"""
is_wholesale_demand_response(dispatch_type, dispatch_subtype) =
    isequal(dispatch_type, "LOAD") && isequal(dispatch_subtype, "WDR")

"""
    is_commissioned(device) -> Bool

Whether `device` is commissioned. It reads the device's [`NEMRegistration`](@ref) when it has one, and
otherwise `ext["commissioned"]`, which a regional build writes for its non-scheduled loads. A device with
neither is commissioned.

# Returns
`Bool`.
"""
function is_commissioned(device)
    has_registration(device) && return get_registration(device).commissioned
    return get(get_ext(device), "commissioned", true) === true
end


"""
    has_registration(device) -> Bool

Whether `device` carries a [`NEMRegistration`](@ref), which holds its schedule type.

# Returns
`Bool`.
"""
function has_registration(device)
    unit = nem_unit_data(device)
    return !isnothing(unit) && !isnothing(unit.registration)
end


"""
    is_semi_scheduled(device) -> Bool

Whether `device` is semi-scheduled, from the schedule type of its [`NEMRegistration`](@ref). Throws an
`ArgumentError` naming `device` when it has no registration.

# Returns
`Bool`.
"""
function is_semi_scheduled(device)
    return get_registration(device).schedule_type == ScheduleType.SEMI_SCHEDULED
end


"""
    energy_offer_sides(device) -> Tuple{Vararg{OfferSide}}

The sides a scheduled `device` offers energy on: `GEN` for a generating unit, `LOAD` for a
controllable load, both for a storage device.

# Returns
A tuple of [`OfferSide`](@ref)s.
"""
energy_offer_sides(::PSY.Device) = (OfferSide.GEN,)
energy_offer_sides(::PSY.ControllableLoad) = (OfferSide.LOAD,)
energy_offer_sides(::PSY.Storage) = (OfferSide.GEN, OfferSide.LOAD)
