begin
    using PowerSystems
    using PowerSimulations
    using JuMP
    using HiGHS
    using DataFrames
    using Dates
    using CairoMakie #hide

    import PowerSystems as PSY
    import PowerSimulations as PSI
end;

include(joinpath(@__DIR__, "..", "..", "literate", "shared", "intro_toy.jl")); #hide

# # [Solving with PowerSimulations.jl](@id intro-psi)
#
# In [Economic dispatch in JuMP](@ref intro-jump) we wrote a two-region dispatch LP by hand,
# and in [Building a PowerSystems.jl System](@ref intro-psy) we packed the market data into a
# `PowerSystems.jl` `System`. Here we use
# [PowerSimulations.jl](https://sienna-platform.github.io/PowerSimulations.jl/stable/) (PSI) to
# generate and solve that same JuMP model automatically from the `System`.
#
# PSI separates an optimization problem into three layers:
#
# | Layer | Question answered | Package and object |
# | --- | --- | --- |
# | **Data** | What components exist and what are their parameters? | `PowerSystems.jl`: `System` |
# | **Formulation** | How is a component type modelled mathematically? | `PowerSimulations.jl`: formulation types (e.g. `ThermalBasicDispatch`) |
# | **Problem** | Which formulation applies to which component, over which horizon? | `PowerSimulations.jl`: `ProblemTemplate` and `DecisionModel` |
#
# Rather than writing JuMP variables and constraints by hand, PSI uses Julia's **multiple
# dispatch** on `(ComponentType, FormulationType)` to assemble the JuMP model from the
# `System`.
#
# ## Starting from the `System`
#
# We start from the two-region `System` constructed step by step in
# [Building a PowerSystems.jl System](@ref intro-psy):

sys = build_toy_system()

# ## Defining the `ProblemTemplate` and `DecisionModel`
#
# A `ProblemTemplate` specifies:
#
# 1. The **network model**, which determines how power balance is written.
#    `AreaBalancePowerModel` writes one balance constraint per `Area`, coupled by
#    `AreaInterchange` flows. Passing `duals = [CopperPlateBalanceConstraint]` tells PSI to
#    record the dual (marginal price) of each area's balance row.
# 2. A **device model** pairing each component type with a stock PSI formulation:
#    - `ThermalStandard` with `ThermalBasicDispatch` (continuous dispatch between min/max limits at piecewise-linear cost)
#    - `RenewableDispatch` with `RenewableFullDispatch` (curtailable renewable output up to its rating)
#    - `PowerLoad` with `StaticPowerLoad` (fixed demand read from its time series)
#    - `AreaInterchange` with `StaticBranch` (signed transfer flow within `flow_limits`)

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

# A `DecisionModel` binds the `template` to `sys`, attaches a JuMP solver (`HiGHS`), and sets
# the horizon (`Hour(1)`), resolution (`Hour(1)`), and starting timestamp (`T0`):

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

# ## How `build!` constructs the JuMP model
#
# Calling `build!` executes a fixed sequence of construction phases, passing a shared
# `OptimizationContainer` through each stage:
#
# | # | Phase | Stage | What it adds |
# | --- | --- | --- | --- |
# | 0 | System | expressions | an empty `ActivePowerBalance` expression per `Area` |
# | 1 | Devices | arguments | generator variables, load parameters, balance contributions |
# | 2 | Services | arguments | service variables and expressions (none in this toy) |
# | 3 | Branches | arguments | interconnector flow variables and balance contributions |
# | 4 | Devices | model | generator operating limits and cost terms |
# | 5 | Network | model | area power-balance constraints |
# | 6 | Branches | model | interconnector flow-limit constraints |
# | 7 | Services | model | service constraints (none in this toy) |
# | 8 | Objective | assembly | sums every registered cost term into the JuMP objective |

function plot_phases() #hide
    fig = Figure(size = (1000, 260)) #hide
    ax = Axis(fig[1, 1]; yreversed = true, backgroundcolor = :transparent) #hide
    hidedecorations!(ax); hidespines!(ax) #hide
    xlims!(ax, -0.1, 10.9); ylims!(ax, 1.7, -0.1) #hide
    palette = Makie.wong_colors() #hide
    stage_color = Dict("expressions" => palette[3], "arguments" => palette[1], "model" => palette[2], "assembly" => palette[3]) #hide
    shapes = [ #hide
        ("0", "System", "expressions"), ("1", "Devices", "arguments"), ("2", "Services", "arguments"), #hide
        ("3", "Branches", "arguments"), ("4", "Devices", "model"), ("5", "Network", "model"), #hide
        ("6", "Branches", "model"), ("7", "Services", "model"), ("8", "Objective", "assembly"), #hide
    ] #hide
    for (i, (number, title, stage)) in enumerate(shapes) #hide
        x = (i - 1) * 1.2 #hide
        color = stage_color[stage] #hide
        poly!(ax, Rect2f(x, 0.2, 1.05, 1.3); color = (color, 0.55), strokecolor = color, strokewidth = 2) #hide
        text!(ax, x + 0.52, 0.5; text = number, align = (:center, :center), fontsize = 22, font = :bold) #hide
        text!(ax, x + 0.52, 0.95; text = title, align = (:center, :center), fontsize = 13) #hide
        text!(ax, x + 0.52, 1.2; text = stage, align = (:center, :center), fontsize = 12, color = (:gray, 1.0)) #hide
        i < length(shapes) && arrows2d!(ax, [x + 1.06], [0.85], [0.13], [0.0]; color = :gray) #hide
    end #hide
    return fig #hide
end #hide
plot_phases() #hide

# Splitting **arguments** (variables, parameters, shared expressions) from **model**
# (constraints and costs) is why PSI is modular: each generator and interconnector adds its
# own term to `ActivePowerBalance` during phases 1 and 3, so phase 5 can write the balance
# constraints without knowing which device types exist in the `System`. Adding a new
# technology (like batteries or hydro) requires no changes to the network balance code.
#
# Let us build the model now:

build_status = PSI.build!(model_psi; output_dir = mktempdir())

# ## Inspecting the container and underlying JuMP model
#
# Everything the phases created is stored in the `OptimizationContainer`, indexed by typed
# keys `(EntryType, ComponentType)` rather than plain variable names:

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

# Each piece of [our hand-written JuMP model](@ref intro-jump) maps directly to a typed entry
# in the container:
#
# | JuMP model | PSI container entry | Phase |
# | --- | --- | --- |
# | `dispatch[g]` | variable `ActivePowerVariable` | 1 |
# | `cleared[g, b]` and cost | variable `PiecewiseLinearCostVariable`, constraint `PiecewiseLinearCostConstraint` | 1 and 4 |
# | `demand[r]` | parameter `ActivePowerTimeSeriesParameter` on `PowerLoad` | 1 |
# | `gen_min`, `gen_max` | constraint `ActivePowerVariableLimitsConstraint` (`lb`, `ub`) | 4 |
# | `flow` | variable `FlowActivePowerVariable` | 3 |
# | `balance[r]` | expression `ActivePowerBalance`, constraint `CopperPlateBalanceConstraint` on `Area` | 0, 1, 3 and 5 |
# | `-max_flow <= flow <= max_flow` | constraint `FlowLimitConstraint` (`lb`, `ub`) | 6 |
#
# Underneath the container is an ordinary JuMP `Model`, accessible via `get_jump_model`. With
# three generators and a single hour, we can print the entire generated LP:

print(PSI.get_jump_model(container))

# Three stock PSI conventions are visible in the printout:
#
# - **Per-unit scaling**: variables and right-hand sides are in per-unit of `BASE_POWER = 100.0`
#   MVA (so `NSW1`'s 450 MW demand appears as `4.5`).
# - **Piecewise-linear cost formulation**: PSI expresses piecewise-linear costs as convex
#   weights (`PiecewiseLinearCostVariable`) on the curve's breakpoints summing to 1, rather than
#   separate MW-per-band variables. For convex (non-decreasing) marginal costs, both produce the
#   exact same optimal dispatch and cost. `WIND1` has zero marginal cost and adds no cost
#   variables.
# - **Parameters**: load demand enters the balance constraint as a JuMP parameter, so PSI can
#   update time-series values across simulation steps without rebuilding the model.
#
# ## Solving and comparing with JuMP
#
# Calling `solve!` optimizes the model, and `OptimizationProblemResults` reads variables and
# duals back by `"Entry__Component"` key. Variable values are returned in MW; balance duals
# are per unit of `BASE_POWER`, so dividing by `BASE_POWER` converts them to \$/MWh:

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

# Comparing against the hand-written JuMP solution from
# [Economic dispatch in JuMP](@ref intro-jump):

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
@assert build_status == PSI.ModelBuildStatus.BUILT           #hide
@assert solve_status == PSI.RunStatus.SUCCESSFULLY_FINALIZED #hide
@assert maximum(abs, comparison.difference) < 1.0e-4         #hide
comparison

# Every dispatch, flow, regional price, and the objective match the hand-written JuMP model.
#
# ## Where to go next
#
# - **Real NEM regional dispatch**: apply these same stock `PowerSystems.jl` and
#   `PowerSimulations.jl` tools to real historical NEM data in
#   [Economic dispatch](@ref regional-economic-dispatch), layering in market bids,
#   inter-regional limits, and battery storage.
# - **Full NEMDE replication**: when you are ready for custom NEMDE formulations (quadratic
#   interconnector losses, co-optimised FCAS trapeziums, generic constraints, and fast-start
#   dispatch), see the [NEMDE formulation](@ref nemde-model) chapters and
#   [Running NEMDE dispatch](@ref run-nemde).
