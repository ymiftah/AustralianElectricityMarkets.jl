# [Public internals and market constants](@id ref-public-internals)

Non-exported `public` symbols of `AustralianElectricityMarkets` consumed by sibling
packages and advanced workflows. Qualify them with `AustralianElectricityMarkets.<name>`.

## Market-rule constants and penalties

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = ["constants.jl", "system/penalties.jl"]
Private = false
```

## NEMDE pipeline stages and checks

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "system/unit_conditions.jl",
    "system/mnsp.jl",
    "system/constraints.jl",
    "system/interconnectors.jl",
    "system/nemde_checks.jl",
    "system/nemde_inputs.jl",
    "system/nemde_inputs/availability.jl",
    "system/nemde_inputs/closed_loop.jl",
    "system/nemde_inputs/common.jl",
    "system/nemde_inputs/constraints.jl",
    "system/nemde_inputs/dispatch_limits.jl",
    "system/nemde_inputs/energy_offers.jl",
    "system/nemde_inputs/fast_start.jl",
    "system/nemde_inputs/fcas_effective.jl",
    "system/nemde_inputs/loss_demand.jl",
    "system/nemde_inputs/prices.jl",
    "system/nemde_inputs/state_inputs.jl",
    "system/nemde_inputs/tie_break.jl",
]
Private = false
```

## Series names and precompile cache

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = ["accessors/series_names.jl", "precompile.jl"]
Private = false
```

## Scalar derivation kernels

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "derivations/energy.jl",
    "derivations/fast_start.jl",
    "derivations/fcas.jl",
    "derivations/prices.jl",
    "derivations/ramps.jl",
    "derivations/state.jl",
    "derivations/tie_break.jl",
]
Private = false
```
