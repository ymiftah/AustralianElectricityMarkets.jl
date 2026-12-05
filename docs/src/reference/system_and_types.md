# [System construction and types](@id ref-system-types)

User-facing system builders, network configurations, domain types, and component accessors
exported by `AustralianElectricityMarkets`. For readers see
[Market and ISP readers](@ref ref-readers); for `public` pipeline stages, constants, and
scalar derivation kernels see [Public internals and market constants](@ref ref-public-internals).

## Module overview

```@docs
AustralianElectricityMarkets
AustralianElectricityMarkets.RegionModel.nem_network
```

## Network configurations and system builders

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "network_configurations.jl",
    "system/interface.jl",
    "system/demand.jl",
    "system/bids.jl",
    "system/regional_availability.jl",
    "system/fcas.jl",
]
Private = false
```

## Unit, offer, state, and build-report types

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "types/bid_types.jl",
    "types/nem_offer_cost.jl",
    "types/unit_data.jl",
    "types/unit_state.jl",
    "types/build_report.jl",
]
Private = false
```

## FCAS, constraint, interconnector, and tie-break types

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "types/fcas.jl",
    "types/generic_constraints.jl",
    "types/interconnector_losses.jl",
    "types/network_data.jl",
    "types/tie_break.jl",
]
Private = false
```

## Attached-data accessors

```@autodocs
Modules = [AustralianElectricityMarkets]
Pages = [
    "accessors/bids.jl",
    "accessors/constraints.jl",
    "accessors/device_flags.jl",
    "accessors/fcas.jl",
    "accessors/field_docs.jl",
]
Private = false
```
