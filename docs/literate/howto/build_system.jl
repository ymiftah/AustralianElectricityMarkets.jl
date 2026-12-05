# # [Build a regional system](@id build-regional-system)
#
# Builds a five-region `PowerSystems.jl` `System` with `RegionalNetworkConfiguration` from
# cached NEMWEB data, and inspects its underlying tables and components. For NEM market
# institutions and pricing, see [The National Electricity Market](@ref). For full NEMDE
# dispatch inputs, use `NEMDEConfiguration` (see [Running NEMDE dispatch](@ref run-nemde)).
#
# ## Connect and query cached inputs
#
# Requires cached tables for `table_requirements(RegionalNetworkConfiguration())` over
# `date_range` (see [Gather and manage market data](@ref gather-data)).

using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using Dates
using DuckDB
using PowerSystems
using DataFrames
using Chain
using CairoMakie, AlgebraOfGraphics

db = aem_connect();
date_range = Date(2025, 1, 20):Date(2025, 1, 31)

## populate(
##     db, first(date_range), last(date_range);
##     tables = table_requirements(RegionalNetworkConfiguration()),
## )
nothing #hide

# Registered capacity by region and fuel source from [`read_units`](@ref):

units = read_units(db, date_range)

capacity_by_fuel = @chain units begin
    select(:DUID, :REGISTEREDCAPACITY, :CO2E_ENERGY_SOURCE, :REGIONID)
    groupby([:CO2E_ENERGY_SOURCE, :REGIONID])
    combine(:REGISTEREDCAPACITY => (x -> sum(x) / 1000) => :installed_capacity_gw)
    dropmissing
    sort!(:installed_capacity_gw)
    subset!(:installed_capacity_gw => ByRow(>=(0.1))) ## Ignore marginal sources
end

spec = mapping(
    :REGIONID,
    :installed_capacity_gw => "Installed capacity [GW]",
    stack = :CO2E_ENERGY_SOURCE,
    color = :CO2E_ENERGY_SOURCE => "Fuel source"
) * visual(BarPlot, alpha = 0.8)
fig = data(capacity_by_fuel) * spec
draw(
    fig,
    figure = (; title = "Installed capacity in the National Electricity Market by energy source"),
    scales(Color = (; palette = from_continuous(:Paired_12)))
)

# Regional operational demand from [`read_demand`](@ref). Operational demand is met by local
# scheduled and semi-scheduled generation plus net imports; behind-the-meter rooftop PV is
# netted out.

demand = read_demand(db, date_range)

begin
    spec = data(
        subset(demand, :SETTLEMENTDATE => ByRow(x -> (Date(2025, 1, 20) <= x <= Date(2025, 1, 31))))
    )
    spec *= mapping(:SETTLEMENTDATE => "Date", :TOTALDEMAND => "Total Demand [MW]", color = :REGIONID => "State")
    spec *= visual(Lines)
    figure_options = (;
        title = "Regional demand in each Australian state",
        subtitle = "Period of January 20th 2025 to January 31st 2025",
    )
    draw(spec; figure = figure_options)
end

# `read_demand` does not return semi-scheduled solar availability; query
# `SS_SOLAR_AVAILABILITY` directly from `DISPATCHREGIONSUM` via [`read_hive`](@ref):

source = read_hive(db, :DISPATCHREGIONSUM)
solar = DataFrame(
    DuckDB.execute(
        db.db,
        """
        SELECT SETTLEMENTDATE, REGIONID, SS_SOLAR_AVAILABILITY
        FROM $source
        WHERE SETTLEMENTDATE >= '2025-01-20' AND SETTLEMENTDATE <= '2025-01-31'
          AND SS_SOLAR_AVAILABILITY IS NOT NULL
        """,
    ),
)

begin
    spec = data(
        subset(solar, :SETTLEMENTDATE => ByRow(x -> (Date(2025, 1, 20) <= x <= Date(2025, 1, 31))))
    )
    spec *= mapping(:SETTLEMENTDATE => "Date", :SS_SOLAR_AVAILABILITY => "Semi-scheduled solar availability [MW]", color = :REGIONID => "State")
    spec *= visual(Lines)
    figure_options = (;
        title = "Solar generation from semi-scheduled units per state",
        subtitle = "Period of January 20th 2025 to January 31st 2025",
    )
    draw(spec; figure = figure_options)
end

# ## Build and inspect the `PowerSystems.System`
#
# [`nem_system`](@ref) builds the five-region `System` with ISP operational costs and
# standard `PowerSystems.jl` components:

sys = nem_system(db, RegionalNetworkConfiguration(); date_range)

thermal = @chain get_components(ThermalGen, sys) |> DataFrame begin
    select!([:name, :fuel, :prime_mover_type, :base_power])
    groupby(:fuel)
    combine(:base_power => sum => :installed_capacity_mw)
end

# Inspect a single generator's prime mover and rating in natural units:

gen = get_component(ThermalGen, sys, "JLA02")
get_prime_mover_type(gen)

#-

with_units_base(sys, "NATURAL_UNITS") do
    get_rating(gen)
end
