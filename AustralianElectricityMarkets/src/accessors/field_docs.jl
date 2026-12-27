# Docstrings of the field accessors shared by several types, one per generic function.

"""
    get_bid_type(x) -> BidType

The market of `x`: a [`UnitTerm`](@ref), [`RegionTerm`](@ref) or [`FCASService`](@ref).
"""
get_bid_type

"""
    get_region(x) -> String

The `REGIONID` of `x`: a [`RegionTerm`](@ref), [`FCASRequirement`](@ref) or [`FCASService`](@ref).
"""
get_region
