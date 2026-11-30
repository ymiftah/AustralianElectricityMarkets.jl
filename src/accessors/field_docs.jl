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
    get_terms(constraint::GenericConstraint) -> Vector{ConstraintTerm}

The left-hand-side [`ConstraintTerm`](@ref)s of a [`GenericConstraint`](@ref).
"""
get_terms

"""
    get_enablement_min(trapezium::FCASTrapezium) -> Float64
    get_enablement_max(trapezium::FCASTrapezium) -> Float64

The lower and upper enablement limits of an [`FCASTrapezium`](@ref), MW.
"""
get_enablement_min

@doc (@doc get_enablement_min) get_enablement_max

"""
    get_max_avail(x)

The maximum availability of `x`: MW for an [`FCASTrapezium`](@ref); the `MAXAVAIL` series key of a
[`NEMEnergyBid`](@ref) or [`NEMFCASBid`](@ref).
"""
get_max_avail

"""
    get_ramp_up_rate(trapezium::FCASTrapezium) -> Float64
    get_ramp_down_rate(trapezium::FCASTrapezium) -> Float64

The ramp rates an [`FCASTrapezium`](@ref) was scaled with, MW/min.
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

The offer-curve series key of a [`NEMEnergyBid`](@ref) or [`NEMFCASBid`](@ref): the cumulative price bands of
each interval.
"""
get_offer_curves

"""
    get_roc_up(bid::NEMEnergyBid)
    get_roc_down(bid::NEMEnergyBid)

The `ROCUP` and `ROCDOWN` ramp-rate series keys of a [`NEMEnergyBid`](@ref), MW/min.
"""
get_roc_up

@doc (@doc get_roc_up) get_roc_down

"""
    get_fixed_load(bid::NEMEnergyBid)

The `FIXEDLOAD` series key of a [`NEMEnergyBid`](@ref), MW, `NaN` where no fixed loading is offered.
"""
get_fixed_load

"""
    get_minimum_load(bid::NEMEnergyBid)

The `MINIMUMLOAD` series key of a [`NEMEnergyBid`](@ref), MW.
"""
get_minimum_load

"""
    get_fast_start_profile(bid::NEMEnergyBid)

The fast-start profile series key of a [`NEMEnergyBid`](@ref), see [`FastStartProfile`](@ref).
"""
get_fast_start_profile

"""
    get_daily_energy_constraint(bid::NEMEnergyBid)

The `DAILYENERGYCONSTRAINT` of a [`NEMEnergyBid`](@ref), MWh.
"""
get_daily_energy_constraint

"""
    get_normal_status(bid::NEMEnergyBid)

The `NORMALSTATUS` of a [`NEMEnergyBid`](@ref): whether the unit is normally on or off.
"""
get_normal_status

"""
    get_energy_limit(bid::NEMEnergyBid)

The energy-limit series key of a [`NEMEnergyBid`](@ref), MWh.
"""
get_energy_limit

"""
    get_trapezium(bid::NEMFCASBid)

The offered [`FCASTrapezium`](@ref) of a [`NEMFCASBid`](@ref).
"""
get_trapezium
