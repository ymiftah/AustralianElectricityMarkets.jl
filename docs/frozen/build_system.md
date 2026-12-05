<!-- frozen source=a3c3a3a4a78cc17a13d9e0d9bc4244c34c29ac144983af3ec33bee3108c63a79 -->
```@meta
EditURL = "../../literate/howto/build_system.jl"
```

# [Build a regional system](@id build-regional-system)

Builds a five-region `PowerSystems.jl` `System` with `RegionalNetworkConfiguration` from
cached NEMWEB data, and inspects its underlying tables and components. For NEM market
institutions and pricing, see [The National Electricity Market](@ref). For full NEMDE
dispatch inputs, use `NEMDEConfiguration` (see [Running NEMDE dispatch](@ref run-nemde)).

## Connect and query cached inputs

Requires cached tables for `table_requirements(RegionalNetworkConfiguration())` over
`date_range` (see [Gather and manage market data](@ref gather-data)).

````julia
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

# populate(
#     db, first(date_range), last(date_range);
#     tables = table_requirements(RegionalNetworkConfiguration()),
# )
````

Registered capacity by region and fuel source from [`read_units`](@ref):

````julia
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
````
![](build_system-5.png)

Regional operational demand from [`read_demand`](@ref). Operational demand is met by local
scheduled and semi-scheduled generation plus net imports; behind-the-meter rooftop PV is
netted out.

````julia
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
````
![](build_system-7.png)

`read_demand` does not return semi-scheduled solar availability; query
`SS_SOLAR_AVAILABILITY` directly from `DISPATCHREGIONSUM` via [`read_hive`](@ref):

````julia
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
````
![](build_system-9.png)

## Build and inspect the `PowerSystems.System`

[`nem_system`](@ref) builds the five-region `System` with ISP operational costs and
standard `PowerSystems.jl` components:

````julia
sys = nem_system(db, RegionalNetworkConfiguration(); date_range)

thermal = @chain get_components(ThermalGen, sys) |> DataFrame begin
    select!([:name, :fuel, :prime_mover_type, :base_power])
    groupby(:fuel)
    combine(:base_power => sum => :installed_capacity_mw)
end
````

```@raw html
<div><div style = "float: left;"><span>5×2 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">fuel</th><th style = "text-align: left;">installed_capacity_mw</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "PowerSystems.ThermalFuelsModule.ThermalFuels" style = "text-align: left;">ThermalF…</th><th title = "Float64" style = "text-align: left;">Float64</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">PowerSystems.ThermalFuelsModule.ThermalFuels.AG_BYPRODUCT = 21</td><td style = "text-align: right;">484.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">PowerSystems.ThermalFuelsModule.ThermalFuels.COAL = 1</td><td style = "text-align: right;">21371.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">PowerSystems.ThermalFuelsModule.ThermalFuels.NATURAL_GAS = 18</td><td style = "text-align: right;">9952.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">4</td><td style = "text-align: left;">PowerSystems.ThermalFuelsModule.ThermalFuels.DISTILLATE_FUEL_OIL = 9</td><td style = "text-align: right;">899.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">5</td><td style = "text-align: left;">PowerSystems.ThermalFuelsModule.ThermalFuels.OTHER_GAS = 19</td><td style = "text-align: right;">1329.0</td></tr></tbody></table></div>
```

Inspect a single generator's prime mover and rating in natural units:

````julia
gen = get_component(ThermalGen, sys, "JLA02")
get_prime_mover_type(gen)
````

````
PowerSystems.PrimeMoversModule.PrimeMovers.CC = 4
````

````julia
with_units_base(sys, "NATURAL_UNITS") do
    get_rating(gen)
end
````

````
51.0
````
