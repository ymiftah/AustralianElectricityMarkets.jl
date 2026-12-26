"""
    MARKET_PRICE_CAP_BY_FINANCIAL_YEAR

Published Market Price Cap (`\$/MWh`), by the `Date` its financial year starts (1 July).
Source: AEMC *Schedule of reliability settings, 2026-27 financial year*; earlier years are
AEMC's schedules for FY2021-22 to FY2024-25.
"""
const MARKET_PRICE_CAP_BY_FINANCIAL_YEAR = [
    Date(2021, 7, 1) => 15_100.0,
    Date(2022, 7, 1) => 15_500.0,
    Date(2023, 7, 1) => 16_600.0,
    Date(2024, 7, 1) => 17_500.0,
    Date(2025, 7, 1) => 20_300.0,
    Date(2026, 7, 1) => 23_200.0,
]


"""
    UNIT_RAMP_CVP_FACTOR

CVP factor (1155) of AEMO's Unit Ramp Rate constraint (`DeficitRampRate` and `SurplusRampRate`),
item 3 of the *Schedule of Constraint Violation Penalty Factors* v8.0.
"""
const UNIT_RAMP_CVP_FACTOR = 1155.0


"""
    INTERCONNECTOR_FLOW_CVP_FACTOR

CVP factor (1150) of AEMO's Interconnector Capacity Limit constraint, item 5 of the *Schedule of
Constraint Violation Penalty Factors* v8.0.
"""
const INTERCONNECTOR_FLOW_CVP_FACTOR = 1150.0


"""
    ENERGY_OFFER_CVP_FACTOR

CVP factor (1135) of AEMO's Total Band MW Offer constraint, item 8 of the *Schedule of Constraint
Violation Penalty Factors* v8.0.
"""
const ENERGY_OFFER_CVP_FACTOR = 1135.0


"""
    ENERGY_UIGF_CVP_FACTOR

CVP factor (385) of AEMO's semi-scheduled UIGF constraint, item 12 of the *Schedule of Constraint
Violation Penalty Factors* v8.0.
"""
const ENERGY_UIGF_CVP_FACTOR = 385.0


"""
    ENERGY_MAX_AVAIL_CVP_FACTOR

CVP factor (370) of AEMO's Unit MaxAvail constraint, item 14 of the *Schedule of Constraint
Violation Penalty Factors* v8.0.
"""
const ENERGY_MAX_AVAIL_CVP_FACTOR = 370.0


"""
    AREA_BALANCE_CVP_FACTOR

CVP factor (150) of AEMO's Regional Energy Demand Supply Balance constraint (`DeficitGen` and
`SurplusGen`), items 22 and 23 of the *Schedule of Constraint Violation Penalty Factors* v8.0.
"""
const AREA_BALANCE_CVP_FACTOR = 150.0


"""
    INTERCONNECTOR_ZERO_CVP_FACTOR

CVP factor (1160) of AEMO's Unit and Interconnector Zero constraint, item 1 of the *Schedule of
Constraint Violation Penalty Factors* v8.0.
"""
const INTERCONNECTOR_ZERO_CVP_FACTOR = 1160.0


"""
    FIXED_LOADING_CVP_FACTOR

CVP factor (380) of AEMO's Energy Inflexible Offer constraint, item 13 of the *Schedule of
Constraint Violation Penalty Factors* v8.0.
"""
const FIXED_LOADING_CVP_FACTOR = 380.0


"""
    FAST_START_CVP_FACTOR

CVP factor (1130) of AEMO's Fast Start Inflexibility Profile constraint, item 10 of the *Schedule of
Constraint Violation Penalty Factors* v8.0.
"""
const FAST_START_CVP_FACTOR = 1130.0


"""
    FCAS_CAPACITY_CVP_FACTOR

CVP factor (70) of AEMO's FCAS EnablementMin/EnablementMax constraint, item 24 of the *Schedule of
Constraint Violation Penalty Factors* v8.0.
"""
const FCAS_CAPACITY_CVP_FACTOR = 70.0


"""
    FCAS_RAMPING_CVP_FACTOR

CVP factor (155) of AEMO's FCAS Joint Ramping constraint, item 20 of the *Schedule of Constraint
Violation Penalty Factors* v8.0.
"""
const FCAS_RAMPING_CVP_FACTOR = 155.0


"""
    FCAS_MAXAVAIL_CVP_FACTOR

CVP factor (155) of AEMO's FCAS MaxAvail constraint, item 19 of the *Schedule of Constraint
Violation Penalty Factors* v8.0.
"""
const FCAS_MAXAVAIL_CVP_FACTOR = 155.0


"""
    FCAS_BDU_RAMPING_CVP_FACTOR

CVP factor (155) of AEMO's BDU Regulation FCAS SCADA Ramping constraint, item 21 of the
*Schedule of Constraint Violation Penalty Factors* v8.0.
"""
const FCAS_BDU_RAMPING_CVP_FACTOR = 155.0


const _BUILT_IN_CVP_FACTORS = Dict(
    "Interconnector Zero" => INTERCONNECTOR_ZERO_CVP_FACTOR,
)


"""
    constraint_cvp_factor(gc) -> Float64

Returns the CVP factor of `gc`: its `GENCONDATA` weight ([`get_constraint_weight`](@ref)), or the
factor of its limit type ([`INTERCONNECTOR_ZERO_CVP_FACTOR`](@ref)) when its `source` is
`"built-in"`.

# Arguments
- `gc`: a [`GenericConstraint`](@ref).

# Returns
A `Float64`. Throws an `ArgumentError` for a built-in constraint of an unknown limit type.
"""
function constraint_cvp_factor(gc::GenericConstraint)
    get_source(gc) == "built-in" || return get_constraint_weight(gc)
    limit_type = get_limit_type(gc)
    haskey(_BUILT_IN_CVP_FACTORS, limit_type) || throw(
        ArgumentError("built-in generic constraint $(get_name(gc)) has no CVP factor for limit type $(repr(limit_type))"),
    )
    return _BUILT_IN_CVP_FACTORS[limit_type]
end


"""
    MNSP_RAMP_CVP_FACTOR

AEMO MNSP ramp rate CVP factor (1155), item 4 of the Schedule of Constraint Violation Penalty Factors v8.0.
"""
const MNSP_RAMP_CVP_FACTOR = 1155.0


"""
    MNSP_OFFER_CVP_FACTOR

AEMO MNSP total offered MW CVP factor (1135), item 9 of the Schedule of Constraint Violation Penalty Factors v8.0.
"""
const MNSP_OFFER_CVP_FACTOR = 1135.0


"""
    MNSP_AVAILABILITY_CVP_FACTOR

AEMO MNSP availability CVP factor (365), item 16 of the Schedule of Constraint Violation Penalty Factors v8.0.
"""
const MNSP_AVAILABILITY_CVP_FACTOR = 365.0


"""
    _financial_year_start(t::DateTime) -> Date

The first day of the financial year of the dispatch interval ending at `t`. The interval ending
00:00 on 1 July runs 23:55-00:00 on 30 June, so it belongs to the earlier year.

# Returns
A `Date` on 1 July.
"""
function _financial_year_start(t::DateTime)
    start = t - DISPATCH_INTERVAL
    return Date(year(start) - (month(start) < 7), 7, 1)
end


"""
    financial_year_mpc(t::DateTime) -> Float64

The published Market Price Cap for the financial year of the dispatch interval ending at `t` (a
`SETTLEMENTDATE`). The interval ending 00:00 on 1 July runs 23:55-00:00 on 30 June, so it takes the
earlier year's cap.

# Returns
A `\$/MWh` value.
"""
function financial_year_mpc(t::DateTime)
    cap = published_market_price_cap(t)
    isnothing(cap) && throw(
        ArgumentError(
            "No published Market Price Cap covers $t; extend MARKET_PRICE_CAP_BY_FINANCIAL_YEAR " *
                "or supply a market_price_cap override.",
        ),
    )
    return cap
end


"""
    published_market_price_cap(t::DateTime) -> Union{Float64, Nothing}

[`financial_year_mpc`](@ref), or `nothing` where [`MARKET_PRICE_CAP_BY_FINANCIAL_YEAR`](@ref) has no cap for `t`.

# Arguments
- `t`: the end of the dispatch interval, a `SETTLEMENTDATE`.

# Returns
The cap in `\$/MWh`, or `nothing`.
"""
function published_market_price_cap(t::DateTime)
    year_start = _financial_year_start(t)
    index = findfirst(p -> first(p) == year_start, MARKET_PRICE_CAP_BY_FINANCIAL_YEAR)
    return isnothing(index) ? nothing : last(MARKET_PRICE_CAP_BY_FINANCIAL_YEAR[index])
end


"""
    MNSP_LOSSES_CVP_FACTOR

AEMO MNSP losses CVP factor (365), item 17 of the Schedule of Constraint Violation Penalty Factors v8.0.
"""
const MNSP_LOSSES_CVP_FACTOR = 365.0
