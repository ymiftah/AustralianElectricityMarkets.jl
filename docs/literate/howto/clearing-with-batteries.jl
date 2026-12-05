begin
    using AustralianElectricityMarkets
    using AustralianElectricityMarketsData: populate
    using PowerSystems
    using PowerSimulations
    using HydroPowerSimulations
    using StorageSystemsSimulations
    using Chain
    using DataFrames
    using AlgebraOfGraphics, CairoMakie
    using Dates
    using HiGHS
end

# # [Clearing with batteries](@id regional-batteries)
#
# Adds `EnergyReservoirStorage` units with the stock `StorageDispatchWithReserves`
# formulation to a 48-hour, 30-minute regional market clearing run (energy only; NEMDE
# dispatch uses its own battery formulation). For FCAS participation, see
# [FCAS capability and co-optimisation](@ref nemde-fcas).
#
# ## Build the system
#
# Requires cached tables for `table_requirements(RegionalNetworkConfiguration())` over
# `2025-01-02` to `2025-01-04` (see [Gather and manage market data](@ref gather-data)).

db = aem_connect();

sys = nem_system(db, RegionalNetworkConfiguration(); date_range = DateTime(2025, 1, 2):Minute(5):DateTime(2025, 1, 3))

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

# ## Build and solve the problem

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

# ## Battery dispatch: `BOWWBA1`
#
# Charging (`ActivePowerInVariable`) and discharging (`ActivePowerOutVariable`) for `BOWWBA1`
# in South Australia:

batteries_in = read_variable(res, "ActivePowerInVariable__EnergyReservoirStorage")
batteries_out = read_variable(res, "ActivePowerOutVariable__EnergyReservoirStorage")

begin
    batteries_all = vcat(
        insertcols(batteries_in, :direction => "in"),
        insertcols(batteries_out, :direction => "out"),
    )
    bowwba1_power = subset(batteries_all, :name => ByRow(==("BOWWBA1")))
    plt = data(bowwba1_power) *
        mapping(:DateTime, :value, color = :direction) *
        visual(Lines)
    draw(plt; figure = (; size = (800, 400), title = "BOWWBA1 Active Power (MW)"))
end

# State of charge (`EnergyVariable`) for `BOWWBA1`:

begin
    soc = read_variable(res, "EnergyVariable__EnergyReservoirStorage")
    bowwba1_soc = subset(soc, :name => ByRow(==("BOWWBA1")))
    plt = data(bowwba1_soc) * mapping(:DateTime, :value) * visual(Lines)
    draw(plt; figure = (; size = (800, 400), title = "BOWWBA1 State of Charge (MWh)"))
end

# ## Regional dispatch with storage
#
# Net storage dispatch (`out - in`) is positive when discharging and negative when charging:

begin
    renewables = read_variable(res, "ActivePowerVariable__RenewableDispatch")
    thermal = read_variable(res, "ActivePowerVariable__ThermalStandard")
    hydro = read_variable(res, "ActivePowerVariable__HydroDispatch")

    batteries_tot = @chain innerjoin(batteries_in, batteries_out, on = [:DateTime, :name]; makeunique = true) begin
        select!(:DateTime, :name, [:value, :value_1] => ((in_, out_) -> out_ - in_) => :value)
    end

    gens_long = vcat(renewables, thermal, hydro, batteries_tot)
    select!(gens_long, :DateTime, :name => :DUID, :value)

    by_fuel = @chain select(
        read_units(db, date_range),
        [:DUID, :STATIONID, :CO2E_ENERGY_SOURCE, :REGIONID]
    ) begin
        rightjoin(gens_long, on = :DUID)
        groupby([:CO2E_ENERGY_SOURCE, :REGIONID, :DateTime])
        combine(:value => sum => :value)
        subset(:value => ByRow(!=(0.0)))
        dropmissing!
        select!(:DateTime, :REGIONID, :CO2E_ENERGY_SOURCE => :Source, :value)
    end

    loads = @chain res begin
        read_parameter("ActivePowerTimeSeriesParameter__PowerLoad")
        transform!(:name => ByRow(x -> split(x, " ")[1]) => :REGIONID)
        subset!(:REGIONID => ByRow(!=("SNOWY1")))
        insertcols!(:Source => "Region demand")
        select!(:DateTime, :REGIONID, :Source, :value => ByRow(-) => :value)
    end

    mapping_ = mapping(:DateTime, :value, color = :Source, layout = :REGIONID)
    demand = data(loads) * mapping_ * visual(Lines, linestyle = (:dash, :dense))
    generation = data(by_fuel) * mapping_ * visual(Lines)
    draw(
        demand + generation,
        scales(Color = (; palette = :tab10));
        figure = (; size = (1000, 800)),
        legend = (; position = :bottom),
    )
end
