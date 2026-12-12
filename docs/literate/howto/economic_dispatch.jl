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

# # [Economic dispatch](@id regional-economic-dispatch)
#
# In this tutorial we build and solve a basic economic dispatch problem for the NEM using
# `PowerSimulations.jl`. Every generator in the market is dispatched at the lowest
# operational cost (drawn from AEMO's ISP assumptions) to meet regional demand over a
# 24-hour horizon at 30-minute resolution.
#
# To start simple, we use a **copper-plate** network model that ignores transmission limits
# and losses across regions. The following tutorials layer in real market features one step
# at a time: 10-band market bids, inter-regional transfer limits, and battery storage.
#
# ## Set up the system
#
# First, open a connection to the local DuckDB cache. If you have not yet cached the tables
# listed by `table_requirements(RegionalNetworkConfiguration())` for `2025-01-02` to
# `2025-01-03`, download them first (see [Gather and manage market data](@ref gather-data)).

db = aem_connect();
nothing #hide

# Build the five-region `PowerSystems.System`. Passing `date_range` selects the units
# registered during that trading day.

sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 2):Minute(5):DateTime(2025, 1, 3))

# Next, define the simulation window (a 24-hour horizon at 30-minute resolution) and attach
# deterministic time series for regional demand and generator availability. Then convert
# those single time series into forecast windows so `PowerSimulations.jl` can read them.

date_range = Date(2025, 1, 2):Date(2025, 1, 3)
interval = Minute(30)
horizon = Hour(24)

set_demand!(sys, db, date_range; resolution = interval)
set_regional_availability!(sys, db, date_range; resolution = interval)
transform_single_time_series!(sys, horizon, interval);
@show sys

# ## Set up and solve the problem
#
# A `ProblemTemplate` pairs each component type in `sys` with a mathematical formulation.
# Here we use stock `PowerSimulations.jl` formulations for thermal, renewable, hydro and
# load components, paired with `CopperPlatePowerModel`.
#
# !!! note "Copper-plate assumption"
#     `CopperPlatePowerModel` assumes power can flow freely across the entire NEM without
#     transmission limits or losses. Given the distances involved (over 4,000 km from North
#     Queensland to Tasmania) and finite interconnector limits, this is a deliberate
#     simplification that gives a lower bound on total dispatch cost.

begin
    template = ProblemTemplate()
    set_device_model!(template, Line, StaticBranch)
    set_device_model!(template, PowerLoad, StaticPowerLoad)
    set_device_model!(template, RenewableDispatch, RenewableFullDispatch)
    set_device_model!(template, ThermalStandard, ThermalBasicDispatch)
    set_device_model!(template, HydroDispatch, HydroDispatchRunOfRiver)
    set_network_model!(template, NetworkModel(CopperPlatePowerModel))
    template
end

# Build the `DecisionModel` with the open-source HiGHS solver, solve it, and extract the
# `OptimizationProblemResults`.

solver = optimizer_with_attributes(HiGHS.Optimizer, "mip_rel_gap" => 0.2)
problem = DecisionModel(template, sys; optimizer = solver, horizon = horizon)
build!(problem; output_dir = mktempdir())
solve!(problem)
res = OptimizationProblemResults(problem)

# ## Inspect the dispatch
#
# We can read each generator technology's active power schedule from `res` with
# `read_variable` and aggregate by fuel source to see how each region meets its demand:

renewables = read_variable(res, "ActivePowerVariable__RenewableDispatch")
thermal = read_variable(res, "ActivePowerVariable__ThermalStandard")
hydro = read_variable(res, "ActivePowerVariable__HydroDispatch")
begin #hide
    gens_long = vcat(renewables, thermal, hydro) #hide
    select!(gens_long, :DateTime, :name => :DUID, :value) #hide
    by_fuel = @chain select( #hide
        read_units(db, date_range), #hide
        [:DUID, :STATIONID, :CO2E_ENERGY_SOURCE, :REGIONID] #hide
    ) begin #hide
        rightjoin(gens_long, on = :DUID) #hide
        groupby([:CO2E_ENERGY_SOURCE, :REGIONID, :DateTime]) #hide
        combine(:value => sum => :value) #hide
        subset(:value => ByRow(>(0.0))) #hide
        dropmissing! #hide
        select!(:DateTime, :REGIONID, :CO2E_ENERGY_SOURCE => :Source, :value) #hide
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

# Under pure cost minimisation with ISP costs, zero-marginal-cost wind and solar are
# dispatched first whenever they are available, with coal, gas and hydro filling the
# remainder. Let's look at individual dispatch trajectories for five active thermal units:

function filter_non_all_zero(df, group_by) #hide
    gdf = groupby(df, group_by) #hide
    active = combine(gdf, :value => (x -> maximum(abs, x) > 1.0e-3) => :is_active) #hide
    subset!(active, :is_active) #hide
    return innerjoin(df, select!(active, group_by), on = group_by) #hide
end #hide
begin #hide
    thermals_non_zero = filter_non_all_zero(thermal, :name) #hide
    sample = first(unique(thermals_non_zero.name), 5) #hide
    sample = subset!(thermals_non_zero, :name => ByRow(in(sample))) #hide
    data(sample) * mapping(:DateTime, :value, color = :name) * visual(Lines) |> draw #hide
end #hide

# Five active renewable units:

begin #hide
    renewables_non_zero = filter_non_all_zero(renewables, :name) #hide
    sample = first(unique(renewables_non_zero.name), 5) #hide
    sample = subset!(renewables_non_zero, :name => ByRow(in(sample))) #hide
    data(sample) * mapping(:DateTime, :value, color = :name) * visual(Lines) |> draw #hide
end #hide

# And five active hydro units:

begin #hide
    hydro_non_zero = filter_non_all_zero(hydro, :name) #hide
    sample = first(unique(hydro_non_zero.name), 5) #hide
    sample = subset!(hydro_non_zero, :name => ByRow(in(sample))) #hide
    data(sample) * mapping(:DateTime, :value, color = :name) * visual(Lines) |> draw #hide
end #hide

# In [the next tutorial](@ref regional-market-bids), we replace these ISP operational costs
# with actual 10-band NEM energy bids and see how bidding behaviour changes the dispatch.
