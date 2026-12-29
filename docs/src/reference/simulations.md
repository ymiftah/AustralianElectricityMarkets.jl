# [NEMDE simulation and results](@id ref-simulations)

High-level entry points of `AustralianElectricityMarketsSimulations`: dispatch problems,
templates and presets, sequences, optimizer settings, pre-flight checks, and solved result
readers. Low-level PSI formulation and container types are listed separately in
[PSI formulation and container types](@ref ref-formulation-types).

## Module and `PowerSimulations` entry points

```@docs
AustralianElectricityMarketsSimulations
PowerSimulations.DecisionModel{M}(::PowerSimulations.AbstractProblemTemplate, ::PowerSystems.System, ::Union{Nothing, JuMP.Model}) where {M <: AustralianElectricityMarketsSimulations.AbstractNEMDispatchProblem}
PowerSimulations.validate_template(::PowerSimulations.DecisionModel{<:AustralianElectricityMarketsSimulations.AbstractNEMDispatchProblem})
```

## Problems, sequences, optimizer, and time helpers

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "problems/nem_dispatch.jl",
    "problems/dispatch_sequence.jl",
    "problems/ocd_rerun.jl",
    "problems/optimizer.jl",
    "build_scratch.jl",
    "time_basis.jl",
]
Private = false
```

## Templates and presets

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = ["templates/template_nemde.jl"]
Private = false
```

## Solved results, violations, and comparison

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "results/solved.jl",
    "results/fcas_availability.jl",
    "results/violations.jl",
    "results/comparison.jl",
    "results/interconnector_losses.jl",
    "results/read_results.jl",
]
Private = false
```

## Pre-flight checks

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "checks/template.jl",
    "checks/fcas.jl",
    "checks/dispatch_envelope.jl",
    "checks/nem_constraints.jl",
    "checks/nemde_inputs.jl",
]
Private = false
```
