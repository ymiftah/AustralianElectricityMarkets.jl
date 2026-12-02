"""
    nem_dispatch_sequence(::Type{M}, template, sys; name = "dispatch", commitment_name = FAST_START_COMMITMENT_NAME, fast_start = true, ini_cond_chronology = PSI.InterProblemChronology(), kwargs...) where {M <: AbstractNEMDispatchProblem} -> NamedTuple

Builds the `PSI.SimulationModels` and `PSI.SimulationSequence` for a NEM dispatch run of
`template` on `sys`. When `fast_start = true` and `sys` has an available non-battery
[`AbstractNEMDispatch`](@ref) unit with a fast-start profile (`has_fast_start_profile`), it pairs
a commitment model (`commitment_name`) and a dispatch model (`name`) via a
`PSI.FixValueFeedforward`; otherwise it builds a single model named `name`.

# Arguments
- `M`: [`NEMDispatchProblem`](@ref) or [`NEMClosedLoopDispatchProblem`](@ref).
- `template`: a `PSI.ProblemTemplate`, e.g. [`template_nemde`](@ref)`()`; each model uses its own copy.
- `sys`: the NEMDE system built by `nem_system(db, NEMDEConfiguration(); date_range)`.
- `name`: name of the dispatch model.
- `commitment_name`: name of the commitment model when two-run fast-start dispatch is active.
- `fast_start`: whether to use NEMDE's two-run fast-start sequence when fast-start units are present.
- `ini_cond_chronology`: initial-condition chronology for the sequence.
- `kwargs...`: keyword arguments forwarded to `PSI.DecisionModel{M}` (e.g. `optimizer`,
  `initial_time`, `market_price_cap`).

# Returns
A `NamedTuple` `(; models, sequence, dispatch, commitment)` where `commitment` is `nothing` for a
single-model sequence.

# Example
```julia
(; models, sequence, dispatch) = nem_dispatch_sequence(NEMDispatchProblem, template_nemde(), sys;
    optimizer = nemde_optimizer(), initial_time = first(steps))
simulation = PSI.Simulation(; name = "run", steps = length(steps), models, sequence,
    simulation_folder = mktempdir(), initial_time = first(steps))
```
"""
function nem_dispatch_sequence(
        ::Type{M}, template::PSI.ProblemTemplate, sys::PSY.System;
        name = "dispatch", commitment_name = FAST_START_COMMITMENT_NAME, fast_start::Bool = true,
        ini_cond_chronology = PSI.InterProblemChronology(), kwargs...,
    ) where {M <: AbstractNEMDispatchProblem}
    haskey(kwargs, :fast_start_run) &&
        throw(ArgumentError("nem_dispatch_sequence: `fast_start_run` is set by the sequence and cannot be given"))
    types = fast_start ? _fast_start_device_types(template, sys) : DataType[]
    if isempty(types)
        dispatch = PSI.DecisionModel{M}(template, sys; name, kwargs...)
        models = PSI.SimulationModels(; decision_models = [dispatch])
        sequence = PSI.SimulationSequence(; models, ini_cond_chronology)
        return (; models, sequence, dispatch, commitment = nothing)
    end
    string(commitment_name) == string(name) &&
        throw(ArgumentError("nem_dispatch_sequence: the two runs need different names, got \"$name\" for both"))
    commitment = PSI.DecisionModel{M}(template, sys; name = commitment_name, fast_start_run = :commitment, kwargs...)
    dispatch = PSI.DecisionModel{M}(template, sys; name, fast_start_run = :dispatch, kwargs...)
    PSI.get_ext(PSI.get_settings(dispatch))["fast_start_feedforward"] = true
    models = PSI.SimulationModels(; decision_models = [commitment, dispatch])
    feedforwards = Dict(
        string(name) => [
            PSI.FixValueFeedforward(;
                component_type = T, source = PSI.ActivePowerVariable,
                affected_values = [FastStartCommitmentTargetParameter],
            )
                for T in types
        ],
    )
    sequence = PSI.SimulationSequence(; models, feedforwards, ini_cond_chronology)
    return (; models, sequence, dispatch, commitment)
end


"""
    _fast_start_device_types(template, sys) -> Vector{DataType}

The non-battery device types `template` models under an [`AbstractNEMDispatch`](@ref) formulation that have an
available unit with a fast-start profile in `sys` (`has_fast_start_profile`).

# Returns
A sorted `Vector{DataType}`, empty when `sys` has no such unit.
"""
function _fast_start_device_types(template::PSI.ProblemTemplate, sys::PSY.System)
    types = DataType[]
    for model in values(PSI.get_device_models(template))
        T = PSI.get_component_type(model)
        (PSI.get_formulation(model) <: AbstractNEMDispatch && !(T <: PSY.Storage)) || continue
        any(has_fast_start_profile, PSY.get_components(PSY.get_available, T, sys)) && push!(types, T)
    end
    return sort!(types; by = string)
end
