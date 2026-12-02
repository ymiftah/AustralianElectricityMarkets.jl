"""
    template_nemde(;
        interconnectors = :losses, fcas = true, constraints = true, tie_break = true,
        exclude_constraints = Dict{String, Symbol}(), loss_breakpoints = nothing,
    ) -> PSI.ProblemTemplate

Builds a `PSI.ProblemTemplate` for NEMDE dispatch over `PSI.AreaBalancePowerModel` regions with
[`NEMDispatch`](@ref) for [`NEM_DISPATCH_DEVICE_TYPES`](@ref), `PSI.StaticPowerLoad` demand, and
configurable interconnector, FCAS, generic-constraint and tie-break models. Presets
[`template_energy_only`](@ref), [`template_interconnected`](@ref), [`template_losses`](@ref),
[`template_fcas`](@ref) and [`template_constraints`](@ref) call this builder with fixed options.

# Arguments
- `interconnectors`: `:losses` ([`NEMInterconnectorLoss`](@ref)), `:lossless`
  ([`NEMInterconnectorLossless`](@ref)), or `:none`.
- `fcas`: whether to include [`FCASMarket`](@ref) for `FCASService`.
- `constraints`: `true` for all `GenericConstraint`s, `:fcas_requirements` for FCAS requirement
  constraints only (requires `fcas = true`), or `false` for none.
- `tie_break`: whether to include [`TieBreakMarket`](@ref) for `EnergyTieBreak`.
- `exclude_constraints`: mapping from `GenericConstraint` names to skip reasons excluded without
  modifying the system (requires `constraints !== false`).
- `loss_breakpoints`: `nothing` to keep all loss-model breakpoints, or an integer `N >= 2`
  keeping at most `N` evenly thinned breakpoints including endpoints (requires
  `interconnectors = :losses`).

# Returns
A `PSI.ProblemTemplate`.
"""
function template_nemde(;
        interconnectors::Symbol = :losses,
        fcas::Bool = true,
        constraints::Union{Bool, Symbol} = true,
        tie_break::Bool = true,
        exclude_constraints::AbstractDict{<:AbstractString, Symbol} = Dict{String, Symbol}(),
        loss_breakpoints::Union{Nothing, Integer} = nothing,
    )
    _validate_template_arguments(interconnectors, fcas, constraints, exclude_constraints, loss_breakpoints)
    template = PSI.ProblemTemplate(
        PSI.NetworkModel(PSI.AreaBalancePowerModel; use_slacks = true, duals = [PSI.CopperPlateBalanceConstraint]),
    )
    for T in NEM_DISPATCH_DEVICE_TYPES
        PSI.set_device_model!(template, T, NEMDispatch)
    end
    PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
    interchange = _interchange_model(interconnectors, loss_breakpoints)
    isnothing(interchange) || PSI.set_device_model!(template, interchange)
    if fcas
        PSI.set_service_model!(
            template,
            PSI.ServiceModel(FCASService, FCASMarket; duals = [FCASJointCapacityConstraint], use_slacks = true),
        )
    end
    if constraints !== false
        scope = constraints === :fcas_requirements ? :fcas_requirements : :all
        PSI.set_service_model!(template, _generic_constraint_model(exclude_constraints; scope))
    end
    if tie_break
        PSI.set_service_model!(template, PSI.ServiceModel(EnergyTieBreak, TieBreakMarket))
    end
    return template
end


# Throws `ArgumentError` for a combination of `template_nemde` keywords that does not build a template.
function _validate_template_arguments(
        interconnectors::Symbol, fcas::Bool, constraints::Union{Bool, Symbol},
        exclude_constraints::AbstractDict, loss_breakpoints::Union{Nothing, Integer},
    )
    interconnectors in (:none, :lossless, :losses) ||
        throw(ArgumentError("interconnectors must be :none, :lossless or :losses, got :$interconnectors"))
    constraints in (true, false, :fcas_requirements) ||
        throw(ArgumentError("constraints must be true, false or :fcas_requirements, got $(repr(constraints))"))
    constraints === :fcas_requirements && !fcas &&
        throw(ArgumentError("constraints = :fcas_requirements needs the FCAS service model; set fcas = true"))
    constraints === false && !isempty(exclude_constraints) &&
        throw(ArgumentError("exclude_constraints needs the GenericConstraint model; set constraints to true or :fcas_requirements"))
    if !isnothing(loss_breakpoints)
        interconnectors === :losses ||
            throw(ArgumentError("loss_breakpoints thins the loss model; set interconnectors = :losses"))
        loss_breakpoints >= 2 || throw(ArgumentError("loss_breakpoints must be at least 2, got $loss_breakpoints"))
    end
    return
end


# The interchange device model of `interconnectors`, or `nothing` for `:none`. The breakpoint cap is an attribute,
# read when the interchanges are built.
function _interchange_model(interconnectors::Symbol, loss_breakpoints::Union{Nothing, Integer})
    interconnectors === :none && return nothing
    interconnectors === :lossless && return PSI.DeviceModel(PSY.AreaInterchange, NEMInterconnectorLossless)
    attributes = isnothing(loss_breakpoints) ? Dict{String, Any}() : Dict{String, Any}("loss_breakpoints" => Int(loss_breakpoints))
    return PSI.DeviceModel(PSY.AreaInterchange, NEMInterconnectorLoss; attributes)
end


"""
    template_energy_only() -> PSI.ProblemTemplate

Builds an energy-only dispatch template with [`NEMDispatch`](@ref) participants and
`PSI.StaticPowerLoad` demand, without interconnectors, FCAS, generic constraints or tie-break.

# Returns
A `PSI.ProblemTemplate`.
"""
function template_energy_only()
    return template_nemde(; interconnectors = :none, fcas = false, constraints = false, tie_break = false)
end


"""
    template_interconnected() -> PSI.ProblemTemplate

Builds an energy dispatch template with lossless `PSY.AreaInterchange` flow limits
([`NEMInterconnectorLossless`](@ref)), without losses, FCAS, generic constraints or tie-break.

# Returns
A `PSI.ProblemTemplate`.
"""
function template_interconnected()
    return template_nemde(; interconnectors = :lossless, fcas = false, constraints = false, tie_break = false)
end


"""
    template_losses(; loss_breakpoints = nothing) -> PSI.ProblemTemplate

Builds an energy dispatch template with dynamic interconnector losses
([`NEMInterconnectorLoss`](@ref)), without FCAS, generic constraints or tie-break.

# Arguments
- `loss_breakpoints`: `nothing`, or an integer `N >= 2` capping breakpoints per loss model, as in
  [`template_nemde`](@ref).

# Returns
A `PSI.ProblemTemplate`.
"""
function template_losses(; loss_breakpoints::Union{Nothing, Integer} = nothing)
    return template_nemde(;
        interconnectors = :losses, fcas = false, constraints = false, tie_break = false, loss_breakpoints,
    )
end


"""
    template_fcas(; loss_breakpoints = nothing) -> PSI.ProblemTemplate

Builds an energy and FCAS dispatch template with [`NEMInterconnectorLoss`](@ref),
[`FCASMarket`](@ref) and FCAS-requirement `GenericConstraint`s (`constraints = :fcas_requirements`),
without other generic constraints or tie-break.

# Arguments
- `loss_breakpoints`: `nothing`, or an integer `N >= 2` capping breakpoints per loss model, as in
  [`template_nemde`](@ref).

# Returns
A `PSI.ProblemTemplate`.
"""
function template_fcas(; loss_breakpoints::Union{Nothing, Integer} = nothing)
    return template_nemde(;
        interconnectors = :losses, fcas = true, constraints = :fcas_requirements, tie_break = false, loss_breakpoints,
    )
end


"""
    template_constraints(; exclude_constraints = Dict{String, Symbol}(), loss_breakpoints = nothing) -> PSI.ProblemTemplate

Builds an energy dispatch template with [`NEMInterconnectorLoss`](@ref) and all
`GenericConstraint`s, without FCAS or tie-break. Constraints containing FCAS terms are reported by
[`template_skipped_constraints`](@ref) as `:unmodeled_fcas_service`.

# Arguments
- `exclude_constraints`: as in [`template_nemde`](@ref).
- `loss_breakpoints`: `nothing`, or an integer `N >= 2` capping breakpoints per loss model, as in
  [`template_nemde`](@ref).

# Returns
A `PSI.ProblemTemplate`.
"""
function template_constraints(;
        exclude_constraints::AbstractDict{<:AbstractString, Symbol} = Dict{String, Symbol}(),
        loss_breakpoints::Union{Nothing, Integer} = nothing,
    )
    return template_nemde(;
        interconnectors = :losses, fcas = false, constraints = true, tie_break = false,
        exclude_constraints, loss_breakpoints,
    )
end


"""
    _generic_constraint_model(exclude_constraints; scope = :all) -> PSI.ServiceModel

The aggregated `GenericConstraint` service model of [`template_nemde`](@ref). Its `"filter_function"` attribute
leaves the constraints named in `exclude_constraints` and the constraints outside `scope` out of PSI's per-name
expansion, and its `"excluded_constraints"` and `"constraint_scope"` attributes record the exclusions and the scope.
"""
function _generic_constraint_model(exclude_constraints::AbstractDict{<:AbstractString, Symbol}; scope::Symbol = :all)
    excluded = Dict{String, Symbol}(exclude_constraints)
    return PSI.ServiceModel(
        GenericConstraint, LinearFactorLimit; duals = [NEMConstraintLimit], use_slacks = true,
        attributes = Dict{String, Any}(
            "filter_function" => gc -> !haskey(excluded, PSY.get_name(gc)) && _in_constraint_scope(gc, scope),
            "excluded_constraints" => excluded,
            "constraint_scope" => scope,
        ),
    )
end


"""
    _in_constraint_scope(gc, scope) -> Bool

Whether `gc` belongs to the constraint scope `scope`: every constraint for `:all`, and only those carrying
FCAS requirements for `:fcas_requirements`.

# Returns
`Bool`.
"""
function _in_constraint_scope(gc::GenericConstraint, scope::Symbol)
    scope === :all && return true
    scope === :fcas_requirements || throw(ArgumentError("unknown constraint scope :$scope; choose :all or :fcas_requirements"))
    return !isempty(AustralianElectricityMarkets.get_fcas_requirements(gc))
end


"""
    _has_device_model(template, ::Type{T}) -> Bool

Whether `template` models a device or branch whose component type is a subtype of `T`.

# Returns
`Bool`.
"""
function _has_device_model(template::PSI.ProblemTemplate, ::Type{T}) where {T}
    models = Iterators.flatten((values(PSI.get_device_models(template)), values(PSI.get_branch_models(template))))
    return any(m -> PSI.get_component_type(m) <: T, models)
end


"""
    _has_interconnector_loss_model(template) -> Bool

Whether `template` models a `PSY.AreaInterchange` under [`NEMInterconnectorLoss`](@ref).

# Returns
`Bool`.
"""
function _has_interconnector_loss_model(template::PSI.ProblemTemplate)
    return any(
        m -> PSI.get_component_type(m) <: PSY.AreaInterchange && PSI.get_formulation(m) <: NEMInterconnectorLoss,
        values(PSI.get_branch_models(template)),
    )
end


"""
    _has_service_model(template, ::Type{T}) -> Bool

Whether `template` models a service whose component type is a subtype of `T`.

# Returns
`Bool`.
"""
function _has_service_model(template::PSI.ProblemTemplate, ::Type{T}) where {T}
    return any(m -> PSI.get_component_type(m) <: T, values(PSI.get_service_models(template)))
end
