"""
    other_regulation(bid_type::BidType) -> BidType

The other regulation market: `LOWERREG` for `RAISEREG` and `RAISEREG` for `LOWERREG`.

# Arguments
- `bid_type`: a regulation market.

# Returns
`BidType`.
"""
other_regulation(bid_type::BidType) = bid_type == BidType.RAISEREG ? BidType.LOWERREG : BidType.RAISEREG


"""
    FCAS_BAND_COUNT

The number of price bands of an FCAS offer, `BANDAVAIL1` to `BANDAVAIL10` of `BIDPEROFFER_D`.
"""
const FCAS_BAND_COUNT = 10


"""
    FCAS_INACTIVE_LIMIT_MW

Right-hand side magnitude, in MW, used to relax an inactive FCAS constraint row
(`+FCAS_INACTIVE_LIMIT_MW` for `<=` rows and `-FCAS_INACTIVE_LIMIT_MW` for `>=` rows).
"""
const FCAS_INACTIVE_LIMIT_MW = 1.0e5


"""
    fcas_upper_regulation_service(device) -> BidType

The regulation service entering `device`'s upper-slope (`<= EnablementMax`) FCAS rows:
`BidType.RAISEREG` for generators and storage, `BidType.LOWERREG` for `PSY.ControllableLoad`
(AEMO *FCAS Model in NEMDE* §6.1, §6.2).

# Arguments
- `device`: the device bidding FCAS.

# Returns
`BidType.RAISEREG` or `BidType.LOWERREG`.
"""
fcas_upper_regulation_service(::PSY.Device) = BidType.RAISEREG


fcas_upper_regulation_service(::PSY.ControllableLoad) = BidType.LOWERREG


"""
    fcas_offer_sides(direction) -> Tuple{Vararg{Bool}}

The `decremental` flag of each offer a device bidding in `direction` makes.

# Arguments
- `direction`: the [`FCASBidDirection`](@ref) of the device's offers.

# Returns
`(false,)` or `(true,)` for a single side, `(false, true)` for `BOTH`.
"""
function fcas_offer_sides(direction::FCASBidDirection)
    direction == FCASBidDirection.BOTH && return (false, true)
    return (direction == FCASBidDirection.DECREMENTAL,)
end


"""
    fcas_preconditions_ok(trap, total_band_width, energy_max_avail_gen, energy_max_avail_load, agc_status, is_regulation, decremental, storage) -> Bool

Checks AEMO *FCAS Model in NEMDE* §5 enablement pre-conditions for one FCAS offer: positive
`MaxAvail`, positive `total_band_width`, `EnablementMax >= EnablementMin`, enablement sign and
energy-availability bounds for `storage`/`decremental`, and non-zero `agc_status` for regulation
markets. An energy availability of `Inf` passes and `NaN` fails.

# Arguments
- `trap`: the effective FCAS trapezium of the interval.
- `total_band_width`: sum of the offer's non-negative band widths, in the units of `trap`.
- `energy_max_avail_gen`: generation-side energy availability in the units of `trap` (`Inf` for no limit).
- `energy_max_avail_load`: storage load-side energy availability in the units of `trap` (`Inf` for no limit; unused for non-storage).
- `agc_status`: AGC status (`0` disables regulation; `-1` when unknown).
- `is_regulation`: whether the service is a regulation market.
- `decremental`: whether the offer is on the load side.
- `storage`: whether the device is a `PowerSystems.Storage`.

# Returns
`Bool`.
"""
function fcas_preconditions_ok(
        trap::FCASTrapezium, total_band_width::Float64, energy_max_avail_gen::Float64,
        energy_max_avail_load::Float64, agc_status::Int, is_regulation::Bool, decremental::Bool, storage::Bool,
    )
    get_max_avail(trap) > 0.0 || return false
    total_band_width > 0.0 || return false
    get_enablement_max(trap) >= get_enablement_min(trap) || return false
    sign_ok = if storage
        !is_regulation || (decremental ? get_enablement_min(trap) <= 0.0 : get_enablement_max(trap) >= 0.0)
    else
        get_enablement_max(trap) >= 0.0
    end
    sign_ok || return false
    energy_ok = if storage
        load_ok = -energy_max_avail_load <= get_enablement_max(trap)
        gen_ok = energy_max_avail_gen >= get_enablement_min(trap)
        if !is_regulation
            load_ok && gen_ok
        elseif decremental
            load_ok
        else
            gen_ok
        end
    else
        energy_max_avail_gen >= get_enablement_min(trap)
    end
    energy_ok || return false
    return !(is_regulation && agc_status == 0)
end


"""
    fcas_effective_offer(trap, band_widths, enabled, inactive) -> NTuple{15, Float64}

One interval of an FCAS offer's effective series, in the unit of `trap`:
`(MaxAvail, EnablementMin, EnablementMax, UpperSlopeCoeff, LowerSlopeCoeff, w1, ..., w10)`, the first
three and the band widths in that unit and the two slope coefficients dimensionless, of the effective
trapezium `trap` and the band widths `band_widths`, zero-padded to [`FCAS_BAND_COUNT`](@ref).
An offer that is not `enabled` has zero `MaxAvail`, slopes and widths, and enablement limits
`-inactive` and `inactive`.

# Arguments
- `trap`: the effective FCAS trapezium of the interval, in any one unit (MW or per-unit); the slope coefficients are dimensionless.
- `band_widths`: the band widths of the offer, in the unit of `trap`, zero-padded to `FCAS_BAND_COUNT`.
- `enabled`: whether the offer is enabled in the interval.
- `inactive`: the enablement limit of a disabled offer, in the unit of `trap` (`FCAS_INACTIVE_LIMIT_MW` converted to it).

# Returns
`NTuple{15, Float64}`.
"""
function fcas_effective_offer(
        trap::FCASTrapezium, band_widths::NTuple{FCAS_BAND_COUNT, Float64}, enabled::Bool, inactive::Float64,
    )::NTuple{15, Float64}
    enabled || return (0.0, -inactive, inactive, 0.0, 0.0, ntuple(_ -> 0.0, FCAS_BAND_COUNT)...)
    return (
        get_max_avail(trap), get_enablement_min(trap), get_enablement_max(trap),
        get_upper_slope_coeff(trap), get_lower_slope_coeff(trap), band_widths...,
    )
end


"""
    fcas_ramping_limits(capability, bdu_capability, enabled, upper, fast_start, inactive, state::NEMUnitState) -> NTuple{2, Float64}

Returns `(joint, bdu)` regulation ramping limits for one interval in the units of `inactive`
(AEMO *FCAS Model in NEMDE* §6.1, §6.4). `joint` is [`fcas_ramping_limit`](@ref) when `enabled`,
[`fcas_ramping_active`](@ref), and not [`fast_start_ramp_exempt`](@ref), else `±inactive`; `bdu`
is `bdu_capability`, or `inactive` when zero.

# Arguments
- `capability`: AGC ramping capability over the interval, in the units of `inactive` (`0.0` when absent).
- `bdu_capability`: bidirectional AGC ramping capability in the units of `inactive` (`0.0` when absent; must not be `NaN`).
- `enabled`: whether the unit is enabled for the market in the interval.
- `upper`: whether `joint` is the upper form (`+`) or lower form (`-`).
- `fast_start`: whether the unit carries a fast-start inflexibility profile in the interval.
- `inactive`: inactive limit magnitude (`FCAS_INACTIVE_LIMIT_MW` in the units of `capability` and `state`).
- `state`: the [`NEMUnitState`](@ref) at the start of the interval, with `initial_mw` in the same units.

# Returns
`NTuple{2, Float64}`.
"""
function fcas_ramping_limits(
        capability::Float64, bdu_capability::Float64, enabled::Bool, upper::Bool, fast_start::Bool,
        inactive::Float64, state::NEMUnitState,
    )::NTuple{2, Float64}
    active = enabled && fcas_ramping_active(capability, state) && !fast_start_ramp_exempt(state, fast_start)
    joint = if active
        fcas_ramping_limit(capability, upper, state)
    elseif upper
        inactive
    else
        -inactive
    end
    bdu = iszero(bdu_capability) ? inactive : bdu_capability
    return (joint, bdu)
end
