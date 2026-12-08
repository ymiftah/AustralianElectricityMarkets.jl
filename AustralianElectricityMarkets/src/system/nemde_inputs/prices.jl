# The band prices of each energy, FCAS and MNSP bid, held as typed day-constants of the bid.


"""
    _day_band_prices(curves::Vector{PiecewiseStepData}, label::AbstractString) -> NTuple{10, Float64}

The band prices of `curves`, the offer curves of the dispatch intervals, padded with `0.0` to ten bands. Throws an
`ArgumentError` when `curves` is empty, the prices differ between intervals, or a curve has more than ten bands.

# Arguments
- `curves`: the offer curves, one per dispatch interval.
- `label`: names the bid in error messages.

# Returns
An `NTuple{10, Float64}`.
"""
function _day_band_prices(curves::Vector{PSY.PiecewiseStepData}, label::AbstractString)
    isempty(curves) && throw(ArgumentError("$label has no offer curve in the dispatch range"))
    y1 = PSY.get_y_coords(first(curves))
    length(y1) <= 10 || throw(ArgumentError("$label has $(length(y1)) bands, more than the ten NEMDE allows"))
    first_prices = ntuple(i -> i <= length(y1) ? Float64(y1[i]) : 0.0, 10)
    for i in 2:length(curves)
        y = PSY.get_y_coords(curves[i])
        y === y1 && continue
        length(y) <= 10 || throw(ArgumentError("$label has $(length(y)) bands, more than the ten NEMDE allows"))
        p = ntuple(j -> j <= length(y) ? Float64(y[j]) : 0.0, 10)
        p == first_prices || throw(
            ArgumentError("band prices of $label vary within the dispatch range; a NEMDE system covers one trading day"),
        )
    end
    return first_prices
end


"""
    _set_band_prices!(sys::PSY.System, grid = _nemde_grid(sys)) -> Nothing

Populates `band_prices` on each energy, FCAS and MNSP bid of `sys` via
[`_day_band_prices`](@ref), reading loss-factor-referred `energy_offer` curves for energy bids
and raw `offer_curves` for FCAS and MNSP bids. Repeat calls replace each bid with the same
prices; throws `ArgumentError` if prices vary across dispatch intervals or an FCAS bid's
`offer_curves` is static.

# Arguments
- `sys`: the `System` whose bids are updated.
- `grid`: the shared single-time-series timestamps; read from `sys` by default.

# Returns
`nothing`.
"""
function _set_band_prices!(sys::PSY.System, grid = _nemde_grid(sys))
    # The final stamp of the grid is not a dispatch interval.
    without_final_stamp(curves) = curves[1:(end - 1)]
    for device in _bidding_devices(sys)
        cost = nem_offer_cost(device)
        isnothing(cost) && continue
        for bid in copy(get_energy_bids(cost))
            side = _energy_offer_side(bid.direction)
            offer_view = _energy_offer_view(device, side)
            isnothing(offer_view) && continue
            prices = _day_band_prices(without_final_stamp(offer_view.curves), "$(PSY.get_name(device)) ENERGY $(side)")
            _set_energy_bid!(cost, _with_band_prices(bid, prices))
        end
        for bid in copy(get_fcas_bids(cost))
            isnothing(_fcas_bid_side(device, bid)) && continue
            curves = _values_on_grid(device, bid.offer_curves, grid; field = :offer_curves)
            prices = _day_band_prices(without_final_stamp(curves), "$(PSY.get_name(device)) $(bid.service) $(bid.direction)")
            _set_fcas_bid!(cost, _with_band_prices(bid, prices))
        end
    end
    for device in PSY.get_components(PSY.AreaInterchange, sys), bid in collect(PSY.get_supplemental_attributes(NEMMNSPBid, device))
        # A static curve is its own prices.
        curves = bid.offer_curves isa PSY.PiecewiseStepData ? [bid.offer_curves] : without_final_stamp(_values_on_grid(device, bid.offer_curves, grid))
        prices = _day_band_prices(curves, "$(PSY.get_name(device)) MNSP $(bid.direction)")
        PSY.remove_supplemental_attribute!(sys, device, bid)
        PSY.add_supplemental_attribute!(sys, device, _with_band_prices(bid, prices))
    end
    return
end

# `bid` with its `band_prices` replaced.
function _with_band_prices(bid::NEMEnergyBid, prices::NTuple{10, Float64})
    return NEMEnergyBid(;
        direction = bid.direction, offer_curves = bid.offer_curves, max_avail = bid.max_avail, roc_up = bid.roc_up,
        roc_down = bid.roc_down, fixed_load = bid.fixed_load, minimum_load = bid.minimum_load,
        fast_start_profile = bid.fast_start_profile, band_prices = prices,
    )
end

function _with_band_prices(bid::NEMFCASBid, prices::NTuple{10, Float64})
    return NEMFCASBid(;
        service = bid.service, direction = bid.direction, offer_curves = bid.offer_curves,
        max_avail = bid.max_avail, trapezium = bid.trapezium, band_prices = prices,
    )
end

function _with_band_prices(bid::NEMMNSPBid, prices::NTuple{10, Float64})
    return NEMMNSPBid(;
        direction = bid.direction, offer_curves = bid.offer_curves, max_avail = bid.max_avail,
        ramp_up = bid.ramp_up, fixed_load = bid.fixed_load, band_prices = prices,
    )
end
