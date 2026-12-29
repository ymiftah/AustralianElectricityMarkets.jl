"""
    nem_system(db, ::RegionalNetworkConfiguration; date_range, kwargs...)

Builds an energy-only regional `PowerSystems.System` over `date_range` with ISP 2025 generator
operating costs and no [`NEMUnitData`](@ref). A battery registered as separate generator and load units
is one `EnergyReservoirStorage` named after its generator unit.

# Arguments
- `db`: an `AEMDB` connection.
- `date_range`: half-open range of interval-ending stamps over which units and interconnectors are
  resolved (see [`read_units`](@ref)).
- `kwargs...`: passed to the `PowerSystems.System` constructor.

# Returns
A `PowerSystems.System`.

# Example
```julia
db = aem_connect()
sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 1):Minute(5):DateTime(2025, 1, 2))
println(sys)
```
"""
function nem_system(db, ::RegionalNetworkConfiguration; date_range, kwargs...)
    sys, _, gen_df = _nem_network(db; date_range, kwargs...)
    return _set_isp_generation_costs!(sys, gen_df)
end


"""
    table_requirements(::RegionalNetworkConfiguration) -> Vector{Symbol}

Returns the NEMWEB table symbols required to build a regional network system and populate its
regional inputs.

# Returns
A `Vector{Symbol}` of NEMWEB table names.
"""
table_requirements(::RegionalNetworkConfiguration) = [
    :INTERCONNECTOR,
    :INTERCONNECTORCONSTRAINT,
    :DISPATCHREGIONSUM,
    :DUDETAIL,
    :DUDETAILSUMMARY,
    :STATION,
    :STATIONOPERATINGSTATUS,
    :GENUNITS,
    :DUALLOC,
    :BIDDAYOFFER,
    :BIDDAYOFFER_D,
    :BIDPEROFFER_D,
    :DISPATCHLOAD,
]
