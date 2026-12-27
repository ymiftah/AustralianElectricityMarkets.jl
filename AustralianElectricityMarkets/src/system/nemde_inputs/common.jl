const _NEMDE_SINGLE_INTERVAL_KEY = "nemde_single_interval"

_is_single_interval_padded(sys::PSY.System) = get(_system_ext(sys), _NEMDE_SINGLE_INTERVAL_KEY, false) === true

_interval_hours(resolution::Dates.Period) = Dates.value(Millisecond(resolution)) / 3_600_000
_interval_hours(resolution::Dates.Millisecond) = Dates.value(resolution) / 3_600_000

"""
    _dispatch_interval_stamps(sys::PSY.System) -> Vector{DateTime}

The interval-ending stamps of the dispatch intervals of `sys`, five minutes apart. Returns all
stamps of the system's `SingleTimeSeries`, or only the first stamp when the system was built for
a single interval and padded to two points for `InfrastructureSystems`.

# Arguments
- `sys`: the system whose `SingleTimeSeries` define the intervals.

# Returns
A `Vector{DateTime}` of the dispatch interval stamps.
"""
function _dispatch_interval_stamps(sys::PSY.System)
    initial, n = PSY.check_time_series_consistency(sys, PSY.SingleTimeSeries)
    count = _is_single_interval_padded(sys) ? 1 : n
    return collect(initial .+ (0:(count - 1)) .* DISPATCH_INTERVAL)
end


# Refuses single time series that are not at the dispatch interval, which every NEMDE input is derived on.
function _check_nemde_resolution(sys::PSY.System)
    resolutions = PSY.get_time_series_resolutions(sys; time_series_type = PSY.SingleTimeSeries)
    others = [r for r in resolutions if r != DISPATCH_INTERVAL]
    isempty(others) || throw(
        ArgumentError(
            "the NEMDE inputs are derived on $(DISPATCH_INTERVAL) dispatch intervals, but the system has single time " *
                "series at $(join((string(Dates.canonicalize(Dates.CompoundPeriod(r))) for r in others), ", ")); build it with nem_system(db, NEMDEConfiguration(); date_range)",
        ),
    )
    return
end


# The grid every single time series of `sys` sits on: their shared first timestamp, length and resolution.
function _nemde_grid(sys::PSY.System)
    initial, n = PSY.check_time_series_consistency(sys, PSY.SingleTimeSeries)
    resolutions = PSY.get_time_series_resolutions(sys; time_series_type = PSY.SingleTimeSeries)
    # A system without single time series has an empty grid.
    resolution = isempty(resolutions) ? DISPATCH_INTERVAL : only(resolutions)
    return initial:resolution:(initial + (n - 1) * resolution)
end

# The values of a bid or telemetry field of `device` on `grid`: `absent` repeated for a `nothing` field, a static
# value repeated, and a series key read from storage. With `field` given, the value must be a series key and a
# static one throws, naming `field`.
function _values_on_grid(device, value, grid; absent = NaN, field::Union{Nothing, Symbol} = nothing)
    n = length(grid)
    if !isnothing(field) && !(value isa IS.StaticTimeSeriesKey)
        throw(
            ArgumentError(
                "\"$(PSY.get_name(device))\" has a static `$(field)` field; the NEMDE inputs need series-backed " *
                    "bid inputs (offer curves included), as set_market_bids! writes them.",
            ),
        )
    end
    isnothing(value) && return fill(absent, n)
    value isa IS.StaticTimeSeriesKey || return fill(value isa Real ? Float64(value) : value, n)
    series = IS.get_time_series_values(device, value; start_time = first(grid), len = n)
    return eltype(series) <: Real ? Float64.(series) : series
end

# `field` of `device`'s energy bid on `side` on `grid`; `NaN` where the device has no bid on that side or the bid has no field.
function _energy_bid_values(device, side::OfferSide, field::Symbol, grid)
    bid = energy_bid(nem_offer_cost(device), side)
    return _values_on_grid(device, isnothing(bid) ? nothing : getproperty(bid, field), grid)
end

"""
    energy_bid(cost, side::OfferSide) -> Union{Nothing, NEMEnergyBid}

The [`NEMEnergyBid`](@ref) of `cost` on `side`, or `nothing` when it has none.

# Arguments
- `cost`: the unit's [`NEMOfferCost`](@ref), or `nothing` for a device without one, see [`nem_offer_cost`](@ref).
- `side`: the offer side, `OfferSide.GEN` or `OfferSide.LOAD`.

# Returns
`Union{Nothing, NEMEnergyBid}`.
"""
function energy_bid(cost::NEMOfferCost, side::OfferSide)
    i = findfirst(b -> _energy_offer_side(b.direction) == side, get_energy_bids(cost))
    return isnothing(i) ? nothing : get_energy_bids(cost)[i]
end

energy_bid(::Nothing, ::OfferSide) = nothing

# The loss factor that refers `side`'s prices to the reference node, from the unit's registration.
function _loss_factor(device, side::OfferSide)
    registration = get_registration(device)
    return side == OfferSide.LOAD ? registration.load_loss_factor : registration.gen_loss_factor
end


"The directions of an MNSP link, `(\"forward\", \"reverse\")`, as [`attach_mnsp_offers!`](@ref) names them."
const MNSP_DIRECTIONS = ("forward", "reverse")


"""
    mnsp_bid(device::PSY.AreaInterchange, direction::AbstractString) -> Union{Nothing, NEMMNSPBid}

The [`NEMMNSPBid`](@ref) of the MNSP `device` for `direction`, or `nothing` when it has none. Throws
`ArgumentError` when the device carries more than one bid for that direction.

# Arguments
- `device`: the MNSP interconnector.
- `direction`: `"forward"` or `"reverse"`, see [`MNSP_DIRECTIONS`](@ref).

# Returns
`Union{Nothing, NEMMNSPBid}`.
"""
function mnsp_bid(device::PSY.AreaInterchange, direction::AbstractString)
    direction == "forward" && return mnsp_bid(device, MNSPDirection.FORWARD)
    direction == "reverse" && return mnsp_bid(device, MNSPDirection.REVERSE)
    throw(ArgumentError("MNSP direction must be \"forward\" or \"reverse\", got \"$direction\""))
end

"""
    mnsp_bid(device::PSY.AreaInterchange, direction::MNSPDirection) -> Union{Nothing, NEMMNSPBid}

The [`NEMMNSPBid`](@ref) of the MNSP `device` for `direction`, or `nothing` when it has none. Throws
`ArgumentError` when the device carries more than one bid for that direction.
"""
function mnsp_bid(device::PSY.AreaInterchange, direction::MNSPDirection)
    bids = [b for b in (PSY.get_supplemental_attributes(NEMMNSPBid, device)::Vector{NEMMNSPBid}) if b.direction == direction]
    isempty(bids) && return nothing
    length(bids) == 1 || throw(
        ArgumentError(
            "AreaInterchange \"$(PSY.get_name(device))\" carries $(length(bids)) NEMMNSPBid for its " *
                "$(lowercase(string(direction))) link; it requires one.",
        ),
    )
    return only(bids)
end
