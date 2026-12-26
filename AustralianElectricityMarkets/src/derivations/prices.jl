"""
    ADMINISTERED_PRICE_CAP_BY_DATE

The administered price cap, in `\$/MWh`, in force from each `Date`, oldest first: 300, raised to 600 from
1 December 2022. The administered floor price of energy is its negative.
"""
const ADMINISTERED_PRICE_CAP_BY_DATE = [Date(2021, 7, 1) => 300.0, Date(2022, 12, 1) => 600.0]


"""
    PRICE_SCALING_FACTOR_LIMIT

The largest average loss factor that scales a price between two regions, and the inverse of the smallest
(`1.5`): the extreme ratio of the scaled prices AEMO published in June 2022.
"""
const PRICE_SCALING_FACTOR_LIMIT = 1.5


"""
    administered_price_cap(t::DateTime) -> Float64

The administered price cap of the dispatch interval ending at `t` (a `SETTLEMENTDATE`), from
[`ADMINISTERED_PRICE_CAP_BY_DATE`](@ref). It applies only while a region is in an administered price period.

# Arguments
- `t`: the `SETTLEMENTDATE` of the interval.

# Returns
A `\$/MWh` value. Throws `ArgumentError` for an interval before the first published cap.
"""
function administered_price_cap(t::DateTime)
    start = Date(t - DISPATCH_INTERVAL)
    index = findlast(p -> first(p) <= start, ADMINISTERED_PRICE_CAP_BY_DATE)
    isnothing(index) && throw(ArgumentError("no published administered price cap covers $t"))
    return last(ADMINISTERED_PRICE_CAP_BY_DATE[index])
end


"""
    PriceScalingLink(; from_region, to_region, flow, losses, from_region_loss_share)

The solved flow of one regulated interconnector, as [`regional_reference_prices`](@ref) reads it.

# Fields
- `from_region`, `to_region`: the regions it joins; `flow` is positive from the first to the second.
- `flow`: the solved flow, in MW.
- `losses`: the solved losses, in MW.
- `from_region_loss_share`: the share of the losses attributed to `from_region`.
"""
Base.@kwdef struct PriceScalingLink
    from_region::String
    to_region::String
    flow::Float64
    losses::Float64
    from_region_loss_share::Float64
end


# The net MW `region` receives over `links`, losses included.
function _net_receipt(links, region::AbstractString)
    received = 0.0
    for link in links
        received += region == link.from_region ? -link.flow - link.from_region_loss_share * link.losses :
            link.flow - (1.0 - link.from_region_loss_share) * link.losses
    end
    return received
end


# The average loss factor of the flow `sender` exports to `receiver` over `links`: MW sent per MW received,
# within `PRICE_SCALING_FACTOR_LIMIT`. `nothing` when `receiver` receives nothing.
function _average_loss_factor(links, sender::AbstractString, receiver::AbstractString)
    received = _net_receipt(links, receiver)
    received > 0.0 || return nothing
    sent = -_net_receipt(links, sender)
    sent > 0.0 || return PRICE_SCALING_FACTOR_LIMIT
    return clamp(sent / received, 1.0 / PRICE_SCALING_FACTOR_LIMIT, PRICE_SCALING_FACTOR_LIMIT)
end


# Scales the prices of the regions reached from `region`, whose own price is `price`, outwards along the
# interconnectors: exporters towards a capped region, importers from a floored one. `path` is the way there.
function _scale_neighbours!(prices, neighbours, region::String, price::Float64, path::Vector{String}, capped::Bool)
    for (other, links) in neighbours[region]
        other in path && continue
        factor = capped ? _average_loss_factor(links, other, region) : _average_loss_factor(links, region, other)
        isnothing(factor) && continue
        bound = capped ? price / factor : price * factor
        (capped ? prices[other] > bound : prices[other] < bound) || continue
        prices[other] = bound
        push!(path, other)
        _scale_neighbours!(prices, neighbours, other, bound, path, capped)
        pop!(path)
    end
    return
end


"""
    regional_reference_prices(rop, links; market_price_cap, administered_regions = (), administered_price_cap = Inf) -> Dict{String, Float64}

The regional reference price (`RRP`) of each region in one interval, from the prices the dispatch solved,
as AEMO processes them:

1. A price outside the Market Price Cap and the [`MARKET_PRICE_FLOOR`](@ref), or in an administered region
   outside the administered price cap and its negative, is set to that limit.
2. The price of a region whose flow over regulated interconnectors is towards a capped region is limited to
   the capped price divided by the average loss factor of that flow, and so on outwards. A region importing
   from a floored region is limited in the same way from below.

# Arguments
- `rop`: the solved price of each region, `REGIONID => \$/MWh`.
- `links`: a [`PriceScalingLink`](@ref) for each regulated interconnector.
- `market_price_cap`: the Market Price Cap, in `\$/MWh`.
- `administered_regions`: the regions in an administered price period.
- `administered_price_cap`: the cap of those regions, in `\$/MWh`.

# Returns
A `Dict` of `REGIONID => \$/MWh`.
"""
function regional_reference_prices(
        rop::AbstractDict{<:AbstractString, <:Real}, links;
        market_price_cap::Real, administered_regions = (), administered_price_cap::Real = Inf,
    )
    mpc = Float64(market_price_cap)
    apc = Float64(administered_price_cap)
    prices = Dict{String, Float64}()
    capped, floored = String[], String[]
    for (raw_region, raw_price) in rop
        region, price = String(raw_region), Float64(raw_price)
        administered = region in administered_regions
        cap = administered ? min(mpc, apc) : mpc
        floor = administered ? max(MARKET_PRICE_FLOOR, -apc) : MARKET_PRICE_FLOOR
        price > cap && push!(capped, region)
        price < floor && push!(floored, region)
        prices[region] = clamp(price, floor, cap)
    end
    (isempty(capped) && isempty(floored)) && return prices

    neighbours = Dict(region => Dict{String, Vector{PriceScalingLink}}() for region in keys(prices))
    for link in links
        haskey(prices, link.from_region) && haskey(prices, link.to_region) || continue
        push!(get!(() -> PriceScalingLink[], neighbours[link.from_region], link.to_region), link)
        push!(get!(() -> PriceScalingLink[], neighbours[link.to_region], link.from_region), link)
    end
    limits = copy(prices)
    foreach(region -> _scale_neighbours!(prices, neighbours, region, limits[region], [region], true), sort!(capped))
    foreach(region -> _scale_neighbours!(prices, neighbours, region, limits[region], [region], false), sort!(floored))
    return prices
end


"""
    fcas_reference_price(rop; market_price_cap, administered_price_cap = Inf) -> Float64

The FCAS `RRP` of one region and market from its solved price: no lower than zero, and no higher than the
Market Price Cap or, in an administered price period, the administered price cap.

# Arguments
- `rop`: the solved price, in `\$/MW` per hour.
- `market_price_cap`: the Market Price Cap.
- `administered_price_cap`: the administered price cap when one applies.

# Returns
A `Float64`.
"""
function fcas_reference_price(rop::Real; market_price_cap::Real, administered_price_cap::Real = Inf)
    return clamp(Float64(rop), 0.0, min(Float64(market_price_cap), Float64(administered_price_cap)))
end
