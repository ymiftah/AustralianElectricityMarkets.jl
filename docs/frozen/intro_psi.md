<!-- frozen source=68caa03b431381724c8c3ba6e569a68c26cb5827b9fbefddb3631de12fcdd95e -->
```@meta
EditURL = "../../literate/tutorials/intro_psi.jl"
```

````julia
begin
    using PowerSystems
    using PowerSimulations
    using JuMP
    using HiGHS
    using DataFrames
    using Dates

    import PowerSystems as PSY
    import PowerSimulations as PSI
end;

````

# [Solving with PowerSimulations.jl](@id intro-psi)

In [Economic dispatch in JuMP](@ref intro-jump) we wrote a two-region dispatch LP by hand,
and in [Building a PowerSystems.jl System](@ref intro-psy) we packed the market data into a
`PowerSystems.jl` `System`. Here we use
[PowerSimulations.jl](https://sienna-platform.github.io/PowerSimulations.jl/stable/) (PSI) to
generate and solve that same JuMP model automatically from the `System`.

PSI separates an optimization problem into three layers:

| Layer | Question answered | Package and object |
| --- | --- | --- |
| **Data** | What components exist and what are their parameters? | `PowerSystems.jl`: `System` |
| **Formulation** | How is a component type modelled mathematically? | `PowerSimulations.jl`: formulation types (e.g. `ThermalBasicDispatch`) |
| **Problem** | Which formulation applies to which component, over which horizon? | `PowerSimulations.jl`: `ProblemTemplate` and `DecisionModel` |

Rather than writing JuMP variables and constraints by hand, PSI uses Julia's **multiple
dispatch** on `(ComponentType, FormulationType)` to assemble the JuMP model from the
`System`.

## Starting from the `System`

We start from the two-region `System` constructed step by step in
[Building a PowerSystems.jl System](@ref intro-psy):

````julia
sys = build_toy_system()
````

```@raw html
<table>
  <thead>
    <tr class = "title">
      <td colspan = "2" style = "font-size: x-large; font-weight: bold; text-align: center;">System</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">Property</th>
      <th style = "font-weight: bold; text-align: left;">Value</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">Name</td>
      <td style = "text-align: left;"></td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Description</td>
      <td style = "text-align: left;"></td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">System Units Base</td>
      <td style = "text-align: left;">SYSTEM_BASE</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Base Power</td>
      <td style = "text-align: left;">100.0</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Base Frequency</td>
      <td style = "text-align: left;">60.0</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Num Components</td>
      <td style = "text-align: left;">10</td>
    </tr>
  </tbody>
</table>

<table>
  <thead>
    <tr class = "title">
      <td colspan = "2" style = "font-size: x-large; font-weight: bold; text-align: center;">Static Components</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">Type</th>
      <th style = "font-weight: bold; text-align: left;">Count</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">ACBus</td>
      <td style = "text-align: left;">2</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Area</td>
      <td style = "text-align: left;">2</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">AreaInterchange</td>
      <td style = "text-align: left;">1</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerLoad</td>
      <td style = "text-align: left;">2</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">RenewableDispatch</td>
      <td style = "text-align: left;">1</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">ThermalStandard</td>
      <td style = "text-align: left;">2</td>
    </tr>
  </tbody>
</table>

<table>
  <thead>
    <tr class = "title">
      <td colspan = "8" style = "font-size: x-large; font-weight: bold; text-align: center;">StaticTimeSeries Summary</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">owner_type</th>
      <th style = "font-weight: bold; text-align: left;">owner_category</th>
      <th style = "font-weight: bold; text-align: left;">name</th>
      <th style = "font-weight: bold; text-align: left;">time_series_type</th>
      <th style = "font-weight: bold; text-align: left;">initial_timestamp</th>
      <th style = "font-weight: bold; text-align: left;">resolution</th>
      <th style = "font-weight: bold; text-align: left;">count</th>
      <th style = "font-weight: bold; text-align: left;">time_step_count</th>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">Dates.CompoundPeriod</th>
      <th style = "text-align: left;">Int64</th>
      <th style = "text-align: left;">Int64</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerLoad</td>
      <td style = "text-align: left;">Component</td>
      <td style = "text-align: left;">max_active_power</td>
      <td style = "text-align: left;">SingleTimeSeries</td>
      <td style = "text-align: left;">2025-01-01T12:00:00</td>
      <td style = "text-align: left;">1 hour</td>
      <td style = "text-align: left;">2</td>
      <td style = "text-align: left;">2</td>
    </tr>
  </tbody>
</table>
<table>
  <thead>
    <tr class = "title">
      <td colspan = "10" style = "font-size: x-large; font-weight: bold; text-align: center;">Forecast Summary</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">owner_type</th>
      <th style = "font-weight: bold; text-align: left;">owner_category</th>
      <th style = "font-weight: bold; text-align: left;">name</th>
      <th style = "font-weight: bold; text-align: left;">time_series_type</th>
      <th style = "font-weight: bold; text-align: left;">initial_timestamp</th>
      <th style = "font-weight: bold; text-align: left;">resolution</th>
      <th style = "font-weight: bold; text-align: left;">count</th>
      <th style = "font-weight: bold; text-align: left;">horizon</th>
      <th style = "font-weight: bold; text-align: left;">interval</th>
      <th style = "font-weight: bold; text-align: left;">window_count</th>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">String</th>
      <th style = "text-align: left;">Dates.CompoundPeriod</th>
      <th style = "text-align: left;">Int64</th>
      <th style = "text-align: left;">Dates.CompoundPeriod</th>
      <th style = "text-align: left;">Dates.CompoundPeriod</th>
      <th style = "text-align: left;">Int64</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerLoad</td>
      <td style = "text-align: left;">Component</td>
      <td style = "text-align: left;">max_active_power</td>
      <td style = "text-align: left;">DeterministicSingleTimeSeries</td>
      <td style = "text-align: left;">2025-01-01T12:00:00</td>
      <td style = "text-align: left;">1 hour</td>
      <td style = "text-align: left;">2</td>
      <td style = "text-align: left;">2 hours</td>
      <td style = "text-align: left;">1 hour</td>
      <td style = "text-align: left;">1</td>
    </tr>
  </tbody>
</table>

```

## Defining the `ProblemTemplate` and `DecisionModel`

A `ProblemTemplate` specifies:

1. The **network model**, which determines how power balance is written.
   `AreaBalancePowerModel` writes one balance constraint per `Area`, coupled by
   `AreaInterchange` flows. Passing `duals = [CopperPlateBalanceConstraint]` tells PSI to
   record the dual (marginal price) of each area's balance row.
2. A **device model** pairing each component type with a stock PSI formulation:
   - `ThermalStandard` with `ThermalBasicDispatch` (continuous dispatch between min/max limits at piecewise-linear cost)
   - `RenewableDispatch` with `RenewableFullDispatch` (curtailable renewable output up to its rating)
   - `PowerLoad` with `StaticPowerLoad` (fixed demand read from its time series)
   - `AreaInterchange` with `StaticBranch` (signed transfer flow within `flow_limits`)

````julia
network = PSI.NetworkModel(
    PSI.AreaBalancePowerModel;
    duals = [PSI.CopperPlateBalanceConstraint],
)
template = PSI.ProblemTemplate(network)
PSI.set_device_model!(template, PSY.ThermalStandard, PSI.ThermalBasicDispatch)
PSI.set_device_model!(template, PSY.RenewableDispatch, PSI.RenewableFullDispatch)
PSI.set_device_model!(template, PSY.PowerLoad, PSI.StaticPowerLoad)
PSI.set_device_model!(template, PSY.AreaInterchange, PSI.StaticBranch)
template
````

```@raw html
<table>
  <thead>
    <tr class = "title">
      <td colspan = "2" style = "font-size: x-large; font-weight: bold; text-align: center;">Network Model</td>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">Network Model</td>
      <td style = "text-align: left;">PowerSimulations.AreaBalancePowerModel</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Slacks</td>
      <td style = "text-align: left;">false</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">PTDF</td>
      <td style = "text-align: left;">false</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">Duals</td>
      <td style = "text-align: left;">PowerSimulations.CopperPlateBalanceConstraint</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">HVDC Network Model</td>
      <td style = "text-align: left;">None</td>
    </tr>
  </tbody>
</table>

<table>
  <thead>
    <tr class = "title">
      <td colspan = "3" style = "font-size: x-large; font-weight: bold; text-align: center;">Device Models</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">Device Type</th>
      <th style = "font-weight: bold; text-align: left;">Formulation</th>
      <th style = "font-weight: bold; text-align: left;">Slacks</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerSystems.ThermalStandard</td>
      <td style = "text-align: left;">PowerSimulations.ThermalBasicDispatch</td>
      <td style = "text-align: left;">false</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerSystems.PowerLoad</td>
      <td style = "text-align: left;">PowerSimulations.StaticPowerLoad</td>
      <td style = "text-align: left;">false</td>
    </tr>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerSystems.RenewableDispatch</td>
      <td style = "text-align: left;">PowerSimulations.RenewableFullDispatch</td>
      <td style = "text-align: left;">false</td>
    </tr>
  </tbody>
</table>

<table>
  <thead>
    <tr class = "title">
      <td colspan = "3" style = "font-size: x-large; font-weight: bold; text-align: center;">Branch Models</td>
    </tr>
    <tr class = "columnLabelRow">
      <th style = "font-weight: bold; text-align: left;">Branch Type</th>
      <th style = "font-weight: bold; text-align: left;">Formulation</th>
      <th style = "font-weight: bold; text-align: left;">Slacks</th>
    </tr>
  </thead>
  <tbody>
    <tr class = "dataRow">
      <td style = "text-align: left;">PowerSystems.AreaInterchange</td>
      <td style = "text-align: left;">PowerSimulations.StaticBranch</td>
      <td style = "text-align: left;">false</td>
    </tr>
  </tbody>
</table>

```

A `DecisionModel` binds the `template` to `sys`, attaches a JuMP solver (`HiGHS`), and sets
the horizon (`Hour(1)`), resolution (`Hour(1)`), and starting timestamp (`T0`):

````julia
model_psi = PSI.DecisionModel(
    template,
    sys;
    optimizer = optimizer_with_attributes(HiGHS.Optimizer, "output_flag" => false),
    horizon = RESOLUTION,
    resolution = RESOLUTION,
    initial_time = T0,
    name = "intro_psi",
    store_variable_names = true,
);
````

## How `build!` constructs the JuMP model

Calling `build!` executes a fixed sequence of construction phases, passing a shared
`OptimizationContainer` through each stage:

| # | Phase | Stage | What it adds |
| --- | --- | --- | --- |
| 0 | System | expressions | an empty `ActivePowerBalance` expression per `Area` |
| 1 | Devices | arguments | generator variables, load parameters, balance contributions |
| 2 | Services | arguments | service variables and expressions (none in this toy) |
| 3 | Branches | arguments | interconnector flow variables and balance contributions |
| 4 | Devices | model | generator operating limits and cost terms |
| 5 | Network | model | area power-balance constraints |
| 6 | Branches | model | interconnector flow-limit constraints |
| 7 | Services | model | service constraints (none in this toy) |
| 8 | Objective | assembly | sums every registered cost term into the JuMP objective |

![](intro_psi-10.png)

Splitting **arguments** (variables, parameters, shared expressions) from **model**
(constraints and costs) is why PSI is modular: each generator and interconnector adds its
own term to `ActivePowerBalance` during phases 1 and 3, so phase 5 can write the balance
constraints without knowing which device types exist in the `System`. Adding a new
technology (like batteries or hydro) requires no changes to the network balance code.

Let us build the model now:

````julia
build_status = PSI.build!(model_psi; output_dir = mktempdir())
````

````
InfrastructureSystems.Optimization.ModelBuildStatusModule.ModelBuildStatus.BUILT = 0
````

## Inspecting the container and underlying JuMP model

Everything the phases created is stored in the `OptimizationContainer`, indexed by typed
keys `(EntryType, ComponentType)` rather than plain variable names:

````julia
container = PSI.get_optimization_container(model_psi)

function container_keys(container)
    rows = NamedTuple{(:kind, :entry, :component, :meta), NTuple{4, String}}[]
    for (kind, entries) in (
            "variable" => PSI.get_variables(container),
            "expression" => PSI.get_expressions(container),
            "parameter" => PSI.get_parameters(container),
            "constraint" => PSI.get_constraints(container),
        )
        for key in keys(entries)
            push!(
                rows,
                (;
                    kind,
                    entry = string(nameof(PSI.IS.Optimization.get_entry_type(key))),
                    component = string(nameof(PSI.IS.Optimization.get_component_type(key))),
                    key.meta,
                ),
            )
        end
    end
    return sort!(DataFrame(rows), [:kind, :entry])
end
container_keys(container)
````

```@raw html
<div><div style = "float: left;"><span>25×4 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">kind</th><th style = "text-align: left;">entry</th><th style = "text-align: left;">component</th><th style = "text-align: left;">meta</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "String" style = "text-align: left;">String</th><th title = "String" style = "text-align: left;">String</th><th title = "String" style = "text-align: left;">String</th><th title = "String" style = "text-align: left;">String</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">ActivePowerVariableLimitsConstraint</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;">lb</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">ActivePowerVariableLimitsConstraint</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;">ub</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">CopperPlateBalanceConstraint</td><td style = "text-align: left;">Area</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">4</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">FlowLimitConstraint</td><td style = "text-align: left;">AreaInterchange</td><td style = "text-align: left;">ub</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">5</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">FlowLimitConstraint</td><td style = "text-align: left;">AreaInterchange</td><td style = "text-align: left;">lb</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">6</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">PiecewiseLinearCostConstraint</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">7</td><td style = "text-align: left;">constraint</td><td style = "text-align: left;">PiecewiseLinearCostConstraint</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;">normalization</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">8</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ActivePowerBalance</td><td style = "text-align: left;">Area</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">9</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ActivePowerRangeExpressionLB</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">10</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ActivePowerRangeExpressionUB</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">11</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">CurtailmentCostExpression</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">12</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">FixedCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">13</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">FixedCostExpression</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">14</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">FuelCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">15</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ProductionCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">16</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ProductionCostExpression</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">17</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">ShutDownCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">18</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">StartUpCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">19</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">VOMCostExpression</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">20</td><td style = "text-align: left;">expression</td><td style = "text-align: left;">VOMCostExpression</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">21</td><td style = "text-align: left;">parameter</td><td style = "text-align: left;">ActivePowerTimeSeriesParameter</td><td style = "text-align: left;">PowerLoad</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">22</td><td style = "text-align: left;">variable</td><td style = "text-align: left;">ActivePowerVariable</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">23</td><td style = "text-align: left;">variable</td><td style = "text-align: left;">ActivePowerVariable</td><td style = "text-align: left;">RenewableDispatch</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">24</td><td style = "text-align: left;">variable</td><td style = "text-align: left;">FlowActivePowerVariable</td><td style = "text-align: left;">AreaInterchange</td><td style = "text-align: left;"></td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">25</td><td style = "text-align: left;">variable</td><td style = "text-align: left;">PiecewiseLinearCostVariable</td><td style = "text-align: left;">ThermalStandard</td><td style = "text-align: left;"></td></tr></tbody></table></div>
```

Each piece of [our hand-written JuMP model](@ref intro-jump) maps directly to a typed entry
in the container:

| JuMP model | PSI container entry | Phase |
| --- | --- | --- |
| `dispatch[g]` | variable `ActivePowerVariable` | 1 |
| `cleared[g, b]` and cost | variable `PiecewiseLinearCostVariable`, constraint `PiecewiseLinearCostConstraint` | 1 and 4 |
| `demand[r]` | parameter `ActivePowerTimeSeriesParameter` on `PowerLoad` | 1 |
| `gen_min`, `gen_max` | constraint `ActivePowerVariableLimitsConstraint` (`lb`, `ub`) | 4 |
| `flow` | variable `FlowActivePowerVariable` | 3 |
| `balance[r]` | expression `ActivePowerBalance`, constraint `CopperPlateBalanceConstraint` on `Area` | 0, 1, 3 and 5 |
| `-max_flow <= flow <= max_flow` | constraint `FlowLimitConstraint` (`lb`, `ub`) | 6 |

Underneath the container is an ordinary JuMP `Model`, accessible via `get_jump_model`. With
three generators and a single hour, we can print the entire generated LP:

````julia
print(PSI.get_jump_model(container))
````

````
Min 7000 PiecewiseLinearCostVariable_GAS1_{pwl_2, 1} + 29000 PiecewiseLinearCostVariable_GAS1_{pwl_3, 1} + 54000 PiecewiseLinearCostVariable_GAS1_{pwl_4, 1} + 5000 PiecewiseLinearCostVariable_COAL1_{pwl_2, 1} + 10250 PiecewiseLinearCostVariable_COAL1_{pwl_3, 1} + 18500 PiecewiseLinearCostVariable_COAL1_{pwl_4, 1}
Subject to
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} - PiecewiseLinearCostVariable_GAS1_{pwl_2, 1} - 3 PiecewiseLinearCostVariable_GAS1_{pwl_3, 1} - 4 PiecewiseLinearCostVariable_GAS1_{pwl_4, 1} = 0
 PiecewiseLinearCostVariable_GAS1_{pwl_1, 1} + PiecewiseLinearCostVariable_GAS1_{pwl_2, 1} + PiecewiseLinearCostVariable_GAS1_{pwl_3, 1} + PiecewiseLinearCostVariable_GAS1_{pwl_4, 1} = 1
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} - 2 PiecewiseLinearCostVariable_COAL1_{pwl_2, 1} - 3.5 PiecewiseLinearCostVariable_COAL1_{pwl_3, 1} - 5 PiecewiseLinearCostVariable_COAL1_{pwl_4, 1} = 0
 PiecewiseLinearCostVariable_COAL1_{pwl_1, 1} + PiecewiseLinearCostVariable_COAL1_{pwl_2, 1} + PiecewiseLinearCostVariable_COAL1_{pwl_3, 1} + PiecewiseLinearCostVariable_COAL1_{pwl_4, 1} = 1
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} + PowerSimulations.ActivePowerVariable_PowerSystems.RenewableDispatch_{WIND1, 1} - FlowActivePowerVariable_AreaInterchange_{NSW1-VIC1, 1} = 4.5
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} + FlowActivePowerVariable_AreaInterchange_{NSW1-VIC1, 1} = 3.8
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} ≥ 0.5
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} ≥ 1
 FlowActivePowerVariable_AreaInterchange_{NSW1-VIC1, 1} ≥ -1
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} ≤ 4
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} ≤ 5
 FlowActivePowerVariable_AreaInterchange_{NSW1-VIC1, 1} ≤ 1
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} ≥ 0
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} ≥ 0
 PowerSimulations.ActivePowerVariable_PowerSystems.RenewableDispatch_{WIND1, 1} ≥ 0
 PiecewiseLinearCostVariable_GAS1_{pwl_1, 1} ≥ 0
 PiecewiseLinearCostVariable_GAS1_{pwl_2, 1} ≥ 0
 PiecewiseLinearCostVariable_GAS1_{pwl_3, 1} ≥ 0
 PiecewiseLinearCostVariable_GAS1_{pwl_4, 1} ≥ 0
 PiecewiseLinearCostVariable_COAL1_{pwl_1, 1} ≥ 0
 PiecewiseLinearCostVariable_COAL1_{pwl_2, 1} ≥ 0
 PiecewiseLinearCostVariable_COAL1_{pwl_3, 1} ≥ 0
 PiecewiseLinearCostVariable_COAL1_{pwl_4, 1} ≥ 0
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{GAS1, 1} ≤ 4
 PowerSimulations.ActivePowerVariable_PowerSystems.ThermalStandard_{COAL1, 1} ≤ 5
 PowerSimulations.ActivePowerVariable_PowerSystems.RenewableDispatch_{WIND1, 1} ≤ 1.5
 PiecewiseLinearCostVariable_GAS1_{pwl_1, 1} ≤ 1
 PiecewiseLinearCostVariable_GAS1_{pwl_2, 1} ≤ 1
 PiecewiseLinearCostVariable_GAS1_{pwl_3, 1} ≤ 1
 PiecewiseLinearCostVariable_GAS1_{pwl_4, 1} ≤ 1
 PiecewiseLinearCostVariable_COAL1_{pwl_1, 1} ≤ 1
 PiecewiseLinearCostVariable_COAL1_{pwl_2, 1} ≤ 1
 PiecewiseLinearCostVariable_COAL1_{pwl_3, 1} ≤ 1
 PiecewiseLinearCostVariable_COAL1_{pwl_4, 1} ≤ 1

````

Three stock PSI conventions are visible in the printout:

- **Per-unit scaling**: variables and right-hand sides are in per-unit of `BASE_POWER = 100.0`
  MVA (so `NSW1`'s 450 MW demand appears as `4.5`).
- **Piecewise-linear cost formulation**: PSI expresses piecewise-linear costs as convex
  weights (`PiecewiseLinearCostVariable`) on the curve's breakpoints summing to 1, rather than
  separate MW-per-band variables. For convex (non-decreasing) marginal costs, both produce the
  exact same optimal dispatch and cost. `WIND1` has zero marginal cost and adds no cost
  variables.
- **Parameters**: load demand enters the balance constraint as a JuMP parameter, so PSI can
  update time-series values across simulation steps without rebuilding the model.

## Solving and comparing with JuMP

Calling `solve!` optimizes the model, and `OptimizationProblemResults` reads variables and
duals back by `"Entry__Component"` key. Variable values are returned in MW; balance duals
are per unit of `BASE_POWER`, so dividing by `BASE_POWER` converts them to \$/MWh:

````julia
solve_status = PSI.solve!(model_psi)
results = PSI.OptimizationProblemResults(model_psi)

psi_dispatch = Dict(
    r.name => r.value
        for key in ("ThermalStandard", "RenewableDispatch")
        for r in eachrow(PSI.read_variable(results, "ActivePowerVariable__$key"))
)
psi_flow = only(PSI.read_variable(results, "FlowActivePowerVariable__AreaInterchange").value)
psi_price = Dict(
    r.name => r.value / BASE_POWER
        for r in eachrow(PSI.read_dual(results, "CopperPlateBalanceConstraint__Area"))
)
psi_objective = only(values(PSI.get_objective_value(results)))
````

````
39800.0
````

Comparing against the hand-written JuMP solution from
[Economic dispatch in JuMP](@ref intro-jump):

````julia
jump_ref = solve_toy_jump()

comparison = DataFrame(
    quantity = [
        "COAL1 (MW)",
        "WIND1 (MW)",
        "GAS1 (MW)",
        "Flow NSW1 -> VIC1 (MW)",
        "NSW1 price (\$/MWh)",
        "VIC1 price (\$/MWh)",
        "Total cost (\$)",
    ],
    JuMP = [
        jump_ref.dispatch["COAL1"],
        jump_ref.dispatch["WIND1"],
        jump_ref.dispatch["GAS1"],
        jump_ref.flow,
        jump_ref.price["NSW1"],
        jump_ref.price["VIC1"],
        jump_ref.objective,
    ],
    PSI = [
        psi_dispatch["COAL1"],
        psi_dispatch["WIND1"],
        psi_dispatch["GAS1"],
        psi_flow,
        psi_price["NSW1"],
        psi_price["VIC1"],
        psi_objective,
    ],
)
comparison.difference = comparison.PSI .- comparison.JuMP
comparison
````

```@raw html
<div><div style = "float: left;"><span>7×4 DataFrame</span></div><div style = "clear: both;"></div></div><div class = "data-frame" style = "overflow-x: scroll;"><table class = "data-frame" style = "margin-bottom: 6px;"><thead><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;">Row</th><th style = "text-align: left;">quantity</th><th style = "text-align: left;">JuMP</th><th style = "text-align: left;">PSI</th><th style = "text-align: left;">difference</th></tr><tr class = "columnLabelRow"><th class = "stubheadLabel" style = "font-weight: bold; text-align: right;"></th><th title = "String" style = "text-align: left;">String</th><th title = "Float64" style = "text-align: left;">Float64</th><th title = "Float64" style = "text-align: left;">Float64</th><th title = "Float64" style = "text-align: left;">Float64</th></tr></thead><tbody><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">1</td><td style = "text-align: left;">COAL1 (MW)</td><td style = "text-align: right;">400.0</td><td style = "text-align: right;">400.0</td><td style = "text-align: right;">0.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">2</td><td style = "text-align: left;">WIND1 (MW)</td><td style = "text-align: right;">150.0</td><td style = "text-align: right;">150.0</td><td style = "text-align: right;">0.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">3</td><td style = "text-align: left;">GAS1 (MW)</td><td style = "text-align: right;">280.0</td><td style = "text-align: right;">280.0</td><td style = "text-align: right;">0.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">4</td><td style = "text-align: left;">Flow NSW1 -&gt; VIC1 (MW)</td><td style = "text-align: right;">100.0</td><td style = "text-align: right;">100.0</td><td style = "text-align: right;">0.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">5</td><td style = "text-align: left;">NSW1 price (&#36;/MWh)</td><td style = "text-align: right;">55.0</td><td style = "text-align: right;">55.0</td><td style = "text-align: right;">0.0</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">6</td><td style = "text-align: left;">VIC1 price (&#36;/MWh)</td><td style = "text-align: right;">110.0</td><td style = "text-align: right;">110.0</td><td style = "text-align: right;">-4.26326e-14</td></tr><tr class = "dataRow"><td class = "rowLabel" style = "font-weight: bold; text-align: right;">7</td><td style = "text-align: left;">Total cost (&#36;)</td><td style = "text-align: right;">39800.0</td><td style = "text-align: right;">39800.0</td><td style = "text-align: right;">0.0</td></tr></tbody></table></div>
```

Every dispatch, flow, regional price, and the objective match the hand-written JuMP model.

## Where to go next

- **Real NEM regional dispatch**: apply these same stock `PowerSystems.jl` and
  `PowerSimulations.jl` tools to real historical NEM data in
  [Economic dispatch](@ref regional-economic-dispatch), layering in market bids,
  inter-regional limits, and battery storage.
- **Full NEMDE replication**: when you are ready for custom NEMDE formulations (quadratic
  interconnector losses, co-optimised FCAS trapeziums, generic constraints, and fast-start
  dispatch), see the [NEMDE formulation](@ref nemde-model) chapters and
  [Running NEMDE dispatch](@ref run-nemde).
