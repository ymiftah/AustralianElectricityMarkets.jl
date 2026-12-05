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
    get_service(req::FCASRequirement) -> BidType

The FCAS market of an [`FCASRequirement`](@ref).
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
    get_max_avail(trapezium::FCASTrapezium) -> Float64

The maximum availability of an [`FCASTrapezium`](@ref).
"""
get_max_avail
