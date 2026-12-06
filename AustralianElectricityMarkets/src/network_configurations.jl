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
