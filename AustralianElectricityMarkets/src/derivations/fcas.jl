const _RAISEREG = BidType.RAISEREG
const _LOWERREG = BidType.LOWERREG

"""
    other_regulation(bid_type::BidType) -> BidType

The other regulation market: `LOWERREG` for `RAISEREG` and `RAISEREG` for `LOWERREG`.

# Arguments
- `bid_type`: a regulation market.

# Returns
`BidType`.
"""
other_regulation(bid_type::BidType) = bid_type == _RAISEREG ? _LOWERREG : _RAISEREG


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


"""
    FCASOutcome(; service, offer, energy, target)

One side of a unit's FCAS offer and what a dispatch made of it in one interval, in any one unit (MW or
per-unit), as [`fcas_actual_availability`](@ref) reads it.

# Fields
- `service`: the FCAS market.
- `offer`: `(MaxAvail, EnablementMin, EnablementMax, UpperSlopeCoeff, LowerSlopeCoeff)` of the effective
  offer, the first five values of [`fcas_effective_offer`](@ref).
- `energy`: the energy target on the offer's axis: the net output of the unit, or one side's own output for a
  regulation offer of a bidirectional unit.
- `target`: the amount enabled.
"""
Base.@kwdef struct FCASOutcome
    service::BidType
    offer::NTuple{5, Float64}
    energy::Float64
    target::Float64
end


# The room `limit` leaves on a trapezium slope of `coefficient`, `Inf` for a vertical side.
_slope_room(room::Float64, coefficient::Float64) = iszero(coefficient) ? Inf : room / coefficient


"""
    fcas_actual_availability(service, outcomes, energy, upper_service; joint_ramping = NaN, bdu_ramping = Inf) -> Float64

The most a unit could have been enabled for in `service` at its energy target, with its other services as
enabled (AEMO *FCAS Model in NEMDE* §7.1). It is zero when `service` is not offered, and the least of:

1. the effective `MaxAvail`;
2. the two slopes of the effective trapezium, less the regulation enabled for a contingency service;
3. for a regulation service, what each contingency offer leaves within its joint capacity constraint;
4. for a regulation service, the joint ramping limit.

A regulation service offered on both sides of a bidirectional unit has the sum of what 1 and 2 leave on each
side, within the shared limits 3, 4 and `bdu_ramping`.

# Arguments
- `service`: the FCAS market.
- `outcomes`: the [`FCASOutcome`](@ref)s of the unit in every market it offers.
- `energy`: the unit's net energy target; consumption for a scheduled load.
- `upper_service`: the regulation market of the unit's upper slopes ([`fcas_upper_regulation_service`](@ref)).
- `joint_ramping`: the joint ramping limit of `service` ([`fcas_ramping_limits`](@ref)), `NaN` without one.
- `bdu_ramping`: the AGC ramping capability both sides of a bidirectional unit share, `Inf` without one.

# Returns
A `Float64` in the unit of `outcomes`.
"""
function fcas_actual_availability(
        service::BidType, outcomes::AbstractVector{FCASOutcome}, energy::Real, upper_service::BidType;
        joint_ramping::Real = NaN, bdu_ramping::Real = Inf,
    )
    net = Float64(energy)
    joint = Float64(joint_ramping)
    bdu = Float64(bdu_ramping)
    regulation = service in FCAS_REGULATION_MARKETS
    enabled(market) = sum(o.target for o in outcomes if o.service == market; init = 0.0)
    above, below = regulation ? (0.0, 0.0) : (enabled(upper_service), enabled(other_regulation(upper_service)))
    available = 0.0
    for o in outcomes
        o.service == service || continue
        max_avail, enablement_min, enablement_max, upper_slope, lower_slope = o.offer
        side = min(
            max_avail, _slope_room(enablement_max - o.energy - above, upper_slope),
            _slope_room(o.energy - enablement_min - below, lower_slope),
        )
        available += max(side, 0.0)
    end
    (regulation && available > 0.0) || return available
    upper = service == upper_service
    for o in outcomes
        o.service in FCAS_REGULATION_MARKETS && continue
        _, enablement_min, enablement_max, upper_slope, lower_slope = o.offer
        room = upper ? enablement_max - net - upper_slope * o.target : net - enablement_min - lower_slope * o.target
        available = min(available, room)
    end
    isnan(joint) || (available = min(available, upper ? joint - net : net - joint))
    return max(min(available, bdu), 0.0)
end
