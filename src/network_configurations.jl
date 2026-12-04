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

# Default location of the DUID -> OpenElectricity facility crosswalk for DUIDs that OpenElectricity codes differently.
const DEFAULT_DUID_FACILITY_CROSSWALK = joinpath(dirname(@__DIR__), "data", "grid", "duid_facility_crosswalk.csv")

# Default location of the connection points (TNI, name, voltage) of AEMO's marginal loss factor report.
const DEFAULT_CONNECTION_POINTS = joinpath(dirname(@__DIR__), "data", "grid", "mlf_connection_points_2024_25.csv")

# Default location of the TNI -> bus assignments for TNIs AEMO names a site for but lists no load location of.
const DEFAULT_TNI_SITES = joinpath(dirname(@__DIR__), "data", "grid", "tni_sites.csv")

"""
    NodalNetworkConfiguration(; snapshot = nothing, security_factor = 0.7, overrides = DEFAULT_UNIT_BUS_OVERRIDES,
        connection_points = DEFAULT_CONNECTION_POINTS)

Configures an energy-only system on the nodal transmission grid of the grid cache: one `ACBus` per
network bus, `Line`, `Transformer2W` and `TwoTerminalGenericHVDCLine` branches, and units, batteries and
scheduled loads placed on buses by [`unit_bus_map`](@ref). Regional demand is split over the buses of
`LOAD_PARTICIPATION`. Pass `date_range` to [`nem_system`](@ref AustralianElectricityMarkets.nem_system).

# Fields
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `security_factor::Float64`: fraction of the thermal rating of a line available to dispatch.
- `overrides::String`: path of the `DUID,bus_name,note` CSV that takes precedence in [`unit_bus_map`](@ref).
- `connection_points::String`: path of the connection point CSV (TNI, location, voltage) of [`unit_bus_map`](@ref).

# Example
```julia
sys = nem_system(db, NodalNetworkConfiguration(); date_range = start:Minute(5):stop)
```
"""
Base.@kwdef struct NodalNetworkConfiguration <: NetworkConfiguration
    snapshot::Union{Nothing, Date} = nothing
    security_factor::Float64 = 0.7
    overrides::String = DEFAULT_UNIT_BUS_OVERRIDES
    connection_points::String = DEFAULT_CONNECTION_POINTS
end

# Default location of the manual substation -> ISP node assignments, in the package root.
const DEFAULT_ISP_NODE_OVERRIDES = joinpath(dirname(@__DIR__), "data", "grid", "isp_node_overrides.csv")

"""
    ISPSubregionalConfiguration(; snapshot = nothing, scenario = :step_change, security_factor = 0.7,
        overrides = DEFAULT_UNIT_BUS_OVERRIDES, node_overrides = DEFAULT_ISP_NODE_OVERRIDES,
        connection_points = DEFAULT_CONNECTION_POINTS)

Configures an energy-only system on the sub-regional topology of the ISP PLEXOS model: one `ACBus` per ISP
node and one `Line` per ISP line, whose reactance is the parallel equivalent of the nodal branches of the
grid cache that cross between its two nodes. Units are placed on nodes through [`unit_bus_map`](@ref) and
[`isp_node_bus_map`](@ref). Flow limits of the lines are a placeholder rating that the Portfolio package
overlays. Pass `date_range` to [`nem_system`](@ref AustralianElectricityMarkets.nem_system).

# Fields
- `snapshot::Union{Nothing, Date}`: grid cache snapshot; the latest one when `nothing`.
- `scenario::Symbol`: ISP scenario schema of the ISP cache.
- `security_factor::Float64`: fraction of the summed thermal ratings available to dispatch.
- `overrides::String`: path of the `DUID,bus_name,note` CSV of [`unit_bus_map`](@ref).
- `node_overrides::String`: path of the `substation_id,isp_node,note` CSV that assigns the buses of a
  substation to an ISP node regardless of the seeds.
- `connection_points::String`: path of the connection point CSV of [`unit_bus_map`](@ref).

# Example
```julia
sys = nem_system(db, ISPSubregionalConfiguration(); date_range = start:Minute(5):stop)
```
"""
Base.@kwdef struct ISPSubregionalConfiguration <: NetworkConfiguration
    snapshot::Union{Nothing, Date} = nothing
    scenario::Symbol = :step_change
    security_factor::Float64 = 0.7
    overrides::String = DEFAULT_UNIT_BUS_OVERRIDES
    node_overrides::String = DEFAULT_ISP_NODE_OVERRIDES
    connection_points::String = DEFAULT_CONNECTION_POINTS
end
