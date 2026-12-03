"""
    NetworkConfiguration

Abstract supertype of the network configurations [`nem_system`](@ref) dispatches on.
"""
abstract type NetworkConfiguration end

"""
    RegionalNetworkConfiguration()

Configures an energy-only regional system with one load node and one generator node per AEMO
region, connected by interconnectors, without NEMDE inputs. Pass `date_range` to
[`nem_system`](@ref AustralianElectricityMarkets.nem_system).
"""
struct RegionalNetworkConfiguration <: NetworkConfiguration end

"""
    NEMDEConfiguration()

Constructs a constrained network with the demand, bids, dispatch inputs and loss data needed
for historical dispatch simulation. Pass `date_range` to [`nem_system`](@ref AustralianElectricityMarkets.nem_system).

# Example
```julia
sys = nem_system(db, NEMDEConfiguration(); date_range = start:Minute(5):stop)
```
"""
struct NEMDEConfiguration <: NetworkConfiguration end

# Default location of the manual DUID -> bus assignments, in the package root.
const DEFAULT_UNIT_BUS_OVERRIDES = joinpath(dirname(@__DIR__), "data", "grid", "unit_bus_overrides.csv")

"""
    NodalNetworkConfiguration(; snapshot = nothing, security_factor = 0.7, overrides = DEFAULT_UNIT_BUS_OVERRIDES)

Configures an energy-only system on the nodal transmission grid of the grid cache: one `ACBus` per
network bus, `Line`, `Transformer2W` and `TwoTerminalGenericHVDCLine` branches, and units, batteries and
scheduled loads placed on buses by [`unit_bus_map`](@ref). Regional demand is split over the buses of
`LOAD_PARTICIPATION`. Pass `date_range` to [`nem_system`](@ref AustralianElectricityMarkets.nem_system).

# Fields
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `security_factor::Float64`: fraction of the thermal rating of a line available to dispatch.
- `overrides::String`: path of the `DUID,bus_name,note` CSV that takes precedence in [`unit_bus_map`](@ref).

# Example
```julia
sys = nem_system(db, NodalNetworkConfiguration(); date_range = start:Minute(5):stop)
```
"""
Base.@kwdef struct NodalNetworkConfiguration <: NetworkConfiguration
    snapshot::Union{Nothing, Date} = nothing
    security_factor::Float64 = 0.7
    overrides::String = DEFAULT_UNIT_BUS_OVERRIDES
end
