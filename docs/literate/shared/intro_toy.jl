# Shared toy market helpers for the Intro to PowerSimulations.jl tutorials (`intro_psi`).
# Mirrors the data and models built step by step in `intro_jump.jl` and `intro_psy.jl`.

using Dates
using JuMP
using HiGHS
import PowerSystems as PSY

const T0 = DateTime(2025, 1, 1, 12, 0)
const RESOLUTION = Hour(1)
const BASE_POWER = 100.0 # MVA

"""
    build_toy_system() -> PSY.System

Build the two-region toy `PowerSystems.System` constructed step by step in `intro_psy.jl`.
"""
function build_toy_system()
    sys = PSY.System(BASE_POWER)

    nsw = PSY.Area(; name = "NSW1")
    vic = PSY.Area(; name = "VIC1")
    PSY.add_components!(sys, [nsw, vic])

    bus_nsw = PSY.ACBus(;
        number = 1,
        name = "NSW1-bus",
        available = true,
        bustype = PSY.ACBusTypes.REF,
        angle = 0.0,
        magnitude = 1.0,
        voltage_limits = (min = 0.9, max = 1.1),
        base_voltage = 330.0,
        area = nsw,
    )
    bus_vic = PSY.ACBus(;
        number = 2,
        name = "VIC1-bus",
        available = true,
        bustype = PSY.ACBusTypes.PQ,
        angle = 0.0,
        magnitude = 1.0,
        voltage_limits = (min = 0.9, max = 1.1),
        base_voltage = 330.0,
        area = vic,
    )
    PSY.add_components!(sys, [bus_nsw, bus_vic])

    coal_cost = PSY.CostCurve(
        PSY.PiecewiseIncrementalCurve(0.0, [0.0, 200.0, 350.0, 500.0], [25.0, 35.0, 55.0]),
    )
    coal = PSY.ThermalStandard(;
        name = "COAL1",
        available = true,
        status = true,
        bus = bus_nsw,
        active_power = 0.0,
        reactive_power = 0.0,
        rating = 500.0 / BASE_POWER,
        active_power_limits = (min = 100.0 / BASE_POWER, max = 500.0 / BASE_POWER),
        reactive_power_limits = nothing,
        ramp_limits = nothing,
        operation_cost = PSY.ThermalGenerationCost(;
            variable = coal_cost,
            fixed = 0.0,
            start_up = 0.0,
            shut_down = 0.0,
        ),
        base_power = BASE_POWER,
        time_limits = nothing,
        prime_mover_type = PSY.PrimeMovers.ST,
        fuel = PSY.ThermalFuels.COAL,
    )

    gas_cost = PSY.CostCurve(
        PSY.PiecewiseIncrementalCurve(0.0, [0.0, 100.0, 300.0, 400.0], [70.0, 110.0, 250.0]),
    )
    gas = PSY.ThermalStandard(;
        name = "GAS1",
        available = true,
        status = true,
        bus = bus_vic,
        active_power = 0.0,
        reactive_power = 0.0,
        rating = 400.0 / BASE_POWER,
        active_power_limits = (min = 50.0 / BASE_POWER, max = 400.0 / BASE_POWER),
        reactive_power_limits = nothing,
        ramp_limits = nothing,
        operation_cost = PSY.ThermalGenerationCost(;
            variable = gas_cost,
            fixed = 0.0,
            start_up = 0.0,
            shut_down = 0.0,
        ),
        base_power = BASE_POWER,
        time_limits = nothing,
        prime_mover_type = PSY.PrimeMovers.GT,
        fuel = PSY.ThermalFuels.NATURAL_GAS,
    )

    wind = PSY.RenewableDispatch(;
        name = "WIND1",
        available = true,
        bus = bus_nsw,
        active_power = 0.0,
        reactive_power = 0.0,
        rating = 150.0 / BASE_POWER,
        prime_mover_type = PSY.PrimeMovers.WT,
        reactive_power_limits = nothing,
        power_factor = 1.0,
        operation_cost = PSY.RenewableGenerationCost(nothing),
        base_power = BASE_POWER,
    )
    PSY.add_components!(sys, [coal, gas, wind])

    stamps = [T0, T0 + RESOLUTION]
    for (area, bus, demand_mw) in ((nsw, bus_nsw, 450.0), (vic, bus_vic, 380.0))
        load = PSY.PowerLoad(;
            name = "$(PSY.get_name(area))-load",
            available = true,
            bus = bus,
            active_power = demand_mw / BASE_POWER,
            reactive_power = 0.0,
            base_power = BASE_POWER,
            max_active_power = demand_mw / BASE_POWER,
            max_reactive_power = 0.0,
        )
        PSY.add_component!(sys, load)
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(;
                name = "max_active_power",
                data = PSY.TimeSeries.TimeArray(stamps, [1.0, 1.0]),
                scaling_factor_multiplier = PSY.get_max_active_power,
            ),
        )
    end
    PSY.transform_single_time_series!(sys, 2 * RESOLUTION, RESOLUTION)

    interchange = PSY.AreaInterchange(;
        name = "NSW1-VIC1",
        available = true,
        active_power_flow = 0.0,
        from_area = nsw,
        to_area = vic,
        flow_limits = (from_to = 100.0 / BASE_POWER, to_from = 100.0 / BASE_POWER),
    )
    PSY.add_component!(sys, interchange)
    return sys
end

"""
    solve_toy_jump() -> NamedTuple

Solve the two-region economic dispatch LP from `intro_jump.jl` and return dispatch, flow,
regional prices (in \$/MWh), and total cost (in \$).
"""
function solve_toy_jump()
    regions = ["NSW1", "VIC1"]
    demand = Dict("NSW1" => 450.0, "VIC1" => 380.0)
    generators = [
        (name = "COAL1", region = "NSW1", min_mw = 100.0, max_mw = 500.0, bands = [(200.0, 25.0), (150.0, 35.0), (150.0, 55.0)]),
        (name = "WIND1", region = "NSW1", min_mw = 0.0, max_mw = 150.0, bands = [(150.0, 0.0)]),
        (name = "GAS1", region = "VIC1", min_mw = 50.0, max_mw = 400.0, bands = [(100.0, 70.0), (200.0, 110.0), (100.0, 250.0)]),
    ]
    gen_by_name = Dict(g.name => g for g in generators)
    gen_names = [g.name for g in generators]
    max_flow = 100.0

    model = Model(HiGHS.Optimizer)
    set_silent(model)

    @variable(model, 0 <= cleared[g in gen_names, b in eachindex(gen_by_name[g].bands)] <= gen_by_name[g].bands[b][1])
    @expression(model, dispatch[g in gen_names], sum(cleared[g, b] for b in eachindex(gen_by_name[g].bands)))
    @variable(model, -max_flow <= flow <= max_flow)

    @constraint(model, gen_min[g in gen_names], dispatch[g] >= gen_by_name[g].min_mw)
    @constraint(model, gen_max[g in gen_names], dispatch[g] <= gen_by_name[g].max_mw)

    exported(r) = r == "NSW1" ? flow : -flow
    @constraint(
        model,
        balance[r in regions],
        sum(dispatch[g.name] for g in generators if g.region == r) - exported(r) == demand[r]
    )

    @objective(
        model,
        Min,
        sum(gen_by_name[g].bands[b][2] * cleared[g, b] for g in gen_names for b in eachindex(gen_by_name[g].bands))
    )

    optimize!(model)
    @assert termination_status(model) == OPTIMAL

    return (;
        dispatch = Dict(g => value(dispatch[g]) for g in gen_names),
        flow = value(flow),
        price = Dict(r => dual(balance[r]) for r in regions),
        objective = objective_value(model),
    )
end
