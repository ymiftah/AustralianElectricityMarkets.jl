"""
    nem_offer_cost(device) -> Union{Nothing, NEMOfferCost}

The [`NEMOfferCost`](@ref) held in the [`NEMUnitData`](@ref) of `device`, or `nothing` for a device without NEM
unit data.

# Arguments
- `device`: any value.

# Returns
`Union{Nothing, NEMOfferCost}`.
"""
nem_offer_cost(::Any) = nothing

# A stock device's offer lives in its `NEMUnitData`.
function nem_offer_cost(device::PSY.Component)
    unit = nem_unit_data(device)
    return isnothing(unit) ? nothing : unit.offer
end
