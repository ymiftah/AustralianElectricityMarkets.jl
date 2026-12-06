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

# # [Market bids](@id regional-market-bids)
#
# In the [previous tutorial](@ref regional-economic-dispatch), generators were dispatched
# according to ISP operational cost assumptions. In the real NEM, participants instead submit
# energy offers consisting of up to **10 price-quantity bands** per 5-minute dispatch
# interval, with prices spanning from the market floor (-\$1,000/MWh) to the market price cap
# (see [Prices, caps and floors](@ref nem-price-settings) for current reliability settings).
#
# Here we replace ISP costs with historical market bids via [`set_market_bids!`](@ref) and
# solve a 24-hour market clearing problem at 5-minute resolution. We keep the copper-plate
# network model for now so we can isolate the effect of bidding behaviour before adding
# interconnector limits.
#
# ## Set up the system
#
# Connect to the local cache (requires cached tables for
# `table_requirements(RegionalNetworkConfiguration())` over `2025-01-02` to `2025-01-03`;
# see [Gather and manage market data](@ref gather-data)) and build the regional system.

db = aem_connect();
nothing #hide

sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 2):Minute(5):DateTime(2025, 1, 3))

# Switch to 5-minute dispatch intervals starting at 04:00 (the start of the NEM trading day)
# and attach demand, 10-band market bids, and availability before generating forecast windows.

interval = Minute(5)
horizon = Hour(24)
start_date = DateTime(2025, 1, 2, 4, 0)
date_range = start_date:interval:(start_date + horizon)
@show date_range

set_demand!(sys, db, date_range; resolution = interval)
set_market_bids!(sys, db, date_range; resolution = interval)
set_regional_availability!(sys, db, date_range; resolution = interval)
transform_single_time_series!(sys, horizon, interval);
@show sys

# ## Set up and solve the problem
#
# We use `ThermalBasicUnitCommitment` for thermal generators alongside the same copper-plate
# network model as before, then solve with HiGHS.

begin
    template = ProblemTemplate()
    set_device_model!(template, Line, StaticBranch)
    set_device_model!(template, PowerLoad, StaticPowerLoad)
    set_device_model!(template, RenewableDispatch, RenewableFullDispatch)
    set_device_model!(template, ThermalStandard, ThermalBasicUnitCommitment)
    set_device_model!(template, HydroDispatch, HydroDispatchRunOfRiver)
    set_network_model!(template, NetworkModel(CopperPlatePowerModel))
    template
end

solver = optimizer_with_attributes(HiGHS.Optimizer, "mip_rel_gap" => 0.05)
problem = DecisionModel(template, sys; optimizer = solver, horizon = horizon)
build!(problem; output_dir = mktempdir())
solve!(problem)
res = OptimizationProblemResults(problem)

# ## Inspect the dispatch
#
# Let's see how the regional fuel mix changes once generators are cleared on their bids:

function filter_non_all_zero(df, group_by) #hide
    gdf = groupby(df, group_by) #hide
    active = combine(gdf, :value => (x -> maximum(abs, x) > 1.0e-3) => :is_active) #hide
    subset!(active, :is_active) #hide
    return innerjoin(df, select!(active, group_by), on = group_by) #hide
end #hide
begin #hide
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

# ## Why solar is displaced under bids
#
# Notice that most solar farms are **not** dispatched during the day here, even though their
# availability (`max_active_power`) is strongly positive. Plotting `COLEASF1` confirms it
# had plenty of available solar capacity throughout the day:

ren = get_component(RenewableDispatch, sys, "COLEASF1")
ts = get_time_series_array(SingleTimeSeries, ren, "max_active_power") |> DataFrame
begin #hide
    index, values = ts.timestamp, ts.A .* get_base_power(sys) #hide
    fig = Figure() #hide
    ax = Axis(fig[1, 1], xlabel = "timestamp", title = "Max active power [MW]", ylabel = "MW") #hide
    lines!(index, values; label = "COLEASF1") #hide
    axislegend(ax) #hide
    fig #hide
end #hide

# This did not happen in the [economic dispatch tutorial](@ref regional-economic-dispatch),
# where zero-cost renewables always cleared first. Three real-world bidding dynamics explain
# the difference:
#
# - **Negative bidding**: thermal generators (especially coal) face high shutdown and restart
#   costs. To stay online through midday solar peaks, they often bid their minimum stable
#   generation at deeply negative prices (down to -\$1,000/MWh).
# - **Contract positions**: generators hedged with financial contracts have an incentive to
#   ensure they are dispatched regardless of the spot price.
# - **Ten-band offer structure**: participants split capacity across ten price bands to
#   reflect physical and commercial constraints that simple marginal-cost curves omit.
#
# Next, in [Interchanges](@ref regional-interchanges), we replace the copper-plate network
# with inter-regional transfer limits and observe price separation across states.
