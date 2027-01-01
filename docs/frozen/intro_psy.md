<!-- frozen source=6f2646b99f0024ed4d7d873bd7850342f0336c269b7c8140102c2ad3eda2da52 -->
```@meta
EditURL = "../../literate/tutorials/intro_psy.jl"
```

````julia
begin
    using PowerSystems
    using Dates
    using DataFrames
    import PowerSystems as PSY
end;
````

# [Building a PowerSystems.jl System](@id intro-psy)

In [Economic dispatch in JuMP](@ref intro-jump), our two-region market lived in plain Julia
dictionaries and named tuples. [PowerSystems.jl](https://sienna-platform.github.io/PowerSystems.jl/stable/)
(PSY) provides a typed data model for power systems so that market data can be validated,
inspected, serialized, and shared across different optimization models.

Here we build that exact same two-region market as a `PSY.System` using only stock PSY
components:

| Toy market object | PSY component type | Key fields |
| --- | --- | --- |
| Region (`NSW1`, `VIC1`) | `Area` | `name` |
| Regional node | `ACBus` | `area`, `base_voltage`, `bustype` |
| Coal / gas generator | `ThermalStandard` | `active_power_limits`, `operation_cost` |
| Wind farm | `RenewableDispatch` | `rating`, `operation_cost` |
| Regional demand | `PowerLoad` | `max_active_power` + time series |
| Interconnector | `AreaInterchange` | `from_area`, `to_area`, `flow_limits` |

## System base and topology

Every `System` has a system base power (`BASE_POWER = 100.0` MVA). By default, PSY stores
power quantities on components in **per-unit** of the system base (so 450 MW is `4.5` pu).

First we create the empty `System`, add one `Area` per region, and place an `ACBus` in each
`Area`:

````julia
const BASE_POWER = 100.0 # MVA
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
PSY.add_components!(sys, [bus_nsw, bus_vic]);
````

## Generators and cost curves

A piecewise-linear marginal cost curve is represented by a `PiecewiseIncrementalCurve`
wrapped in a `CostCurve`. Its x-coordinates are the cumulative MW breakpoints starting at 0,
and its y-coordinates are the marginal cost (\$/MWh) on each segment.

We construct `COAL1` and `GAS1` as `ThermalStandard` units with `ThermalGenerationCost`, and
`WIND1` as a `RenewableDispatch` unit with zero marginal cost:

````julia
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

PSY.add_components!(sys, [coal, gas, wind]);
````

Components can be queried back by type and name. For example, reading `COAL1`'s cost bands
back from `sys`:

````julia
coal_curve = PSY.get_function_data(
    PSY.get_variable(PSY.get_operation_cost(PSY.get_component(PSY.ThermalStandard, sys, "COAL1"))),
)
DataFrame(
    cumulative_MW = PSY.get_x_coords(coal_curve)[2:end],
    marginal_cost = PSY.get_y_coords(coal_curve),
)
````

```@raw html
<div><div style = "float: left;"><span>3×2 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">cumulative_MW</th><th style = "text-align: left;">marginal_cost</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "Float64" style = "text-align: left;">Float64</th><th title = "Float64" style = "text-align: left;">Float64</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: right;">200.0</td><td style = "text-align: right;">25.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: right;">350.0</td><td style = "text-align: right;">35.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: right;">500.0</td><td style = "text-align: right;">55.0</td></tr></tbody></table></div>
```

## Loads and time series

Component fields are constants. Any quantity that can vary over time (such as demand or
renewable availability) is attached as a **time series**. Here each `PowerLoad` carries a
`SingleTimeSeries` named `"max_active_power"` that scales its `max_active_power` field.

`PowerSimulations.jl` reads time series as forecast windows rather than raw single series.
Calling `transform_single_time_series!` converts the single series into deterministic
forecast windows. Two hourly stamps (`Hour(2)` horizon, `Hour(1)` interval) is the shortest
window PSY accepts, even when we solve only the first hour.

````julia
const T0 = DateTime(2025, 1, 1, 12, 0)
const RESOLUTION = Hour(1)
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

PSY.transform_single_time_series!(sys, 2 * RESOLUTION, RESOLUTION);
````

## Interconnector

An `AreaInterchange` connects two `Area`s with directional transfer limits (`from_to` and
`to_from`, in per-unit of `BASE_POWER`):

````julia
interchange = PSY.AreaInterchange(;
    name = "NSW1-VIC1",
    available = true,
    active_power_flow = 0.0,
    from_area = nsw,
    to_area = vic,
    flow_limits = (from_to = 100.0 / BASE_POWER, to_from = 100.0 / BASE_POWER),
)
PSY.add_component!(sys, interchange);
````

## Inspecting the `System`

Every component of the two-region market now lives inside `sys`:

````julia
component_types = (
    PSY.Area,
    PSY.ACBus,
    PSY.ThermalStandard,
    PSY.RenewableDispatch,
    PSY.PowerLoad,
    PSY.AreaInterchange,
)
DataFrame(
    component_type = [string(nameof(T)) for T in component_types],
    count = [length(PSY.get_components(T, sys)) for T in component_types],
)
````

```@raw html
<div><div style = "float: left;"><span>6×2 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">component_type</th><th style = "text-align: left;">count</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "String" style = "text-align: left;">String</th><th title = "Int64" style = "text-align: left;">Int64</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">Area</td><td style = "text-align: right;">2</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">ACBus</td><td style = "text-align: right;">2</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: right;">2</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">4</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: right;">1</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">5</td><td style = "text-align: left;">PowerLoad</td><td style = "text-align: right;">2</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">6</td><td style = "text-align: left;">AreaInterchange</td><td style = "text-align: right;">1</td></tr></tbody></table></div>
```

Notice that `sys` contains only **data**: nothing in it specifies whether generators can
commit on/off, whether transmission is copper-plate or zonal, or what solver to use. In
[Solving with PowerSimulations.jl](@ref intro-psi), we pair this `System` with stock
`PowerSimulations.jl` formulations and solve it.
