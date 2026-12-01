function _require_fcas_float(row, ::Val{field}) where {field}
    value = getproperty(row, field)
    ismissing(value) && throw(
        ArgumentError(
            "BIDPEROFFER_D.$field is missing for DUID $(row.DUID) - cannot build an " *
                "FCASTrapezium without it.",
        ),
    )
    return Float64(value)
end


IS.@scoped_enum(FCASBidDirection, NONE = 0, INCREMENTAL = 1, DECREMENTAL = 2, BOTH = 3)


@doc """
    FCASBidDirection

Which sides of an FCAS bid a device carries: `NONE`, `INCREMENTAL` (generation side),
`DECREMENTAL` (load side) or `BOTH`. Returned by [`fcas_bid_direction`](@ref).
""" FCASBidDirection


"""
    fcas_bid_direction(device, bid_type) -> FCASBidDirection

Which sides of a `bid_type` FCAS bid `device` carries, read from the [`NEMFCASBid`](@ref)s of its
[`NEMOfferCost`](@ref).

# Arguments
- `device`: any component.
- `bid_type`: the FCAS [`BidType`](@ref).

# Returns
An [`FCASBidDirection`](@ref).
"""
function fcas_bid_direction(device, bid_type::BidType)
    cost = nem_offer_cost(device)
    isnothing(cost) && return FCASBidDirection.NONE
    sides = Set{OfferSide}()
    for bid in get_fcas_bids(cost)
        bid.service == bid_type || continue
        side = _fcas_bid_side(device, bid)
        isnothing(side) || push!(sides, side)
    end
    has_inc, has_dec = OfferSide.GEN in sides, OfferSide.LOAD in sides
    has_inc && has_dec && return FCASBidDirection.BOTH
    has_inc && return FCASBidDirection.INCREMENTAL
    has_dec && return FCASBidDirection.DECREMENTAL
    return FCASBidDirection.NONE
end


"""
    _fcas_bid_side(device, bid::NEMFCASBid) -> Union{Nothing, OfferSide}

Maps `bid.direction` to an [`OfferSide`](@ref) for `device`: `OfferSide.LOAD` for a `LOAD` bid on a
`Storage` or `ControllableLoad`, `OfferSide.GEN` for a `GEN` or `BIDIRECTIONAL` bid on a
non-`ControllableLoad`, and `nothing` otherwise.
"""
function _fcas_bid_side(device, bid::NEMFCASBid)
    if bid.direction == BidDirection.LOAD
        return device isa PSY.ControllableLoad || device isa PSY.Storage ? OfferSide.LOAD : nothing
    end
    return device isa PSY.ControllableLoad ? nothing : OfferSide.GEN
end


"""
    _fcas_bid_modeled(device, bid_type) -> Bool

Returns `true` if `device`'s `bid_type` FCAS bid direction is supported: `INCREMENTAL` on a
non-`ControllableLoad`, `DECREMENTAL` on a `Storage` or `ControllableLoad`, or `BOTH` for a
regulation market on a `Storage`.
"""
function _fcas_bid_modeled(device, bid_type::BidType)
    direction = fcas_bid_direction(device, bid_type)
    direction == FCASBidDirection.INCREMENTAL && return !(device isa ControllableLoad)
    direction == FCASBidDirection.DECREMENTAL && return device isa Storage || device isa ControllableLoad
    direction == FCASBidDirection.BOTH && return device isa Storage && bid_type in FCAS_REGULATION_MARKETS
    return false
end


"""
    add_fcas_services!(sys; bid_types = FCAS_BID_TYPES) -> (added, excluded)

Adds one [`FCASService`](@ref) named `"<REGIONID>_<BIDTYPE>"` for each region and market in
`bid_types` with at least one available device carrying a supported [`NEMFCASBid`](@ref) direction
(`INCREMENTAL` on a non-load, `DECREMENTAL` on a `Storage` or `ControllableLoad`, or `BOTH` for
regulation on a `Storage`). Existing services of the same name are left unchanged on repeat calls;
bidders with unsupported directions are omitted and returned in `excluded`.

# Arguments
- `sys`: the `PowerSystems.System` holding device FCAS bids.
- `bid_types`: FCAS [`BidType`](@ref)s to add services for; defaults to [`FCAS_BID_TYPES`](@ref).

# Returns
`(added, excluded)`: `added::Vector{String}` of created service names, and
`excluded::Dict{String, Vector{String}}` mapping service names to omitted device names.
"""
function add_fcas_services!(sys; bid_types = FCAS_BID_TYPES)
    added = String[]
    excluded = Dict{String, Vector{String}}()
    for region in sort(get_name.(get_components(Area, sys)))
        candidates = _region_devices(sys, region; loads = true)
        for bid_type in bid_types
            name = fcas_service_name(region, bid_type)
            isnothing(get_component(FCASService, sys, name)) || continue
            # A device bids a market if it carries an FCAS bid on a side the formulation models.
            bidders = filter(d -> get_available(d) && fcas_bid_direction(d, bid_type) != FCASBidDirection.NONE, candidates)
            devices = filter(d -> _fcas_bid_modeled(d, bid_type), bidders)
            left_out = setdiff(get_name.(bidders), get_name.(devices))
            isempty(left_out) || (excluded[name] = sort(left_out))
            isempty(devices) && continue
            _add_nem_service!(sys, FCASService(; name = name, region = region, bid_type = bid_type), devices)
            push!(added, name)
        end
    end
    if !isempty(excluded)
        @warn "add_fcas_services!: left $(sum(length, values(excluded))) device(s) out of $(length(excluded)) FCAS market(s) - their bid direction is not modeled" excluded
    end
    return added, excluded
end
