begin
    using AustralianElectricityMarkets
    using AustralianElectricityMarketsData: populate
    using PowerSystems
    using PowerSimulations
    using HydroPowerSimulations
    using StorageSystemsSimulations
    using Chain #hide
    using DataFrames #hide
    using AlgebraOfGraphics, CairoMakie #hide
    using Dates
    using HiGHS
end

# # [Clearing with batteries](@id regional-batteries)
#
# Building on [Interchanges](@ref regional-interchanges), we now include grid-scale battery
# storage (`EnergyReservoirStorage`) in the zonal market clearing problem using the stock
# `StorageDispatchWithReserves` formulation.
#
# In the NEM, batteries perform **energy arbitrage** (charging when prices are low, typically
# around midday solar peaks, and discharging during high-price evening peaks) and provide
# **FCAS** (Frequency Control Ancillary Services). This tutorial illustrates energy-only
# storage dispatch with the stock formulation; the NEMDE engine uses its own battery
# formulation and co-optimises FCAS alongside energy (see
# [FCAS capability and co-optimisation](@ref nemde-fcas)).
#
# ## Set up the system
#
# Connect to the local cache (requires cached tables for
# `table_requirements(RegionalNetworkConfiguration())` over `2025-01-02` to `2025-01-04`;
# see [Gather and manage market data](@ref gather-data)) and build the regional system.

db = aem_connect();
nothing #hide

sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 2):Minute(5):DateTime(2025, 1, 3))

# Storage energy limits show up more clearly over multi-day horizons, so we extend the
# horizon to 48 hours at 30-minute resolution and attach demand, market bids and
# availability.

interval = Minute(30)
horizon = Hour(48)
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
# Add a `DeviceModel` for `EnergyReservoirStorage` with `StorageDispatchWithReserves`.
# Setting `"reservation" => true` introduces a binary variable preventing simultaneous
# charging and discharging.

begin
    template = ProblemTemplate()
    set_device_model!(template, Line, StaticBranch)
    set_device_model!(template, PowerLoad, StaticPowerLoad)
    set_device_model!(template, RenewableDispatch, RenewableFullDispatch)
    set_device_model!(template, ThermalStandard, ThermalBasicUnitCommitment)
    set_device_model!(template, HydroDispatch, HydroDispatchRunOfRiver)
    set_network_model!(template, NetworkModel(AreaBalancePowerModel; use_slacks = true))
    set_device_model!(template, AreaInterchange, StaticBranch)
    storage_model = DeviceModel(
        EnergyReservoirStorage,
        StorageDispatchWithReserves;
        attributes = Dict(
            "reservation" => true,
            "energy_target" => false,
            "cycling_limits" => false,
            "regularization" => false,
        ),
    )
    set_device_model!(template, storage_model)
    template
end

solver = optimizer_with_attributes(HiGHS.Optimizer, "mip_rel_gap" => 0.05)
problem = DecisionModel(template, sys; optimizer = solver, horizon = horizon)
build!(problem; output_dir = mktempdir())
solve!(problem)
res = OptimizationProblemResults(problem)

# ## Battery behaviour: `BOWWBA1`
#
# Let's zoom in on a single battery: `BOWWBA1` (Bolivar Waste Water Treatment BESS) in South
# Australia, where high wind and solar penetration creates strong diurnal price swings.
# Reading `ActivePowerInVariable` and `ActivePowerOutVariable` shows its charging and
# discharging cycles:

batteries_in = read_variable(res, "ActivePowerInVariable__EnergyReservoirStorage")
batteries_out = read_variable(res, "ActivePowerOutVariable__EnergyReservoirStorage")
begin #hide
    batteries_all = vcat( #hide
        insertcols(batteries_in, :direction => "in"), #hide
        insertcols(batteries_out, :direction => "out"), #hide
    ) #hide
    bowwba1_power = subset(batteries_all, :name => ByRow(==("BOWWBA1"))) #hide
    plt = data(bowwba1_power) * #hide
        mapping(:DateTime, :value, color = :direction) * #hide
        visual(Lines) #hide
    draw(plt; figure = (; size = (800, 400), title = "BOWWBA1 Active Power (MW)")) #hide
end #hide

# Reading `EnergyVariable` tracks the battery's state of charge (MWh) as it fills and
# empties across the two days:

soc = read_variable(res, "EnergyVariable__EnergyReservoirStorage")
begin #hide
    bowwba1_soc = subset(soc, :name => ByRow(==("BOWWBA1"))) #hide
    plt = data(bowwba1_soc) * mapping(:DateTime, :value) * visual(Lines) #hide
    draw(plt; figure = (; size = (800, 400), title = "BOWWBA1 State of Charge (MWh)")) #hide
end #hide

# ## Regional dispatch with storage
#
# Finally, let's see how batteries fit into the regional generation mix. In the NEM,
# batteries were historically registered as separate generator and load units; the
# **Integrated Resource Provider (IRP)** category now captures their bidirectional role.
# Plotting net storage dispatch (`out - in`) shows batteries as positive when discharging
# and negative when charging:

begin #hide
    renewables = read_variable(res, "ActivePowerVariable__RenewableDispatch") #hide
    thermal = read_variable(res, "ActivePowerVariable__ThermalStandard") #hide
    hydro = read_variable(res, "ActivePowerVariable__HydroDispatch") #hide
    batteries_tot = @chain innerjoin(batteries_in, batteries_out, on = [:DateTime, :name]; makeunique = true) begin #hide
        select!(:DateTime, :name, [:value, :value_1] => ((in_, out_) -> out_ - in_) => :value) #hide
    end #hide
    gens_long = vcat(renewables, thermal, hydro, batteries_tot) #hide
    select!(gens_long, :DateTime, :name => :DUID, :value) #hide
    by_fuel = @chain select( #hide
        read_units(db, date_range), #hide
        [:DUID, :STATIONID, :CO2E_ENERGY_SOURCE, :REGIONID] #hide
    ) begin #hide
        rightjoin(gens_long, on = :DUID) #hide
        groupby([:CO2E_ENERGY_SOURCE, :REGIONID, :DateTime]) #hide
        combine(:value => sum => :value) #hide
        subset(:value => ByRow(!=(0.0))) #hide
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
    mapping_ = mapping(:DateTime, :value, color = :Source, layout = :REGIONID) #hide
    demand = data(loads) * mapping_ * visual(Lines, linestyle = (:dash, :dense)) #hide
    generation = data(by_fuel) * mapping_ * visual(Lines) #hide
    draw( #hide
        demand + generation, #hide
        scales(Color = (; palette = :tab10)); #hide
        figure = (; size = (1000, 800)), #hide
        legend = (; position = :bottom), #hide
    ) #hide
end #hide

# Ready to move from stock regional models to the full NEM Dispatch Engine? Start with
# [NEMDE as a JuMP model](@ref nemde-jump) or jump straight to
# [Running NEMDE dispatch](@ref run-nemde).
