# The values the argument stage of a build computes for its model stage, held per container, not in the settings
# `ext` that a simulation copies and serializes. Included after the formulations whose types it stores.
mutable struct _BuildScratch
    # Generic constraints: the shared component lookup, the parameter series awaiting their containers, and two flags.
    component_lookup::Union{Nothing, _ConstraintComponentLookup}
    constraint_parameters::Vector{_ConstraintParameterRow}
    constraints_built::Bool
    absent_fcas_warned::Bool
    loss_models::Union{Nothing, Dict{String, InterconnectorLossModel}}
    # MNSP links: the modelled interconnectors and their shared band axis.
    mnsp_names::Set{String}
    mnsp_band_labels::Union{Nothing, Vector{String}}
    fcas_offer_groups::Dict{String, Vector{_FCASOfferGroup}}
    fast_start_rows::Dict{DataType, _FastStartRows}
    # Closed-loop runs: the step cache, each device's inputs and each state-dependent parameter's entries.
    closed_loop_cache::Union{Nothing, _ClosedLoopStepCache}
    closed_loop_inputs::Dict{Tuple{DataType, String}, AustralianElectricityMarkets.ClosedLoopInputs}
    closed_loop_entries::Dict{PSI.ParameterKey, Vector{_StateEntry}}
end

function _BuildScratch()
    return _BuildScratch(
        nothing, _ConstraintParameterRow[], false, false, nothing, Set{String}(), nothing,
        Dict{String, Vector{_FCASOfferGroup}}(), Dict{DataType, _FastStartRows}(), nothing,
        Dict{Tuple{DataType, String}, AustralianElectricityMarkets.ClosedLoopInputs}(),
        Dict{PSI.ParameterKey, Vector{_StateEntry}}(),
    )
end

# Held weakly, so a finished build's values go with its container.
const _BUILD_SCRATCH = WeakKeyDict{PSI.OptimizationContainer, _BuildScratch}()

function _build_scratch(container::PSI.OptimizationContainer)
    return get!(_BuildScratch, _BUILD_SCRATCH, container)
end
