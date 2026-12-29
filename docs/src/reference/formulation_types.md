# [PSI formulation and container types](@id ref-formulation-types)

`PowerSimulations.jl` formulation structs exported by `AustralianElectricityMarketsSimulations`,
along with its `public` variable, parameter, expression, constraint, and slack types.

## Dispatch and unit types

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "types/dispatch.jl",
    "types/parameter_targets.jl",
    "types/unit_slacks.jl",
]
Private = false
```

## FCAS, generic constraints, and tie-breaking

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "types/constraint_formulations.jl",
    "types/tie_break.jl",
]
Private = false
```

## Interconnector losses and MNSPs

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "types/interconnector_losses.jl",
    "types/mnsp.jl",
    "types/mnsp_limits.jl",
]
Private = false
```

## Formulation helpers

```@autodocs
Modules = [AustralianElectricityMarketsSimulations]
Pages = [
    "formulations/dispatch.jl",
    "formulations/storage.jl",
    "formulations/energy_limits.jl",
    "formulations/energy_offers.jl",
    "formulations/fixed_loads.jl",
    "formulations/fcas.jl",
    "formulations/generic_constraints.jl",
    "formulations/interconnector_losses.jl",
    "formulations/mnsp.jl",
    "formulations/mnsp_limits.jl",
    "formulations/tie_break.jl",
    "formulations/slacks.jl",
    "formulations/fast_start.jl",
    "formulations/closed_loop.jl",
    "formulations/parameter_targets.jl",
    "formulations/penalty_costs.jl",
]
Private = false
```
