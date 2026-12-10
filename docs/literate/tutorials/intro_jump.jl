begin
    using JuMP
    using HiGHS
    using DataFrames
    using CairoMakie #hide
end;

# # [Economic dispatch in JuMP](@id intro-jump)
#
# Economic dispatch finds the least-cost way to meet electricity demand subject to generator
# operating limits and transmission transfer limits. This tutorial builds and solves a small
# two-region dispatch problem directly in [JuMP](https://jump.dev) using the open-source
# [HiGHS](https://highs.dev) solver.
#
# In the next two tutorials, we represent this same problem in `PowerSystems.jl` and solve it
# with `PowerSimulations.jl`, verifying that all three agree.
#
# ## The two-region market
#
# Consider a single 1-hour period across two regions, `NSW1` and `VIC1`, connected by a
# lossless interconnector (`NSW1-VIC1`) with a transfer limit of 100 MW in either direction:
#
# - `NSW1` has 450 MW of demand, a coal generator (`COAL1`) and a wind farm (`WIND1`).
# - `VIC1` has 380 MW of demand and a gas generator (`GAS1`).
#
# Each generator has a minimum and maximum output (MW) and a piecewise-linear marginal cost
# curve given as `(quantity_MW, price_$/MWh)` bands:

regions = ["NSW1", "VIC1"]
demand = Dict("NSW1" => 450.0, "VIC1" => 380.0)
max_flow = 100.0 # MW, NSW1 -> VIC1 (symmetric)

generators = [
    (name = "COAL1", region = "NSW1", min_mw = 100.0, max_mw = 500.0, bands = [(200.0, 25.0), (150.0, 35.0), (150.0, 55.0)]),
    (name = "WIND1", region = "NSW1", min_mw = 0.0, max_mw = 150.0, bands = [(150.0, 0.0)]),
    (name = "GAS1", region = "VIC1", min_mw = 50.0, max_mw = 400.0, bands = [(100.0, 70.0), (200.0, 110.0), (100.0, 250.0)]),
]
gen_by_name = Dict(g.name => g for g in generators)
gen_names = [g.name for g in generators]

DataFrame(
    generator = [g.name for g in generators],
    region = [g.region for g in generators],
    min_MW = [g.min_mw for g in generators],
    max_MW = [g.max_mw for g in generators],
    cost_bands = [join(["$(q) MW @ \$$(p)/MWh" for (q, p) in g.bands], ", ") for g in generators],
)

# Sorting each region's cost bands from cheapest to most expensive gives its **merit order**:

gen_colors = Dict(g => c for (g, c) in zip(gen_names, Makie.wong_colors())) #hide
function plot_merit_order!(ax, generators, region, gen_colors; cleared = nothing, price = nothing) #hide
    steps = [(name = g.name, qty = q, price = p) for g in generators if g.region == region for (q, p) in g.bands] #hide
    sort!(steps; by = s -> s.price) #hide
    left = 0.0 #hide
    for s in steps #hide
        height = max(s.price, 3.0) #hide
        color = gen_colors[s.name] #hide
        poly!(ax, Rect2f(left, 0.0, s.qty, height); color = (color, 0.8), strokecolor = color, strokewidth = 1) #hide
        left += s.qty #hide
    end #hide
    isnothing(cleared) || vlines!(ax, cleared; color = :white, linestyle = :dash) #hide
    isnothing(price) || hlines!(ax, price; color = :tomato, linestyle = :dot) #hide
    return nothing #hide
end #hide
let #hide
    fig = Figure(size = (900, 340)) #hide
    for (i, r) in enumerate(regions) #hide
        ax = Axis(fig[1, i]; title = "$r (demand $(Int(demand[r])) MW)", xlabel = "Cumulative capacity (MW)", ylabel = "Marginal cost (\$/MWh)") #hide
        plot_merit_order!(ax, generators, r, gen_colors) #hide
        ylims!(ax, 0, 265) #hide
    end #hide
    Legend( #hide
        fig[2, 1:2], #hide
        [PolyElement(color = gen_colors[g]) for g in gen_names], #hide
        gen_names; #hide
        orientation = :horizontal, tellheight = true, #hide
    ) #hide
    fig #hide
end #hide

# ## Building the JuMP model
#
# A JuMP model has three ingredients: **variables**, **constraints**, and an **objective**.
#
# ### Decision variables
#
# For each generator and each of its cost bands, we create a variable `cleared[g, b]` bounded
# between 0 and the band's width. A generator's total output `dispatch[g]` is the sum of its
# cleared bands. A single signed variable `flow` represents power exported from `NSW1` to
# `VIC1` (negative values mean flow from `VIC1` to `NSW1`).

model = Model(HiGHS.Optimizer)
set_silent(model)

@variable(model, 0 <= cleared[g in gen_names, b in eachindex(gen_by_name[g].bands)] <= gen_by_name[g].bands[b][1])
@expression(model, dispatch[g in gen_names], sum(cleared[g, b] for b in eachindex(gen_by_name[g].bands)))
@variable(model, -max_flow <= flow <= max_flow);

# ### Constraints
#
# Each generator must stay within its operating limits, and each region's generation minus its
# net exports must equal its demand:

@constraint(model, gen_min[g in gen_names], dispatch[g] >= gen_by_name[g].min_mw)
@constraint(model, gen_max[g in gen_names], dispatch[g] <= gen_by_name[g].max_mw)

exported(r) = r == "NSW1" ? flow : -flow
@constraint(
    model,
    balance[r in regions],
    sum(dispatch[g.name] for g in generators if g.region == r) - exported(r) == demand[r]
);

# ### Objective
#
# Minimize total generation cost over the 1-hour interval:

@objective(
    model,
    Min,
    sum(gen_by_name[g].bands[b][2] * cleared[g, b] for g in gen_names for b in eachindex(gen_by_name[g].bands))
);

# ## Solving and reading results
#
# Calling `optimize!` solves the linear program. `value` reads the optimal dispatch and flow,
# and `dual` on the power-balance constraint gives each region's marginal price: the cost of
# serving one additional MWh of demand in that region.

optimize!(model)
@assert termination_status(model) == OPTIMAL

results = DataFrame(
    quantity = [
        "COAL1 (MW)",
        "WIND1 (MW)",
        "GAS1 (MW)",
        "Flow NSW1 -> VIC1 (MW)",
        "NSW1 price (\$/MWh)",
        "VIC1 price (\$/MWh)",
        "Total cost (\$)",
    ],
    value = [
        value(dispatch["COAL1"]),
        value(dispatch["WIND1"]),
        value(dispatch["GAS1"]),
        value(flow),
        dual(balance["NSW1"]),
        dual(balance["VIC1"]),
        objective_value(model),
    ],
)

# `NSW1` dispatches all 150 MW of zero-cost wind and 400 MW of coal, serving its own 450 MW
# demand and exporting 100 MW to `VIC1`. Because the interconnector hits its 100 MW limit,
# `VIC1` must serve its remaining 280 MW with `GAS1`. That transmission congestion splits the
# regional prices: \$55/MWh in `NSW1` (the marginal coal band) and \$110/MWh in `VIC1` (the
# marginal gas band).

let #hide
    fig = Figure(size = (900, 380)) #hide
    for (i, r) in enumerate(regions) #hide
        p = dual(balance[r]) #hide
        cleared_mw = sum(value(dispatch[g.name]) for g in generators if g.region == r) #hide
        ax = Axis( #hide
            fig[1, i]; title = "$r (price \$$(round(p; digits = 1))/MWh)", #hide
            xlabel = "Cumulative capacity (MW)", ylabel = "Marginal cost (\$/MWh)", #hide
        ) #hide
        plot_merit_order!(ax, generators, r, gen_colors; cleared = cleared_mw, price = p) #hide
        ylims!(ax, 0, 265) #hide
    end #hide
    Legend( #hide
        fig[2, 1:2], #hide
        [PolyElement(color = gen_colors[g]) for g in gen_names], #hide
        gen_names; #hide
        orientation = :horizontal, tellheight = true, #hide
    ) #hide
    Label(fig[0, :], "Dashed: MW dispatched in the region; dotted: regional marginal price"; tellwidth = false) #hide
    fig #hide
end #hide

# ## What is next
#
# Writing every variable and constraint directly in JuMP is clear for three generators and a
# single hour, but quickly becomes hard to maintain as you add more technologies, multi-period
# time series, and alternative formulations. In [Building a PowerSystems.jl System](@ref intro-psy),
# we represent this same two-region market as a structured `PowerSystems.jl` `System`.
