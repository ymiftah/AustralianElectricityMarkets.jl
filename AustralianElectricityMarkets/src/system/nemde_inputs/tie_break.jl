# The tie-break scales of the price-tied energy bands and the EnergyTieBreak service over their units.


# Whether `device` has an energy bid on either side.
function _has_energy_offer(device::PSY.Component)
    cost = nem_offer_cost(device)
    return !isnothing(cost) && !isempty(get_energy_bids(cost))
end


"""
    _energy_offer_view(device, side::OfferSide) -> Union{Nothing, NamedTuple}

The energy offer of `device` on `side`, read from the `"energy_offer"` series of that side: its `side`, the
`timestamps` of the series and its `curves` (`PiecewiseStepData`, natural units). Returns `nothing` when
`device` has no NEM offer, no energy bid on `side`, or no offer series on `side`.

# Arguments
- `device`: the bidding device.
- `side`: the `OfferSide` to read.

# Returns
A `NamedTuple` with fields `side`, `timestamps` and `curves`, or `nothing`.
"""
function _energy_offer_view(device::PSY.Component, side::OfferSide)
    cost = nem_offer_cost(device)
    isnothing(cost) && return nothing
    isnothing(energy_bid(cost, side)) && return nothing
    name = energy_offer_series_name(side)
    PSY.has_time_series(device, PSY.SingleTimeSeries, name) || return nothing
    series = PSY.get_time_series_array(PSY.SingleTimeSeries, device, name)
    return (; side, timestamps = PSY.TimeSeries.timestamp(series), curves = collect(values(series)))
end


const _TieBandRow = @NamedTuple{
    side::OfferSide, region::String, device::PSY.Component, name::String, stamp::DateTime, band::Int, price::Float64, width::Float64,
}


# The energy offer curves of `device` on `side`, or `nothing` when absent.
function _energy_offer_curves(device::PSY.Component, side::OfferSide)
    cost = nem_offer_cost(device)
    (isnothing(cost) || isnothing(energy_bid(cost, side))) && return nothing
    name = energy_offer_series_name(side)
    PSY.has_time_series(device, PSY.SingleTimeSeries, name) || return nothing
    return PSY.get_time_series_values(PSY.SingleTimeSeries, device, name)::Vector{IS.PiecewiseStepData}
end

# The segment indices of `curves` with positive width in at least one interval.
function _active_segment_indices(curves::Vector{IS.PiecewiseStepData})
    isempty(curves) && return Int[]
    segments = length(PSY.get_x_coords(first(curves))) - 1
    return Int[
        k for k in 1:segments if any(curves) do curve
                x = PSY.get_x_coords(curve)
                return k + 1 <= length(x) && x[k + 1] > x[k]
        end
    ]
end


"""
    _tie_break_band_table(sys, grid) -> DataFrame

Collects energy offer bands of every available unit on `grid` with columns `side`, `region`,
`device`, `name`, `stamp`, `band`, `price` and `width` (MW), keeping only segments that have
positive width in at least one interval.

# Arguments
- `sys`: the `System` to read energy offers from.
- `grid`: the shared single-time-series timestamps.

# Returns
A `DataFrame`.
"""
function _tie_break_band_table(sys::PSY.System, grid)
    # Rows are collected in a vector, which is far cheaper to grow than a `DataFrame`.
    rows = _TieBandRow[]
    for device in PSY.get_available_components(PSY.StaticInjection, sys), side in (OfferSide.GEN, OfferSide.LOAD)
        curves = _energy_offer_curves(device, side)
        isnothing(curves) && continue
        region = device_region(device)
        _push_band_rows!(rows, side, region, device, grid, curves)
    end
    return DataFrame(rows)
end

# Appends one row per (interval, segment) of `device`'s offer `curves` on `grid`, for the segments with
# a positive width at some interval.
function _push_band_rows!(rows, side, region, device, grid, curves)
    name = PSY.get_name(device)
    active = _active_segment_indices(curves)
    for (stamp, curve) in zip(grid, curves), k in active
        x = PSY.get_x_coords(curve)
        push!(rows, (side, region, device, name, stamp, k, PSY.get_y_coords(curve)[k], x[k + 1] - x[k]))
    end
    return
end


"""
    tie_break_active_bands(sys) -> Set{Tuple{Bool, String, Int}}

The `(decremental, unit name, segment)` of each segment of a unit's offer curves with a positive width at some interval.

# Arguments
- `sys`: the system whose energy offer series are written.

# Returns
A `Set`.
"""
function tie_break_active_bands(sys::PSY.System)
    active = Set{Tuple{Bool, String, Int}}()
    for device in PSY.get_available_components(PSY.StaticInjection, sys), side in (OfferSide.GEN, OfferSide.LOAD)
        curves = _energy_offer_curves(device, side)
        isnothing(curves) && continue
        decremental = side == OfferSide.LOAD
        dname = PSY.get_name(device)
        for k in _active_segment_indices(curves)
            push!(active, (decremental, dname, k))
        end
    end
    return active
end


# The tied members of one (side, region, interval) group of bands, from its columns: the unit, band and tie-break
# scale of each band in a price-tied group, `w / w_ref` over the widest band of its group.
function _tie_break_scales(price, device, name, band, width)
    bands = [(; price = p, name = n, band = b) for (p, n, b) in zip(price, name, band)]
    tied = (; device = PSY.Component[], name = String[], band = Int[], scale = Float64[])
    for members in tie_groups(bands)
        reference_width = maximum(width[i] for i in members)
        for i in members
            push!(tied.device, device[i])
            push!(tied.name, name[i])
            push!(tied.band, band[i])
            push!(tied.scale, tie_break_scale(width[i], reference_width))
        end
    end
    return tied
end


"""
    _set_tie_break!(sys::PSY.System, grid = _nemde_grid(sys)) -> Nothing

Attaches per-interval tie-break scale series ([`tie_break_series_name`](@ref)) on `grid` for each
price-tied energy offer band and adds the [`EnergyTieBreak`](@ref) service
([`TIE_BREAK_SERVICE_NAME`](@ref)) across available units with energy bids. Throws
`ArgumentError` if a tied group is invalid.

# Arguments
- `sys`: the `System` to update.
- `grid`: the shared single-time-series timestamps; read from `sys` by default.

# Returns
`nothing`.
"""
function _set_tie_break!(sys::PSY.System, grid = _nemde_grid(sys))
    tied = @chain _tie_break_band_table(sys, grid) begin
        groupby([:side, :region, :stamp])
        combine([:price, :device, :name, :band, :width] => _tie_break_scales => AsTable)
    end
    stamps = collect(grid)
    position(stamp) = (stamp - first(grid)) ÷ step(grid) + 1
    for group in groupby(tied, [:side, :name, :band])
        # The scale is zero at the intervals where the band is not in a tied group.
        values = zeros(length(grid))
        values[position.(group.stamp)] .= group.scale
        (; side, device, band) = first(group)
        name = tie_break_series_name(band, side == OfferSide.LOAD)
        PSY.add_time_series!(sys, device, single_series(name, stamps, values, step(grid)))
    end
    devices = [d for d in PSY.get_available_components(PSY.StaticInjection, sys) if _has_energy_offer(d)]
    isempty(devices) || _add_nem_service!(sys, EnergyTieBreak(; name = TIE_BREAK_SERVICE_NAME), devices)
    return
end
