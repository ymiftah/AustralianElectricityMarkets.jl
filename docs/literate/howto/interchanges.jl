using AustralianElectricityMarkets
using AustralianElectricityMarketsData: populate
using PowerSystems
using PowerSimulations
using HydroPowerSimulations
using Chain #hide
using DataFrames #hide
using AlgebraOfGraphics, CairoMakie #hide
using Dates
using HiGHS

# # [Interchanges](@id regional-interchanges)
#
# In the [previous tutorial](@ref regional-market-bids), we cleared 10-band bids on a
# copper-plate network. Here we add inter-regional transmission limits by treating each NEM
# region as a single node (its Regional Reference Node) linked by `AreaInterchange`
# components.
#
# When an interconnector reaches its transfer limit, cheaper generation in one region can no
# longer serve demand in its neighbour, leading to **price separation** across regions. This
# zonal model captures inter-regional transfer limits; intra-regional congestion (handled by
# AEMO's generic constraint equations) is covered in [Running NEMDE dispatch](@ref run-nemde).
#
# ## Set up the system
#
# Connect to the local cache (requires cached tables for
# `table_requirements(RegionalNetworkConfiguration())` over `2025-01-02` to `2025-01-03`;
# see [Gather and manage market data](@ref gather-data)) and build the regional system with
# 5-minute demand, market bids and availability.

db = aem_connect();
nothing #hide

sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 2):Minute(5):DateTime(2025, 1, 3))

interval = Minute(5)
horizon = Hour(24)
start_date = DateTime(2025, 1, 2, 0, 0)
date_range = start_date:interval:(start_date + horizon)
@show date_range

set_demand!(sys, db, date_range; resolution = interval)
set_market_bids!(sys, db, date_range; resolution = interval)
set_regional_availability!(sys, db, date_range; resolution = interval)
transform_single_time_series!(sys, horizon, interval);
@show sys

# ## Set up and solve the problem
#
# Two lines in the template change compared with the copper-plate model: the network switches
# from `CopperPlatePowerModel` to `AreaBalancePowerModel`, and `AreaInterchange` receives a
# `StaticBranch` formulation so interconnector flow limits are enforced.

begin
    template = ProblemTemplate()
    set_device_model!(template, Line, StaticBranch)
    set_device_model!(template, PowerLoad, StaticPowerLoad)
    set_device_model!(template, RenewableDispatch, RenewableFullDispatch)
    set_device_model!(template, ThermalStandard, ThermalBasicUnitCommitment)
    set_device_model!(template, HydroDispatch, HydroDispatchRunOfRiver)
    set_network_model!(template, NetworkModel(AreaBalancePowerModel; use_slacks = true))
    set_device_model!(template, AreaInterchange, StaticBranch)
    template
end

solver = optimizer_with_attributes(HiGHS.Optimizer, "mip_rel_gap" => 0.1)
problem = DecisionModel(template, sys; optimizer = solver, horizon = horizon)
build!(problem; output_dir = mktempdir())
solve!(problem)
res = OptimizationProblemResults(problem)

# ## Inspect the dispatch
#
# First, let's check how each region meets its own demand once transfers between states are
# bounded:

begin #hide
    function filter_non_all_zero(df, group_by) #hide
        gdf = groupby(df, group_by) #hide
        active = combine(gdf, :value => (x -> maximum(abs, x) > 1.0e-3) => :is_active) #hide
        subset!(active, :is_active) #hide
        return innerjoin(df, select!(active, group_by), on = group_by) #hide
    end #hide
    renewables = read_variable(res, "ActivePowerVariable__RenewableDispatch") #hide
    thermal = read_variable(res, "ActivePowerVariable__ThermalStandard") #hide
    hydro = read_variable(res, "ActivePowerVariable__HydroDispatch") #hide
    gens_long = vcat(renewables, thermal, hydro) #hide
    select!(gens_long, :DateTime, :name => :DUID, :value) #hide
    by_fuel = @chain select( #hide
        read_units(db, date_range), #hide
        [:DUID, :STATIONID, :CO2E_ENERGY_SOURCE, :REGIONID] #hide
    ) begin #hide
        rightjoin(gens_long, on = :DUID) #hide
        groupby([:CO2E_ENERGY_SOURCE, :REGIONID, :DateTime]) #hide
        combine(:value => sum => :value) #hide
        dropmissing! #hide
        select!(:DateTime, :REGIONID, :CO2E_ENERGY_SOURCE => :Source, :value) #hide
        filter_non_all_zero([:REGIONID, :Source]) #hide
    end #hide
    loads = @chain res begin #hide
        read_parameter("ActivePowerTimeSeriesParameter__PowerLoad") #hide
        transform!(:name => ByRow(x -> split(x, " ")[1]) => :REGIONID) #hide
        subset!(:REGIONID => ByRow(!=("SNOWY1"))) #hide
        insertcols!(:Source => "Region demand") #hide
        select!(:DateTime, :REGIONID, :Source, :value => ByRow(-) => :value) #hide
    end #hide
    demand = data(loads) * mapping(:DateTime, :value, color = :Source, layout = :REGIONID) * visual(Lines, linestyle = (:dash, :dense)) #hide
    generation = data(by_fuel) * mapping(:DateTime, :value, color = :Source, layout = :REGIONID) * visual(Lines) #hide
    draw(demand + generation; figure = (; size = (1000, 800)), legend = (; position = :bottom)) #hide
end #hide

# Individual trajectories for five active thermal units:

begin #hide
    thermals_non_zero = filter_non_all_zero(thermal, :name) #hide
    sample = first(unique(thermals_non_zero.name), 5) #hide
    sample = subset!(thermals_non_zero, :name => ByRow(in(sample))) #hide
    spec = data(sample) * mapping(:DateTime, :value, color = :name) * visual(Lines) #hide
    draw(spec; figure = (; size = (500, 500))) #hide
end #hide

# And five active renewable units:

begin #hide
    renewables_non_zero = filter_non_all_zero(renewables, :name) #hide
    sample = first(unique(renewables_non_zero.name), 5) #hide
    sample = subset!(renewables_non_zero, :name => ByRow(in(sample))) #hide
    data(sample) * mapping(:DateTime, :value, color = :name) * visual(Lines) |> draw #hide
end #hide

# As in the copper-plate bid run, `COLEASF1` remains available through the middle of the day
# even during hours when lower-priced bids displace solar generation:

begin #hide
    ren = get_component(RenewableDispatch, sys, "COLEASF1") #hide
    ts = get_time_series_array(SingleTimeSeries, ren, "max_active_power") |> DataFrame #hide
    index, values = ts.timestamp, ts.A .* get_base_power(sys) #hide
    fig = Figure() #hide
    ax = Axis(fig[1, 1], xlabel = "timestamp", title = "Max active power [MW]", ylabel = "MW") #hide
    lines!(index, values; label = "COLEASF1") #hide
    axislegend(ax) #hide
    fig #hide
end #hide

# ## Interchange flows
#
# Reading `FlowActivePowerVariable__AreaInterchange` shows how close each interconnector
# operates to its limits over the day:

interchange_flow = read_variable(res, "FlowActivePowerVariable__AreaInterchange")
begin #hide
    spec = data(interchange_flow) * mapping(:DateTime, :value => "Interchange flow (MW)", color = :name) * visual(Lines) #hide
    draw(spec; figure = (; size = (500, 500))) #hide
end #hide

# `V-S-MNSP1` (between Victoria and South Australia) and `T-V-MNSP1` (between Tasmania and
# Victoria) sit at their bounds for most of the day, separating prices between those regions.
# By contrast, `NSW1-QLD1` and `VIC1-NSW1` stay within their limits and reverse direction
# depending on the time of day and regional generation mix.
#
# In [Clearing with batteries](@ref regional-batteries), we add utility-scale storage to
# this zonal market model.
