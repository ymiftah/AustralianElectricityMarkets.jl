"""
    device_region(device) -> String

The name of the region `Area` that the bus of `device` belongs to.

# Arguments
- `device`: a `PowerSystems.Device`.

# Returns
A `String`. Throws `ArgumentError` when the bus of `device` has no area.
"""
function device_region(device::PSY.Device)
    area = PSY.get_area(PSY.get_bus(device))
    isnothing(area) && throw(
        ArgumentError("$(PSY.get_name(device)) is on a bus with no area; a NEM device needs a bus in a region Area."),
    )
    return PSY.get_name(area)
end


"""
    is_non_scheduled(device) -> Bool

Whether `device` is a non-scheduled unit. Reads `schedule_type` from the device's
[`NEMRegistration`](@ref) when present, falling back to `get_ext(device)["non_scheduled"]`.

# Arguments
- `device`: any component.

# Returns
`Bool`.
"""
function is_non_scheduled(device)
    unit = nem_unit_data(device)
    !isnothing(unit) && !isnothing(unit.registration) && return unit.registration.schedule_type == ScheduleType.NON_SCHEDULED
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

Whether `dispatch_type` and `dispatch_subtype` (`DUDETAILSUMMARY`) identify a wholesale demand
response unit (`DISPATCHTYPE == "LOAD"` and `DISPATCHSUBTYPE == "WDR"`).

# Returns
`Bool`; `false` when either value is `missing`.
"""
function is_wholesale_demand_response(dispatch_type, dispatch_subtype)
    return isequal(dispatch_type, "LOAD") && isequal(dispatch_subtype, "WDR")
end

"""
    is_commissioned(device) -> Bool

Whether `device` is commissioned. Reads `commissioned` from the device's
[`NEMRegistration`](@ref) when present, falling back to `get_ext(device)["commissioned"]`
(defaulting to `true`).

# Returns
`Bool`.
"""
function is_commissioned(device)
    unit = nem_unit_data(device)
    !isnothing(unit) && !isnothing(unit.registration) && return unit.registration.commissioned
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


"""
    nem_dispatch_devices(sys) -> Vector{Device}

Collects every available device in `sys` whose type is in [`NEM_DISPATCH_DEVICE_TYPES`](@ref) and
that carries a [`NEMUnitData`](@ref), the NEMDE units that the dispatch limits apply to.

# Arguments
- `sys`: the `System` to collect from.

# Returns
A `Vector{Device}`.
"""
function nem_dispatch_devices(sys)
    devices = Device[]
    _foreach_nem_dispatch_device(d -> push!(devices, d), sys)
    return devices
end

# The devices of `sys` that can carry offers: generators, controllable loads and storage.
_bidding_devices(sys::PSY.System) = Iterators.flatten(
    (PSY.get_components(T, sys) for T in (PSY.Generator, PSY.ControllableLoad, PSY.Storage)),
)

# Calls `f` on each available device of type `T` in `sys` that carries NEM unit data, in order.
function _foreach_nem_dispatch_device_of(f::F, ::Type{T}, sys::PSY.System) where {F, T}
    for device in get_components(get_available, T, sys)
        has_nem_unit_data(device) && f(device)
    end
    return
end

# Calls `f` on each device `nem_dispatch_devices` collects, in the same order, without collecting them.
function _foreach_nem_dispatch_device(f::F, sys::PSY.System) where {F}
    foreach(T -> _foreach_nem_dispatch_device_of(f, T, sys), NEM_DISPATCH_DEVICE_TYPES)
    return
end
