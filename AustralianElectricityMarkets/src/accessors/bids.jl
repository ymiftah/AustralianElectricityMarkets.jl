"""
    nem_offer_cost(device) -> Union{Nothing, NEMOfferCost}

The [`NEMOfferCost`](@ref) held in the [`NEMUnitData`](@ref) of `device`, or `nothing` for a device without NEM
unit data.

# Arguments
- `device`: any value.

# Returns
`Union{Nothing, NEMOfferCost}`.
"""
nem_offer_cost(::Any) = nothing

# A stock device's offer lives in its `NEMUnitData`.
function nem_offer_cost(device::PSY.Component)
    unit = nem_unit_data(device)
    return isnothing(unit) ? nothing : unit.offer
end


"""
    bid_value(component, bid, field::Symbol, start_time, len)

Reads `field` of `bid` (a [`NEMEnergyBid`](@ref), [`NEMFCASBid`](@ref), [`NEMTelemetry`](@ref),
[`NEMObservedState`](@ref), or other static/series-keyed NEM attribute on `component`) over `len`
steps from `start_time`. Static values and `nothing` are returned unchanged; series-backed fields
are read over the window into a `Vector`, converting 4-tuples to [`FastStartProfile`](@ref) or
[`FCASTrapeziumPoints`](@ref).

# Arguments
- `component`: the component holding `bid`.
- `bid`: the bid or attribute struct.
- `field`: the field name, such as `:max_avail` or `:fast_start_profile`.
- `start_time`: the first timestamp of the window.
- `len`: the number of steps.

# Returns
`nothing`, the static field value, or a `Vector` of length `len`.
"""
function bid_value(component, bid, field::Symbol, start_time, len::Integer)
    return bid_value(component, bid, Val(field), start_time, len)
end

# The window of a series key in its element type `T`; callers return static values unchanged.
function _bid_window_values(::Type{T}, component, key::IS.TimeSeriesKey, start_time, len::Integer) where {T}
    return IS.get_time_series_values(component, key; start_time, len)::Vector{T}
end

# Methods by field name, so each field's read is typed; the `Symbol` method above forwards here.
function bid_value(component, bid, ::Val{F}, start_time, len::Integer) where {F}
    value = getproperty(bid, F)
    value isa IS.StaticTimeSeriesKey || return value
    return _bid_window_values(Float64, component, value, start_time, len)
end

# Telemetry enablement pairs are held as `NTuple{2, Float64}` series.
function bid_value(component, bid, ::Val{:raise_reg_enablement}, start_time, len::Integer)
    value = bid.raise_reg_enablement
    value isa IS.StaticTimeSeriesKey || return value
    return _bid_window_values(NTuple{2, Float64}, component, value, start_time, len)
end

function bid_value(component, bid, ::Val{:lower_reg_enablement}, start_time, len::Integer)
    value = bid.lower_reg_enablement
    value isa IS.StaticTimeSeriesKey || return value
    return _bid_window_values(NTuple{2, Float64}, component, value, start_time, len)
end

function bid_value(component, bid, ::Val{:offer_curves}, start_time, len::Integer)
    value = bid.offer_curves
    value isa IS.StaticTimeSeriesKey || return value
    return _bid_window_values(PiecewiseStepData, component, value, start_time, len)
end

function bid_value(component, bid, ::Val{:fast_start_profile}, start_time, len::Integer)
    value = bid.fast_start_profile
    value isa IS.StaticTimeSeriesKey || return value
    raw = _bid_window_values(NTuple{4, Float64}, component, value, start_time, len)
    return FastStartProfile[FastStartProfile(t) for t in raw]
end

function bid_value(component, bid, ::Val{:trapezium}, start_time, len::Integer)
    value = bid.trapezium
    value isa IS.StaticTimeSeriesKey || return value
    raw = _bid_window_values(NTuple{4, Float64}, component, value, start_time, len)
    return FCASTrapeziumPoints[FCASTrapeziumPoints(t) for t in raw]
end


"""
    fcas_offer_key(component, service::BidType, side::OfferSide) -> Union{Nothing, IS.StaticTimeSeriesKey}

The key of the offer curve series of `component`'s FCAS bid for `service` on `side`, the `offer_curves`
field of its [`NEMFCASBid`](@ref), or `nothing` when `component` bids no such FCAS bid or has no
`FCASService` for `service`. Throws `ArgumentError` when that field is static rather than series-backed.

# Returns
`Union{Nothing, IS.StaticTimeSeriesKey}`.
"""
function fcas_offer_key(component, service::BidType, side::OfferSide)
    cost = nem_offer_cost(component)
    isnothing(cost) && return nothing
    isempty(_fcas_services(component, service)) && return nothing
    bids = get_fcas_bids(cost)
    i = findfirst(b -> b.service == service && _fcas_bid_side(component, b) == side, bids)
    isnothing(i) && return nothing
    offer = bids[i].offer_curves
    offer isa IS.StaticTimeSeriesKey || throw(
        ArgumentError(
            "\"$(get_name(component))\" has a static `offer_curves` field for $(string(service)); FCAS offers need a series-backed bid.",
        ),
    )
    return offer
end
