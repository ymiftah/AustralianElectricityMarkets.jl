IS.@scoped_enum(FCASBidDirection, NONE = 0, INCREMENTAL = 1, DECREMENTAL = 2, BOTH = 3)


@doc """
    FCASBidDirection

Which sides of an FCAS bid a device carries: `NONE`, `INCREMENTAL` (generation side),
`DECREMENTAL` (load side) or `BOTH`. Returned by [`fcas_bid_direction`](@ref).
""" FCASBidDirection


"""
    FCASTrapezium(; enablement_min, low_breakpoint, high_breakpoint, enablement_max, max_avail)

AEMO FCAS trapezium parameters for one device's offer into one FCAS market (AEMO, *FCAS Model
in NEMDE*, §2). Fields are in MW.

# Fields
- `enablement_min::Float64`: minimum energy output for FCAS enablement.
- `low_breakpoint::Float64`: energy output at which FCAS availability reaches `max_avail`.
- `high_breakpoint::Float64`: energy output at which FCAS availability begins ramping down.
- `enablement_max::Float64`: maximum energy output for FCAS enablement.
- `max_avail::Float64`: maximum FCAS availability.
"""
struct FCASTrapezium <: PSY.DeviceParameter
    enablement_min::Float64
    low_breakpoint::Float64
    high_breakpoint::Float64
    enablement_max::Float64
    max_avail::Float64
end


function FCASTrapezium(;
        enablement_min::Float64,
        low_breakpoint::Float64,
        high_breakpoint::Float64,
        enablement_max::Float64,
        max_avail::Float64,
    )
    return FCASTrapezium(enablement_min, low_breakpoint, high_breakpoint, enablement_max, max_avail)
end


"""
    get_enablement_min(trapezium::FCASTrapezium) -> Float64
    get_enablement_max(trapezium::FCASTrapezium) -> Float64

The lower and upper enablement limits of an [`FCASTrapezium`](@ref).
"""
get_enablement_min(value::FCASTrapezium) = value.enablement_min

@doc (@doc get_enablement_min) get_enablement_max(value::FCASTrapezium) = value.enablement_max

"""
    get_max_avail(trapezium::FCASTrapezium) -> Float64

The maximum availability of an [`FCASTrapezium`](@ref).
"""
get_max_avail(value::FCASTrapezium) = value.max_avail


"LowerSlopeCoeff, AEMO *FCAS Model in NEMDE* §3: `(low_breakpoint - enablement_min) / max_avail`."
get_lower_slope_coeff(t::FCASTrapezium) = iszero(t.max_avail) ? 0.0 : (t.low_breakpoint - t.enablement_min) / t.max_avail

"UpperSlopeCoeff, AEMO *FCAS Model in NEMDE* §3: `(enablement_max - high_breakpoint) / max_avail`."
get_upper_slope_coeff(t::FCASTrapezium) = iszero(t.max_avail) ? 0.0 : (t.enablement_max - t.high_breakpoint) / t.max_avail


"""
    _validate_fcas_trapezium(t::FCASTrapezium, context::Function) -> FCASTrapezium

Returns `t` if it is a well-formed FCAS bid trapezium (AEMO, *FCAS Model in NEMDE*, §2):
`enablement_min <= low_breakpoint <= high_breakpoint <= enablement_max` and `max_avail >= 0`.
Throws an `ArgumentError` naming the description `context()` returns otherwise; `context` is called only on failure.
"""
function _validate_fcas_trapezium(t::FCASTrapezium, context::F) where {F <: Function}
    ordered = t.enablement_min <= t.low_breakpoint <= t.high_breakpoint <= t.enablement_max
    (ordered && t.max_avail >= 0.0) && return t
    description = context()
    throw(
        ArgumentError(
            "Malformed FCAS trapezium for $description: requires EnablementMin <= LowBreakpoint <= " *
                "HighBreakpoint <= EnablementMax and MaxAvail >= 0, got EnablementMin = " *
                "$(t.enablement_min), LowBreakpoint = $(t.low_breakpoint), HighBreakpoint = " *
                "$(t.high_breakpoint), EnablementMax = $(t.enablement_max), MaxAvail = $(t.max_avail).",
        ),
    )
end


"""
    scale_fcas_trapezium(trapezium; agc_enablement_min = nothing, agc_enablement_max = nothing,
        agc_max_avail = nothing, uigf = nothing, is_regulation, zero_enablement_limits = false) -> FCASTrapezium

Applies AEMO *FCAS Model in NEMDE* §4 trapezium scaling to `trapezium` using regulation AGC
limits and ramping capability (§4.1, §4.2) and the semi-scheduled UIGF ceiling (§4.3). More
restrictive inputs tighten the corresponding bounds and shift breakpoints along the bid slopes
without clamping the result.

# Arguments
- `trapezium`: the offered `FCASTrapezium`.
- `agc_enablement_min`, `agc_enablement_max`: telemetered AGC enablement limits in `trapezium`'s
  units (regulation only; `nothing` or `0.0` is ignored unless `zero_enablement_limits` is `true`).
- `agc_max_avail`: telemetered AGC ramping capability (ramp rate × dispatch interval) in
  `trapezium`'s units (regulation only; `nothing` or `0.0` is ignored).
- `uigf`: semi-scheduled weather ceiling in `trapezium`'s units, or `nothing` for a scheduled
  unit (`0.0` clamps `enablement_max` to zero).
- `is_regulation`: whether `trapezium` is a `RAISEREG` or `LOWERREG` trapezium.
- `zero_enablement_limits`: whether to apply a `0.0` AGC enablement limit.

# Returns
An `FCASTrapezium`.
"""
function scale_fcas_trapezium(
        trapezium::FCASTrapezium;
        agc_enablement_min::Union{Nothing, Float64} = nothing,
        agc_enablement_max::Union{Nothing, Float64} = nothing,
        agc_max_avail::Union{Nothing, Float64} = nothing,
        uigf::Union{Nothing, Float64} = nothing,
        is_regulation::Bool,
        zero_enablement_limits::Bool = false,
    )
    lower_slope = get_lower_slope_coeff(trapezium)
    applies(limit) = !isnothing(limit) && (zero_enablement_limits || !iszero(limit))
    upper_slope = get_upper_slope_coeff(trapezium)

    new_enablement_min = get_enablement_min(trapezium)
    new_enablement_max = get_enablement_max(trapezium)
    new_max_avail = get_max_avail(trapezium)

    if is_regulation
        applies(agc_enablement_min) && (new_enablement_min = max(new_enablement_min, agc_enablement_min))
        applies(agc_enablement_max) && (new_enablement_max = min(new_enablement_max, agc_enablement_max))
        if !isnothing(agc_max_avail) && !iszero(agc_max_avail)
            new_max_avail = min(new_max_avail, agc_max_avail)
        end
    end
    isnothing(uigf) || (new_enablement_max = min(new_enablement_max, uigf))

    new_low_breakpoint = new_enablement_min + lower_slope * new_max_avail
    new_high_breakpoint = new_enablement_max - upper_slope * new_max_avail

    return FCASTrapezium(;
        enablement_min = new_enablement_min, low_breakpoint = new_low_breakpoint,
        high_breakpoint = new_high_breakpoint, enablement_max = new_enablement_max,
        max_avail = new_max_avail,
    )
end

"""
    FCASService(; name, available = true, region, bid_type, ext = Dict{String, Any}(),
        internal = InfrastructureSystemsInternal())

A `(REGIONID, BIDTYPE)` FCAS market service component attached to participating devices.

# Fields
- `name`: `"<REGIONID>_<BIDTYPE>"`.
- `available`: whether the service is active.
- `region`: the NEM region.
- `bid_type`: the FCAS market.
- `ext`: free-form metadata dictionary.
- `internal`: `InfrastructureSystems` bookkeeping.
"""
mutable struct FCASService <: PSY.Service
    name::String
    available::Bool
    region::String
    bid_type::BidType
    ext::Dict{String, Any}
    internal::IS.InfrastructureSystemsInternal
end


function FCASService(;
        name::AbstractString,
        available::Bool = true,
        region::AbstractString,
        bid_type::BidType,
        ext::Dict{String, Any} = Dict{String, Any}(),
        internal::IS.InfrastructureSystemsInternal = IS.InfrastructureSystemsInternal(),
    )
    return FCASService(String(name), available, String(region), bid_type, ext, internal)
end


PSY.get_available(value::FCASService) = value.available

PSY.set_available!(value::FCASService, val) = value.available = val

PSY.get_ext(value::FCASService) = value.ext

PSY.set_ext!(value::FCASService, val) = value.ext = val

PSY.supports_time_series(::FCASService) = false

get_region(value::FCASService) = value.region

get_bid_type(value::FCASService) = value.bid_type


"""
    fcas_service_name(region, bid_type) -> String
    fcas_service_name(device, bid_type) -> String

The name `"<REGIONID>_<BIDTYPE>"` of the [`FCASService`](@ref) for `bid_type` in `region`, or in
the area of `device`'s bus.

# Arguments
- `region`: an `Area` name.
- `device`: a `PowerSystems.Device` whose bus belongs to a region `Area`.
- `bid_type`: the FCAS market.

# Returns
A `String`.
"""
fcas_service_name(region::AbstractString, bid_type::BidType) = "$(region)_$(string(bid_type))"

function fcas_service_name(device::Device, bid_type::BidType)
    return fcas_service_name(device_region(device), bid_type)
end


IS.get_internal(value::FCASService) = value.internal

# Whether `device` has an `FCASService` attached for `bid_type`.
function _has_fcas_service(device::PSY.Device, bid_type::BidType)
    return any(svc -> svc isa FCASService && get_bid_type(svc) == bid_type, PSY.get_services(device))
end
