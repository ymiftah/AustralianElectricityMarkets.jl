"""
    loss_demand_coefficient(model::InterconnectorLossModel, demand::AbstractDict) -> Float64

The dimensionless demand term of an interchange's loss factor,
`Σ_r demand_coefficients[r] * demand[r]`, where `model` and `demand` share the same power units.
Regions absent from `demand` contribute zero.

# Arguments
- `model`: the interchange's [`InterconnectorLossModel`](@ref).
- `demand`: summed demand per region name, in `model`'s units.

# Returns
A dimensionless `Float64`.
"""
function loss_demand_coefficient(model::InterconnectorLossModel, demand::AbstractDict)::Float64
    return sum((c * get(demand, r, 0.0) for (r, c) in model.demand_coefficients); init = 0.0)
end
