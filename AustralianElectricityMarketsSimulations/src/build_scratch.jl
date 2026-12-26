# Per-container sidecar state kept outside `Settings.ext` (which PSI copies and serializes).
# Split into transient build-stage state (dropped when `PSI.build_model!` completes) and persistent
# runtime state (retained across simulation steps). Both registries stay `WeakKeyDict`s so stock
# `DecisionModel`/`EmulationModel` runs and `rebuild_model = true` builds never leak containers.

mutable struct _BuildStageState
    # Generic constraints: shared component lookup, staged parameter series, and two build flags.
    component_lookup::Union{Nothing, _ConstraintComponentLookup}
    constraint_parameters::Vector{_ConstraintParameterRow}
    constraints_built::Bool
    absent_fcas_warned::Bool
    loss_models::Union{Nothing, Dict{String, InterconnectorLossModel}}
    # Energy offers, MNSP links, and FCAS offer groups used across argument and model stages.
    energy_band_count::Int
    mnsp_names::Set{String}
    mnsp_band_labels::Union{Nothing, Vector{String}}
    fcas_offer_groups::Dict{String, Vector{_FCASOfferGroup}}
end

function _BuildStageState()
    return _BuildStageState(
        nothing, _ConstraintParameterRow[], false, false, nothing, 0, Set{String}(), nothing,
        Dict{String, Vector{_FCASOfferGroup}}(),
    )
end

mutable struct _RuntimeContainerState
    fast_start_rows::Dict{DataType, _FastStartRows}
    # Closed-loop runs: the fast-start units whose end-of-interval modes the model computes.
    fast_start_modes::Dict{DataType, _FastStartModes}
    # Parameter targets updated in place between simulation steps.
    coefficient_targets::Dict{PSI.ParameterKey, Vector{_CoefficientTarget}}
    bound_targets::Dict{PSI.ParameterKey, Vector{_BoundTarget}}
    upper_bound_targets::Dict{PSI.ParameterKey, Vector{_UpperBoundTarget}}
    # Closed-loop runs: step cache, prepared device inputs, and per-parameter state entries.
    closed_loop_cache::Union{Nothing, _ClosedLoopStepCache}
    closed_loop_inputs::Dict{Tuple{DataType, String}, AustralianElectricityMarkets.ClosedLoopInputs}
    closed_loop_entries::Dict{PSI.ParameterKey, Tuple{Bool, Vector{<:_StateEntry}}}
end

function _RuntimeContainerState()
    return _RuntimeContainerState(
        Dict{DataType, _FastStartRows}(),
        Dict{DataType, _FastStartModes}(),
        Dict{PSI.ParameterKey, Vector{_CoefficientTarget}}(),
        Dict{PSI.ParameterKey, Vector{_BoundTarget}}(),
        Dict{PSI.ParameterKey, Vector{_UpperBoundTarget}}(),
        nothing,
        Dict{Tuple{DataType, String}, AustralianElectricityMarkets.ClosedLoopInputs}(),
        Dict{PSI.ParameterKey, Tuple{Bool, Vector{<:_StateEntry}}}(),
    )
end

const _BUILD_STAGE_STATE = WeakKeyDict{PSI.OptimizationContainer, _BuildStageState}()
const _RUNTIME_STATE = WeakKeyDict{PSI.OptimizationContainer, _RuntimeContainerState}()

function _build_stage_state(container::PSI.OptimizationContainer)
    return get!(_BuildStageState, _BUILD_STAGE_STATE, container)
end

function _clear_build_stage!(container::PSI.OptimizationContainer)
    delete!(_BUILD_STAGE_STATE, container)
    return
end

function _runtime_state(container::PSI.OptimizationContainer)
    return get!(_RuntimeContainerState, _RUNTIME_STATE, container)
end

"""
    purge_container_state!() -> Nothing

Triggers cleanup of dead weak-reference entries in the internal per-container build and runtime
registries so long-running batch workers release finished systems after `GC.gc()`.

# Returns
`nothing`.
"""
function purge_container_state!()
    length(_BUILD_STAGE_STATE)
    length(_RUNTIME_STATE)
    return
end
