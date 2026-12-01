# Docstrings of the field accessors shared by several types, one per generic function.

"""
    get_duid(term::UnitTerm) -> String

The `DUID` of the unit a [`UnitTerm`](@ref) refers to.
"""
get_duid

"""
    get_bid_type(x) -> BidType

The market of `x`: a [`UnitTerm`](@ref), [`RegionTerm`](@ref) or [`FCASService`](@ref).
"""
get_bid_type

"""
    get_factor(term::ConstraintTerm) -> Float64

The left-hand-side coefficient of a generic-constraint [`ConstraintTerm`](@ref).
"""
get_factor

"""
    get_interconnector(term::InterconnectorTerm) -> String

The `INTERCONNECTORID` an [`InterconnectorTerm`](@ref) refers to.
"""
get_interconnector

"""
    get_region(x) -> String

The `REGIONID` of `x`: a [`RegionTerm`](@ref), [`FCASRequirement`](@ref) or [`FCASService`](@ref).
"""
get_region

"""
    get_service(x) -> BidType

The FCAS market of `x`: an [`FCASRequirement`](@ref) or a [`NEMFCASBid`](@ref).
"""
get_service

"""
    get_sense(constraint::GenericConstraint) -> ConstraintSense

The [`ConstraintSense`](@ref) of a [`GenericConstraint`](@ref): `LE`, `GE` or `EQ`.
"""
get_sense

"""
    get_terms(constraint::GenericConstraint)

The left-hand-side [`ConstraintTerm`](@ref)s of a [`GenericConstraint`](@ref).
"""
get_terms

"""
    get_enablement_min(trapezium::FCASTrapezium) -> Float64
    get_enablement_max(trapezium::FCASTrapezium) -> Float64

The lower and upper enablement limits of an [`FCASTrapezium`](@ref).
"""
get_enablement_min

@doc (@doc get_enablement_min) get_enablement_max

"""
    get_max_avail(x)

The maximum availability of `x`: a `Float64` for an [`FCASTrapezium`](@ref), or the `MAXAVAIL`
static value or series key of a [`NEMEnergyBid`](@ref) or [`NEMFCASBid`](@ref).
"""
get_max_avail

"""
    get_ramp_up_rate(trapezium::FCASTrapezium) -> Union{Nothing, Float64}
    get_ramp_down_rate(trapezium::FCASTrapezium) -> Union{Nothing, Float64}

The bid `ROCUP` and `ROCDOWN` ramp rates of an [`FCASTrapezium`](@ref), or `nothing` when unset.
"""
get_ramp_up_rate

@doc (@doc get_ramp_up_rate) get_ramp_down_rate

"""
    get_direction(bid) -> BidDirection

The [`BidDirection`](@ref) of a [`NEMEnergyBid`](@ref) or [`NEMFCASBid`](@ref).
"""
get_direction

"""
    get_offer_curves(bid)

The offer-curve static `PiecewiseStepData` or series key of a [`NEMEnergyBid`](@ref) or
[`NEMFCASBid`](@ref).
"""
get_offer_curves

"""
    get_roc_up(bid::NEMEnergyBid)
    get_roc_down(bid::NEMEnergyBid)

The `ROCUP` and `ROCDOWN` ramp-rate static values or series keys of a [`NEMEnergyBid`](@ref), in
MW/min.
"""
get_roc_up

@doc (@doc get_roc_up) get_roc_down

"""
    get_fixed_load(bid::NEMEnergyBid)

The `FIXEDLOAD` static value, series key, or `nothing` of a [`NEMEnergyBid`](@ref), in MW (`NaN`
where unpublished).
"""
get_fixed_load

"""
    get_minimum_load(bid::NEMEnergyBid)

The `MINIMUMLOAD` static value, series key, or `nothing` of a [`NEMEnergyBid`](@ref), in MW.
"""
get_minimum_load

"""
    get_fast_start_profile(bid::NEMEnergyBid)

The [`FastStartProfile`](@ref) static value, series key, or `nothing` of a [`NEMEnergyBid`](@ref).
"""
get_fast_start_profile

"""
    get_daily_energy_constraint(bid::NEMEnergyBid)

The `DAILYENERGYCONSTRAINT` static value, series key, or `nothing` of a [`NEMEnergyBid`](@ref), in
MWh.
"""
get_daily_energy_constraint

"""
    get_normal_status(bid::NEMEnergyBid)

The `NORMALSTATUS` static `Bool`, series key, or `nothing` of a [`NEMEnergyBid`](@ref).
"""
get_normal_status

"""
    get_energy_limit(bid::NEMEnergyBid)

The `ENERGYLIMIT` static value, series key, or `nothing` of a [`NEMEnergyBid`](@ref), in MWh.
"""
get_energy_limit

"""
    get_trapezium(bid::NEMFCASBid) -> Union{IS.StaticTimeSeriesKey, FCASTrapeziumPoints}

The offered [`FCASTrapeziumPoints`](@ref) static value or series key of a [`NEMFCASBid`](@ref).
"""
get_trapezium
