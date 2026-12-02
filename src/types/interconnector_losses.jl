"""
    InterconnectorLossModel

One interconnector's NEMDE loss model for a single `EFFECTIVEDATE`/`VERSIONNO`, with loss factor
`lf(f) = loss_constant + loss_flow_coefficient * f + Σ_r demand_coefficients[r] * demand[r]`
linearised on `breakpoints` by [`loss_segments`](@ref). Models from
[`interconnector_loss_models`](@ref) are in MW; models attached by
[`attach_interconnector_losses!`](@ref) are per-unit of the system base power.

# Fields
- `interconnector`: `INTERCONNECTORID`.
- `from_region`/`to_region`: `REGIONFROM`/`REGIONTO`; flow is positive from `from_region` to `to_region`.
- `from_region_loss_share`: fraction of losses attributed to `from_region`.
- `loss_constant`: `LOSSCONSTANT`.
- `loss_flow_coefficient`: `LOSSFLOWCOEFFICIENT`.
- `demand_coefficients`: `REGIONID => DEMANDCOEFFICIENT`.
- `breakpoints`: `MWBREAKPOINT` values, ascending.
- `internal`: `InfrastructureSystems` bookkeeping.
"""
struct InterconnectorLossModel <: PSY.SupplementalAttribute
    interconnector::String
    from_region::String
    to_region::String
    from_region_loss_share::Float64
    loss_constant::Float64
    loss_flow_coefficient::Float64
    demand_coefficients::Dict{String, Float64}
    breakpoints::Vector{Float64}
    internal::IS.InfrastructureSystemsInternal
end


function InterconnectorLossModel(;
        interconnector::AbstractString,
        from_region::AbstractString,
        to_region::AbstractString,
        from_region_loss_share::Real,
        loss_constant::Real,
        loss_flow_coefficient::Real,
        demand_coefficients::AbstractDict,
        breakpoints::AbstractVector,
        internal::IS.InfrastructureSystemsInternal = IS.InfrastructureSystemsInternal(),
    )
    # JSON round-trips deliver demand_coefficients as Dict{String, Any} (JSON.jl doesn't know
    # the value type), hence the coercion here rather than a Dict{String, Float64} annotation.
    return InterconnectorLossModel(
        String(interconnector),
        String(from_region),
        String(to_region),
        Float64(from_region_loss_share),
        Float64(loss_constant),
        Float64(loss_flow_coefficient),
        Dict{String, Float64}(String(k) => Float64(v) for (k, v) in demand_coefficients),
        Float64.(breakpoints),
        internal,
    )
end


IS.get_internal(model::InterconnectorLossModel) = model.internal


"""
    loss_factor(model, flow, demand) -> Float64

`model`'s loss factor at `flow`, given `demand` (`REGIONID => value`), both in `model`'s units.
Regions absent from `demand` contribute zero.
"""
function loss_factor(model::InterconnectorLossModel, flow::Real, demand::AbstractDict)
    return model.loss_constant + model.loss_flow_coefficient * flow + loss_demand_coefficient(model, demand)
end


"""
    interconnector_losses(model, flow, demand) -> Float64

Losses on `model` at `flow`, in `model`'s units, given `demand` in `model`'s units: the integral
of `loss_factor(model, f, demand) - 1` over `[0, flow]`.
"""
function interconnector_losses(model::InterconnectorLossModel, flow::Real, demand::AbstractDict)
    linear = loss_factor(model, 0.0, demand) - 1.0
    return linear * flow + 0.5 * model.loss_flow_coefficient * flow^2
end


"""
    loss_curve_vertex_values(model, demand) -> Vector{Float64}

`model`'s dispatch loss at each of `model.breakpoints`, shifted to zero at zero flow when a chord
strictly brackets zero. Otherwise returns [`interconnector_losses`](@ref) at each breakpoint
unchanged.

# Arguments
- `model`: An [`InterconnectorLossModel`](@ref).
- `demand`: Regional demand values in the same units as `model`.

# Returns
Vertex losses in `model`'s units.
"""
function loss_curve_vertex_values(model::InterconnectorLossModel, demand::AbstractDict)
    breakpoints = model.breakpoints
    values = [interconnector_losses(model, bp, demand) for bp in breakpoints]
    crossing = findfirst(i -> breakpoints[i] < 0.0 < breakpoints[i + 1], 1:(length(breakpoints) - 1))
    isnothing(crossing) && return values
    # A chord is bracketting zero, we lift
    a, z = breakpoints[crossing:(crossing + 1)]
    return values .+ model.loss_flow_coefficient * a * z / 2
end

"""
    loss_segments(model, demand) -> Vector{NamedTuple}

`model`'s quadratic loss curve linearised on its own `MWBREAKPOINT`s, as
`(; from_mw, to_mw, slope)` per segment, ascending. `slope` is the chord of
[`interconnector_losses`](@ref) across the segment. Throws `ArgumentError` when `model` has fewer
than two breakpoints or duplicate adjacent breakpoints.
"""
function loss_segments(model::InterconnectorLossModel, demand::AbstractDict)
    length(model.breakpoints) < 2 && throw(
        ArgumentError(
            "interconnector $(model.interconnector) has $(length(model.breakpoints)) loss " *
                "breakpoint(s); at least 2 are needed to define a segment. Run " *
                "`populate(db, :LOSSMODEL, <from>, <to>)` and check the effective date.",
        ),
    )
    bps = model.breakpoints
    any(bps[i] == bps[i + 1] for i in 1:(length(bps) - 1)) && throw(
        ArgumentError(
            "interconnector $(model.interconnector) has duplicate adjacent loss breakpoints " *
                "$(bps) - cannot compute a segment slope. Check LOSSMODEL for the affected " *
                "EFFECTIVEDATE/VERSIONNO.",
        ),
    )
    return [
        (
            from_mw = bps[i],
            to_mw = bps[i + 1],
            slope = (
                interconnector_losses(model, bps[i + 1], demand) -
                    interconnector_losses(model, bps[i], demand)
            ) / (bps[i + 1] - bps[i]),
        )
            for i in 1:(length(bps) - 1)
    ]
end


"""
    _to_pu(model::InterconnectorLossModel, base_power::Real) -> InterconnectorLossModel

Rescales `model`'s MW-based fields to per-unit of `base_power`. `breakpoints` divide by
`base_power`; `loss_flow_coefficient` and `demand_coefficients` (both 1/MW) multiply by
`base_power`; `loss_constant` and `from_region_loss_share` are dimensionless and unchanged.
"""
function _to_pu(model::InterconnectorLossModel, base_power::Real)
    return InterconnectorLossModel(;
        interconnector = model.interconnector,
        from_region = model.from_region,
        to_region = model.to_region,
        from_region_loss_share = model.from_region_loss_share,
        loss_constant = model.loss_constant,
        loss_flow_coefficient = model.loss_flow_coefficient * base_power,
        demand_coefficients = Dict(k => v * base_power for (k, v) in model.demand_coefficients),
        breakpoints = model.breakpoints ./ base_power,
    )
end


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
