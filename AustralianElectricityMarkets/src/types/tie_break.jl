"""
    EnergyTieBreak(; name, available = true, ext = Dict{String, Any}(),
        internal = InfrastructureSystemsInternal())

Service component grouping units participating in pro-rata energy tie-breaking.

# Fields
- `name`: the service name.
- `available`: whether the service is active.
- `ext`: free-form metadata dictionary.
- `internal`: `InfrastructureSystems` bookkeeping.
"""
mutable struct EnergyTieBreak <: PSY.Service
    name::String
    available::Bool
    ext::Dict{String, Any}
    internal::IS.InfrastructureSystemsInternal
end


function EnergyTieBreak(;
        name::AbstractString,
        available::Bool = true,
        ext::Dict{String, Any} = Dict{String, Any}(),
        internal::IS.InfrastructureSystemsInternal = IS.InfrastructureSystemsInternal(),
    )
    return EnergyTieBreak(String(name), available, ext, internal)
end


PSY.get_available(value::EnergyTieBreak) = value.available

PSY.set_available!(value::EnergyTieBreak, val) = value.available = val

PSY.get_ext(value::EnergyTieBreak) = value.ext

PSY.set_ext!(value::EnergyTieBreak, val) = value.ext = val

IS.get_internal(value::EnergyTieBreak) = value.internal
PSY.supports_time_series(::EnergyTieBreak) = false


"""
    TIE_BREAK_CVP_FACTOR

Constraint violation penalty factor (1e-6) of AEMO's tie-break constraint (`TBSlack1` and
`TBSlack2`, item 53 of the *Schedule of Constraint Violation Penalty Factors* v8.0). It is also
the price tolerance, in `\$/MWh` after loss-factor adjustment, within which two energy bands are
price-tied.
"""
const TIE_BREAK_CVP_FACTOR = 1.0e-6


"""
    TIE_BREAK_SERVICE_NAME

Name of the [`EnergyTieBreak`](@ref) service attached by [`nem_system`](@ref).
"""
const TIE_BREAK_SERVICE_NAME = "energy_tie_break"
